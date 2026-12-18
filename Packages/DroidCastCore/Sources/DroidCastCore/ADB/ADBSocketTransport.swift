import Foundation
import CNIOBoringSSL
#if canImport(Darwin)
import Darwin
#endif

enum POSIXSocketHelper {
    static func connectTCP(host: String, port: UInt16, timeoutSeconds: TimeInterval = 10) throws -> Int32 {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP

        var res: UnsafeMutablePointer<addrinfo>?
        let portStr = String(port)
        let gaiErr = getaddrinfo(host, portStr, &hints, &res)
        guard gaiErr == 0, let firstAddr = res else {
            let msg = String(cString: gai_strerror(gaiErr))
            throw ADBError.connectionFailed("DNS/地址解析失败 (\(host):\(port)): \(msg)")
        }
        defer { freeaddrinfo(res) }

        // Prefer IPv4 addresses first
        var candidates: [UnsafeMutablePointer<addrinfo>] = []
        var cur: UnsafeMutablePointer<addrinfo>? = firstAddr
        while let c = cur {
            if c.pointee.ai_family == AF_INET {
                candidates.insert(c, at: 0)
            } else {
                candidates.append(c)
            }
            cur = c.pointee.ai_next
        }

        var lastErrno: Int32 = ECONNREFUSED
        for addr in candidates {
            let fd = socket(addr.pointee.ai_family, addr.pointee.ai_socktype, addr.pointee.ai_protocol)
            if fd < 0 {
                lastErrno = errno
                continue
            }

            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
            var rcvBuf: Int32 = 1024 * 1024
            var sndBuf: Int32 = 512 * 1024
            setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))

            // Non-blocking connect with poll timeout
            let flags = fcntl(fd, F_GETFL, 0)
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

            let rc = Darwin.connect(fd, addr.pointee.ai_addr, addr.pointee.ai_addrlen)
            if rc == 0 {
                _ = fcntl(fd, F_SETFL, flags)
                return fd
            }
            if errno != EINPROGRESS {
                lastErrno = errno
                Darwin.close(fd)
                continue
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let timeoutMs = Int32(max(1000, timeoutSeconds * 1000))
            let prc = poll(&pfd, 1, timeoutMs)
            if prc > 0 {
                var soErr: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len)
                if soErr == 0 {
                    _ = fcntl(fd, F_SETFL, flags)
                    return fd
                }
                lastErrno = soErr
            } else if prc == 0 {
                lastErrno = ETIMEDOUT
            } else {
                lastErrno = errno
            }
            Darwin.close(fd)
        }

        let errStr = String(cString: strerror(lastErrno))
        throw ADBError.connectionFailed("\(host):\(port) - \(errStr)")
    }
}

/// Single-threaded `poll()` + self-pipe TCP/TLS transport for `ADBConnection`.
/// Supports mid-stream `STLS` upgrade from plaintext TCP to BoringSSL TLS 1.3 without concurrent `SSL*` access.
final class ADBSocketTransport: @unchecked Sendable {
    private var fd: Int32 = -1
    private var wakeReadFD: Int32 = -1
    private var wakeWriteFD: Int32 = -1
    private var ssl: OpaquePointer?
    private var tlsContext: ADBTLSContext?

    private let lock = NSLock()
    private var writeBuffer = Data()
    private var writeOffset = 0
    private var isClosed = false
    private var pendingTLSUpgrade: (context: ADBTLSContext, continuation: CheckedContinuation<Void, Error>)?

    private var onData: ((Data) -> Void)?
    private var onClose: ((Error?) -> Void)?
    private var ioThread: Thread?

    func start(
        host: String,
        port: UInt16,
        timeoutSeconds: TimeInterval = 15,
        onData: @escaping (Data) -> Void,
        onClose: @escaping (Error?) -> Void
    ) async throws {
        let connectedFD = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int32, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let fd = try POSIXSocketHelper.connectTCP(host: host, port: port, timeoutSeconds: timeoutSeconds)
                    cont.resume(returning: fd)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }

        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else {
            Darwin.close(connectedFD)
            throw ADBError.connectionFailed("Failed to create wake pipe")
        }

        let flags = fcntl(connectedFD, F_GETFL, 0)
        _ = fcntl(connectedFD, F_SETFL, flags | O_NONBLOCK)
        let pFlags = fcntl(pipeFDs[0], F_GETFL, 0)
        _ = fcntl(pipeFDs[0], F_SETFL, pFlags | O_NONBLOCK)
        // Non-blocking write end: a full pipe just means the I/O loop is already scheduled to wake.
        let wFlags = fcntl(pipeFDs[1], F_GETFL, 0)
        _ = fcntl(pipeFDs[1], F_SETFL, wFlags | O_NONBLOCK)

        self.fd = connectedFD
        self.wakeReadFD = pipeFDs[0]
        self.wakeWriteFD = pipeFDs[1]
        self.onData = onData
        self.onClose = onClose

        let thread = Thread { [weak self] in
            self?.runLoop()
        }
        thread.name = "com.droidcast.adb.io"
        self.ioThread = thread
        thread.start()
    }

    func send(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        guard !isClosed else {
            lock.unlock()
            return
        }
        writeBuffer.append(data)
        lock.unlock()
        wakeLoop()
    }

    func upgradeToTLS(context: ADBTLSContext) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            lock.lock()
            if isClosed {
                lock.unlock()
                cont.resume(throwing: ADBError.connectionClosed)
                return
            }
            pendingTLSUpgrade = (context, cont)
            lock.unlock()
            wakeLoop()
        }
    }

    func close() {
        lock.lock()
        let alreadyClosed = isClosed
        isClosed = true
        let upgrade = pendingTLSUpgrade
        pendingTLSUpgrade = nil
        lock.unlock()

        upgrade?.continuation.resume(throwing: ADBError.connectionClosed)
        if !alreadyClosed {
            wakeLoop()
        }
    }

    private func wakeLoop() {
        var b: UInt8 = 1
        _ = Darwin.write(wakeWriteFD, &b, 1)
    }

    private func drainWakePipe() {
        var buf = [UInt8](repeating: 0, count: 64)
        while Darwin.read(wakeReadFD, &buf, buf.count) > 0 {}
    }

    private func runLoop() {
        var closeError: Error?
        var rxBuf = [UInt8](repeating: 0, count: 65536)

        while true {
            lock.lock()
            let closed = isClosed
            let hasWrites = writeOffset < writeBuffer.count
            let upgradeReq = pendingTLSUpgrade
            if upgradeReq != nil && !hasWrites {
                pendingTLSUpgrade = nil
            }
            lock.unlock()

            if closed { break }

            // Perform TLS upgrade on the I/O thread once pending plaintext writes are flushed
            if let req = upgradeReq, !hasWrites {
                do {
                    try performTLSHandshake(context: req.context)
                    req.continuation.resume()
                } catch {
                    req.continuation.resume(throwing: error)
                    closeError = error
                    break
                }
                continue
            }

            // Drain any bytes already decrypted inside BoringSSL before blocking in poll()
            if let ssl, CNIOBoringSSL_SSL_pending(ssl) > 0 {
                if !readAvailable(&rxBuf, &closeError) {
                    break
                }
                continue
            }

            var pfds = [
                pollfd(fd: fd, events: Int16(POLLIN) | (hasWrites ? Int16(POLLOUT) : 0), revents: 0),
                pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0)
            ]

            let rc = poll(&pfds, 2, 200)
            if rc < 0 {
                if errno == EINTR { continue }
                closeError = ADBError.connectionFailed(String(cString: strerror(errno)))
                break
            }

            if (pfds[1].revents & Int16(POLLIN)) != 0 {
                drainWakePipe()
            }

            if (pfds[0].revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 && (pfds[0].revents & Int16(POLLIN)) == 0 {
                closeError = ADBError.connectionClosed
                break
            }

            // Flush outgoing data (re-check writeBuffer immediately after wakePipe drain so queued OKAY/touch flushes in the same loop)
            lock.lock()
            let shouldFlush = writeOffset < writeBuffer.count
            lock.unlock()
            if shouldFlush {
                if !flushWrites(&closeError) {
                    break
                }
            }

            // Read incoming data (or any records buffered by SSL_write during flushWrites)
            if (pfds[0].revents & Int16(POLLIN)) != 0 || (ssl.map { CNIOBoringSSL_SSL_pending($0) > 0 } ?? false) {
                if !readAvailable(&rxBuf, &closeError) {
                    break
                }
            }
        }

        cleanup()
        onClose?(closeError)
    }

    private func flushWrites(_ closeError: inout Error?) -> Bool {
        while true {
            lock.lock()
            if writeOffset >= writeBuffer.count {
                writeBuffer.removeAll(keepingCapacity: true)
                writeOffset = 0
                lock.unlock()
                return true
            }
            let remaining = writeBuffer.count - writeOffset
            let chunk = writeBuffer[writeBuffer.startIndex + writeOffset ..< writeBuffer.startIndex + writeOffset + remaining]
            lock.unlock()

            let written: Int32
            if let ssl {
                written = chunk.withUnsafeBytes { raw -> Int32 in
                    guard let base = raw.baseAddress else { return 0 }
                    return CNIOBoringSSL_SSL_write(ssl, base, Int32(remaining))
                }
                if written <= 0 {
                    let err = CNIOBoringSSL_SSL_get_error(ssl, written)
                    if err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE {
                        return true
                    }
                    closeError = ADBError.connectionClosed
                    return false
                }
            } else {
                let n = chunk.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.send(fd, base, remaining, 0)
                }
                if n < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        return true
                    }
                    closeError = ADBError.connectionFailed(String(cString: strerror(errno)))
                    return false
                }
                written = Int32(n)
            }

            lock.lock()
            writeOffset += Int(written)
            if writeOffset >= writeBuffer.count {
                writeBuffer.removeAll(keepingCapacity: true)
                writeOffset = 0
            }
            lock.unlock()
        }
    }

    private func readAvailable(_ rxBuf: inout [UInt8], _ closeError: inout Error?) -> Bool {
        while true {
            let n: Int32
            if let ssl {
                n = rxBuf.withUnsafeMutableBytes { raw -> Int32 in
                    guard let base = raw.baseAddress else { return 0 }
                    return CNIOBoringSSL_SSL_read(ssl, base, Int32(raw.count))
                }
                if n <= 0 {
                    let err = CNIOBoringSSL_SSL_get_error(ssl, n)
                    if err == SSL_ERROR_WANT_READ || err == SSL_ERROR_WANT_WRITE {
                        return true
                    }
                    closeError = ADBError.connectionClosed
                    return false
                }
            } else {
                let r = rxBuf.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    return Darwin.recv(fd, base, raw.count, 0)
                }
                if r == 0 {
                    closeError = ADBError.connectionClosed
                    return false
                }
                if r < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        return true
                    }
                    closeError = ADBError.connectionFailed(String(cString: strerror(errno)))
                    return false
                }
                n = Int32(r)
            }

            let data = Data(rxBuf[0..<Int(n)])
            onData?(data)
        }
    }

    private func performTLSHandshake(context: ADBTLSContext) throws {
        let sslObj = try context.makeSSL()
        guard CNIOBoringSSL_SSL_set_fd(sslObj, fd) == 1 else {
            CNIOBoringSSL_SSL_free(sslObj)
            throw ADBError.connectionFailed("SSL_set_fd failed")
        }

        while true {
            let rc = CNIOBoringSSL_SSL_connect(sslObj)
            if rc == 1 {
                self.tlsContext = context
                self.ssl = sslObj
                return
            }
            let sslErr = CNIOBoringSSL_SSL_get_error(sslObj, rc)
            if sslErr == SSL_ERROR_WANT_READ || sslErr == SSL_ERROR_WANT_WRITE {
                let events: Int16 = (sslErr == SSL_ERROR_WANT_READ) ? Int16(POLLIN) : Int16(POLLOUT)
                var pfd = pollfd(fd: fd, events: events, revents: 0)
                let prc = poll(&pfd, 1, 10_000)
                if prc <= 0 {
                    CNIOBoringSSL_SSL_free(sslObj)
                    throw ADBError.tlsPairingRequired
                }
                continue
            }
            CNIOBoringSSL_SSL_free(sslObj)
            throw ADBError.tlsPairingRequired
        }
    }

    private func cleanup() {
        lock.lock()
        isClosed = true
        let pending = pendingTLSUpgrade
        pendingTLSUpgrade = nil
        lock.unlock()

        pending?.continuation.resume(throwing: ADBError.connectionClosed)

        if let ssl {
            CNIOBoringSSL_SSL_shutdown(ssl)
            CNIOBoringSSL_SSL_free(ssl)
            self.ssl = nil
        }
        tlsContext = nil
        if fd >= 0 { Darwin.close(fd); fd = -1 }
        if wakeReadFD >= 0 { Darwin.close(wakeReadFD); wakeReadFD = -1 }
        if wakeWriteFD >= 0 { Darwin.close(wakeWriteFD); wakeWriteFD = -1 }
    }
}

/// Blocking TLS 1.3 transport used exclusively for the sequential Android 11+ pairing handshake.
final class ADBPairingTransport {
    private var fd: Int32 = -1
    private var ssl: OpaquePointer?
    private var tlsContext: ADBTLSContext?

    func connect(host: String, port: UInt16, context: ADBTLSContext, timeoutSeconds: TimeInterval = 10) throws {
        let sock = try POSIXSocketHelper.connectTCP(host: host, port: port, timeoutSeconds: timeoutSeconds)
        var tv = timeval(tv_sec: Int(timeoutSeconds), tv_usec: 0)
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let sslObj = try context.makeSSL()
        guard CNIOBoringSSL_SSL_set_fd(sslObj, sock) == 1, CNIOBoringSSL_SSL_connect(sslObj) == 1 else {
            CNIOBoringSSL_SSL_free(sslObj)
            Darwin.close(sock)
            throw ADBError.connectionFailed("TLS 1.3 配对握手失败，请检查配对端口是否正确")
        }
        self.fd = sock
        self.ssl = sslObj
        self.tlsContext = context
    }

    func exportKeyingMaterial(label: String, length: Int) throws -> Data {
        guard let ssl else { throw ADBError.connectionClosed }
        var out = Data(count: length)
        let labelBytes = Array(label.utf8) + [0] // AOSP passes sizeof("adb-label") == 10 (including NUL)
        let ok = out.withUnsafeMutableBytes { outRaw in
            labelBytes.withUnsafeBytes { labelRaw -> Int32 in
                CNIOBoringSSL_SSL_export_keying_material(
                    ssl,
                    outRaw.bindMemory(to: UInt8.self).baseAddress,
                    length,
                    labelRaw.bindMemory(to: CChar.self).baseAddress,
                    labelBytes.count,
                    nil,
                    0,
                    0
                )
            }
        }
        guard ok == 1 else {
            throw ADBError.connectionFailed("SSL_export_keying_material failed")
        }
        return out
    }

    func writeAll(_ data: Data) throws {
        guard let ssl else { throw ADBError.connectionClosed }
        var offset = 0
        while offset < data.count {
            let n = data.withUnsafeBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return CNIOBoringSSL_SSL_write(ssl, base.advanced(by: offset), Int32(data.count - offset))
            }
            guard n > 0 else {
                throw ADBError.connectionClosed
            }
            offset += Int(n)
        }
    }

    func readExact(_ count: Int) throws -> Data {
        guard let ssl else { throw ADBError.connectionClosed }
        var out = Data(count: count)
        var offset = 0
        while offset < count {
            let n = out.withUnsafeMutableBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return -1 }
                return CNIOBoringSSL_SSL_read(ssl, base.advanced(by: offset), Int32(count - offset))
            }
            guard n > 0 else {
                throw ADBError.connectionClosed
            }
            offset += Int(n)
        }
        return out
    }

    func close() {
        if let ssl {
            CNIOBoringSSL_SSL_shutdown(ssl)
            CNIOBoringSSL_SSL_free(ssl)
            self.ssl = nil
        }
        tlsContext = nil
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    deinit {
        close()
    }
}
