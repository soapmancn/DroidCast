import Foundation

public actor ADBStream {
    public let localId: UInt32
    public let remoteId: UInt32
    private weak var connection: ADBConnection?

    private var buffer = Data()
    private var isClosed = false
    private var readWaiters: [(id: UUID, cont: CheckedContinuation<Void, Error>)] = []
    private var okayWaiters: [(id: UUID, cont: CheckedContinuation<Void, Error>)] = []
    private var pendingOkayCount = 0

    init(localId: UInt32, remoteId: UInt32, connection: ADBConnection) {
        self.localId = localId
        self.remoteId = remoteId
        self.connection = connection
    }

    func didReceiveData(_ data: Data) {
        guard !isClosed else { return }
        buffer.append(data)
        resumeReadWaiters()
    }

    func didReceiveOkay() {
        if !okayWaiters.isEmpty {
            let waiter = okayWaiters.removeFirst()
            waiter.cont.resume()
        } else {
            pendingOkayCount += 1
        }
    }

    func didClose() {
        guard !isClosed else { return }
        isClosed = true
        let waiters = readWaiters
        readWaiters.removeAll()
        for w in waiters {
            w.cont.resume(throwing: ADBError.streamClosed)
        }
        let okWaiters = okayWaiters
        okayWaiters.removeAll()
        for w in okWaiters {
            w.cont.resume(throwing: ADBError.streamClosed)
        }
    }

    private func resumeReadWaiters() {
        let waiters = readWaiters
        readWaiters.removeAll()
        for w in waiters {
            w.cont.resume()
        }
    }

    private func cancelReadWaiter(id: UUID) {
        if let idx = readWaiters.firstIndex(where: { $0.id == id }) {
            let entry = readWaiters.remove(at: idx)
            entry.cont.resume(throwing: CancellationError())
        }
    }

    private func cancelOkayWaiter(id: UUID) {
        if let idx = okayWaiters.firstIndex(where: { $0.id == id }) {
            let entry = okayWaiters.remove(at: idx)
            entry.cont.resume(throwing: CancellationError())
        }
    }

    private func waitForReadable() async throws {
        try Task.checkCancellation()
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if !buffer.isEmpty || isClosed {
                    cont.resume()
                } else {
                    readWaiters.append((waiterId, cont))
                }
            }
        } onCancel: {
            Task { await self.cancelReadWaiter(id: waiterId) }
        }
    }

    /// Reads an exact number of bytes, suspending until available or throwing if stream closes/cancels early.
    public func readExact(_ count: Int) async throws -> Data {
        if count == 0 { return Data() }
        while buffer.count < count {
            try Task.checkCancellation()
            if isClosed {
                throw ADBError.streamClosed
            }
            try await waitForReadable()
        }
        let chunk = buffer.prefix(count)
        buffer.removeFirst(count)
        return Data(chunk)
    }

    /// Reads the next available chunk (returns empty Data on clean EOF).
    public func readAvailable() async throws -> Data {
        while buffer.isEmpty {
            try Task.checkCancellation()
            if isClosed {
                return Data()
            }
            try await waitForReadable()
        }
        let chunk = buffer
        buffer.removeAll(keepingCapacity: true)
        return chunk
    }

    /// Reads all remaining data until the stream closes.
    public func readToEnd() async throws -> Data {
        var result = Data()
        while true {
            let chunk = try await readAvailable()
            if chunk.isEmpty { break }
            result.append(chunk)
        }
        return result
    }

    /// Writes data to the ADB stream, respecting maxPayload and ADB OKAY flow control.
    public func write(_ data: Data) async throws {
        guard !isClosed, let connection else {
            throw ADBError.streamClosed
        }
        let chunkSize = Int(min(ADBConstants.maxPayload, 64 * 1024))
        var offset = 0
        while offset < data.count {
            try Task.checkCancellation()
            if isClosed { throw ADBError.streamClosed }
            let end = min(offset + chunkSize, data.count)
            let slice = data[offset..<end]
            try await connection.sendWrite(localId: localId, remoteId: remoteId, payload: Data(slice))
            if pendingOkayCount > 0 {
                pendingOkayCount -= 1
            } else {
                let waiterId = UUID()
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        if pendingOkayCount > 0 {
                            pendingOkayCount -= 1
                            cont.resume()
                        } else if isClosed {
                            cont.resume(throwing: ADBError.streamClosed)
                        } else {
                            okayWaiters.append((waiterId, cont))
                        }
                    }
                } onCancel: {
                    Task { await self.cancelOkayWaiter(id: waiterId) }
                }
            }
            offset = end
        }
    }

    public func close() async {
        guard !isClosed else { return }
        isClosed = true
        let waiters = readWaiters
        readWaiters.removeAll()
        for w in waiters { w.cont.resume(throwing: ADBError.streamClosed) }
        let okWaiters = okayWaiters
        okayWaiters.removeAll()
        for w in okWaiters { w.cont.resume(throwing: ADBError.streamClosed) }
        await connection?.sendClose(localId: localId, remoteId: remoteId)
    }
}
