import Foundation

public actor ADBStream {
    public let localId: UInt32
    public let remoteId: UInt32
    private weak var connection: ADBConnection?

    private var buffer = Data()
    private var readOffset = 0
    private var isClosed = false
    private var readWaiters: [(id: UUID, cont: CheckedContinuation<Void, Error>)] = []
    private var okayWaiters: [(id: UUID, cont: CheckedContinuation<Void, Error>)] = []
    private var pendingOkayCount = 0

    /// When non-nil, ADB `delayed_ack` is active for this stream and tracks peer's available send bytes.
    private var availableSendBytes: Int?

    init(localId: UInt32, remoteId: UInt32, delayedAckWindow: Int?, connection: ADBConnection) {
        self.localId = localId
        self.remoteId = remoteId
        self.availableSendBytes = delayedAckWindow
        self.connection = connection
    }

    private var unreadCount: Int {
        buffer.count - readOffset
    }

    private func compactBufferIfNeeded() {
        if readOffset >= buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 65_536 {
            buffer.removeFirst(readOffset)
            readOffset = 0
        }
    }

    func didReceiveData(_ data: Data) {
        guard !isClosed else { return }
        buffer.append(data)
        resumeReadWaiters()
    }

    func didReceiveOkay(ackBytes: Int = 0) {
        if let current = availableSendBytes {
            availableSendBytes = current + ackBytes
            if (availableSendBytes ?? 0) > 0 && !okayWaiters.isEmpty {
                let waiters = okayWaiters
                okayWaiters.removeAll()
                for w in waiters { w.cont.resume() }
            }
            return
        }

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

    /// Suspends until at least `minimum` unread bytes are buffered (or the stream closes).
    /// Resuming early with fewer bytes would make callers loop without ever releasing the actor,
    /// which starves `didReceiveData` and freezes the whole connection.
    private func waitForReadable(minimum: Int) async throws {
        try Task.checkCancellation()
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if unreadCount >= minimum || isClosed {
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
        while unreadCount < count {
            try Task.checkCancellation()
            if isClosed {
                throw ADBError.streamClosed
            }
            try await waitForReadable(minimum: count)
        }
        let start = buffer.startIndex + readOffset
        let chunk = Data(buffer[start ..< (start + count)])
        readOffset += count
        compactBufferIfNeeded()
        return chunk
    }

    /// Reads the next available chunk (returns empty Data on clean EOF).
    public func readAvailable() async throws -> Data {
        while unreadCount == 0 {
            try Task.checkCancellation()
            if isClosed {
                return Data()
            }
            try await waitForReadable(minimum: 1)
        }
        let start = buffer.startIndex + readOffset
        let chunk = Data(buffer[start ..< buffer.endIndex])
        buffer.removeAll(keepingCapacity: true)
        readOffset = 0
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

    /// Writes data to the ADB stream, using delayed_ack burst window when supported or stop-and-wait OKAY fallback.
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
            let slice = Data(data[offset..<end])

            if availableSendBytes != nil {
                while (availableSendBytes ?? 0) <= 0 {
                    try Task.checkCancellation()
                    if isClosed { throw ADBError.streamClosed }
                    let waiterId = UUID()
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                            if (availableSendBytes ?? 0) > 0 {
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
                availableSendBytes = (availableSendBytes ?? 0) - slice.count
                try await connection.sendWrite(localId: localId, remoteId: remoteId, payload: slice)
            } else {
                try await connection.sendWrite(localId: localId, remoteId: remoteId, payload: slice)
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
