import Foundation

public actor ADBStream {
    public let localId: UInt32
    public let remoteId: UInt32
    private weak var connection: ADBConnection?

    private var buffer = Data()
    private var isClosed = false
    private var readWaiters: [CheckedContinuation<Void, Error>] = []
    private var okayWaiters: [CheckedContinuation<Void, Error>] = []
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
            waiter.resume()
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
            w.resume(throwing: ADBError.streamClosed)
        }
        let okWaiters = okayWaiters
        okayWaiters.removeAll()
        for w in okWaiters {
            w.resume(throwing: ADBError.streamClosed)
        }
    }

    private func resumeReadWaiters() {
        let waiters = readWaiters
        readWaiters.removeAll()
        for w in waiters {
            w.resume()
        }
    }

    /// Reads an exact number of bytes, suspending until available or throwing if stream closes early.
    public func readExact(_ count: Int) async throws -> Data {
        if count == 0 { return Data() }
        while buffer.count < count {
            if isClosed {
                throw ADBError.streamClosed
            }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                readWaiters.append(cont)
            }
        }
        let chunk = buffer.prefix(count)
        buffer.removeFirst(count)
        return Data(chunk)
    }

    /// Reads the next available chunk (returns empty Data on clean EOF).
    public func readAvailable() async throws -> Data {
        while buffer.isEmpty {
            if isClosed {
                return Data()
            }
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                readWaiters.append(cont)
            }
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
            if isClosed { throw ADBError.streamClosed }
            let end = min(offset + chunkSize, data.count)
            let slice = data[offset..<end]
            try await connection.sendWrite(localId: localId, remoteId: remoteId, payload: Data(slice))
            if pendingOkayCount > 0 {
                pendingOkayCount -= 1
            } else {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    okayWaiters.append(cont)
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
        for w in waiters { w.resume(throwing: ADBError.streamClosed) }
        let okWaiters = okayWaiters
        okayWaiters.removeAll()
        for w in okWaiters { w.resume(throwing: ADBError.streamClosed) }
        await connection?.sendClose(localId: localId, remoteId: remoteId)
    }
}
