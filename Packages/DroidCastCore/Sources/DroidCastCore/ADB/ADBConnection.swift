import Foundation
import Network

public actor ADBConnection {
    public let host: String
    public let port: UInt16
    public private(set) var deviceProperties: String = ""
    public private(set) var isConnected = false

    private let keyPair: ADBKeyPair
    private var nwConnection: NWConnection?
    private let queue = DispatchQueue(label: "com.droidcast.adb.connection")

    private var nextLocalId: UInt32 = 1
    private var streams: [UInt32: ADBStream] = [:]
    private var pendingOpens: [UInt32: CheckedContinuation<UInt32, Error>] = [:]
    private var cnxnContinuation: CheckedContinuation<String, Error>?
    private var pendingHandshakeResult: Result<String, Error>?
    private var statusHandler: (@Sendable (String) -> Void)?

    private var receiveBuffer = Data()
    private var readLoopTask: Task<Void, Never>?
    private var sentRSAPublicKey = false

    public init(host: String, port: UInt16 = 5555, keyPair: ADBKeyPair) {
        self.host = host
        self.port = port
        self.keyPair = keyPair
    }

    public func connect(timeoutSeconds: TimeInterval = 30, onStatus: (@Sendable (String) -> Void)? = nil) async throws {
        guard !isConnected else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw ADBError.connectionFailed("Invalid port \(port)")
        }
        self.statusHandler = onStatus
        self.pendingHandshakeResult = nil
        self.sentRSAPublicKey = false

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        self.nwConnection = conn

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            final class OnceGate: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func enter() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    if done { return false }
                    done = true
                    return true
                }
            }
            let gate = OnceGate()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard gate.enter() else { return }
                    conn.stateUpdateHandler = nil
                    cont.resume()
                case .failed(let err):
                    guard gate.enter() else { return }
                    conn.stateUpdateHandler = nil
                    cont.resume(throwing: ADBError.connectionFailed(err.localizedDescription))
                case .cancelled:
                    guard gate.enter() else { return }
                    conn.stateUpdateHandler = nil
                    cont.resume(throwing: ADBError.connectionClosed)
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }

        // Replace state handler for ongoing connection drops
        conn.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                Task { await self?.handleDisconnect() }
            } else if case .cancelled = state {
                Task { await self?.handleDisconnect() }
            }
        }

        startReceiveLoop()

        // Send CNXN banner
        statusHandler?("TCP 已连接，正在发送 ADB 握手…")
        let banner = "host::\0"
        let cnxn = ADBPacket(
            command: .cnxn,
            arg0: ADBConstants.protocolVersion,
            arg1: ADBConstants.maxPayload,
            payload: banner.data(using: .utf8) ?? Data()
        )
        try await sendPacket(cnxn)

        // Wait for CNXN response (with timeout for user RSA approval)
        let props = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await self.waitForCNXN()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                throw ADBError.timeout("等待 Android 授权超时（请确认设备开启了 5555 端口或网络 ADB 调试）")
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }

        statusHandler?("ADB 授权成功")
        self.deviceProperties = props
        self.isConnected = true
    }

    private func waitForCNXN() async throws -> String {
        if let pending = pendingHandshakeResult {
            pendingHandshakeResult = nil
            return try pending.get()
        }
        return try await withCheckedThrowingContinuation { cont in
            if let pending = pendingHandshakeResult {
                pendingHandshakeResult = nil
                cont.resume(with: pending)
            } else {
                self.cnxnContinuation = cont
            }
        }
    }

    private func completeHandshake(with result: Result<String, Error>) {
        if let cont = cnxnContinuation {
            cnxnContinuation = nil
            cont.resume(with: result)
        } else if pendingHandshakeResult == nil {
            pendingHandshakeResult = result
        }
    }

    public func disconnect() {
        readLoopTask?.cancel()
        readLoopTask = nil
        nwConnection?.cancel()
        nwConnection = nil
        handleDisconnect()
    }

    private func handleDisconnect() {
        isConnected = false
        completeHandshake(with: .failure(ADBError.connectionClosed))
        for (_, cont) in pendingOpens {
            cont.resume(throwing: ADBError.connectionClosed)
        }
        pendingOpens.removeAll()
        let activeStreams = streams.values
        streams.removeAll()
        for stream in activeStreams {
            Task { await stream.didClose() }
        }
    }

    public func openStream(destination: String) async throws -> ADBStream {
        guard isConnected else { throw ADBError.connectionClosed }
        let localId = nextLocalId
        nextLocalId &+= 1
        if nextLocalId == 0 { nextLocalId = 1 }

        var payload = destination.data(using: .utf8) ?? Data()
        payload.append(0)

        let remoteId: UInt32 = try await withCheckedThrowingContinuation { cont in
            pendingOpens[localId] = cont
            Task {
                do {
                    let pkt = ADBPacket(command: .open, arg0: localId, arg1: 0, payload: payload)
                    try await self.sendPacket(pkt)
                } catch {
                    if let c = self.pendingOpens.removeValue(forKey: localId) {
                        c.resume(throwing: error)
                    }
                }
            }
        }

        let stream = ADBStream(localId: localId, remoteId: remoteId, connection: self)
        streams[localId] = stream
        return stream
    }

    public func shell(_ command: String) async throws -> String {
        let stream = try await openStream(destination: "shell:\(command)")
        let data = try await stream.readToEnd()
        await stream.close()
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - Stream Helpers

    func sendWrite(localId: UInt32, remoteId: UInt32, payload: Data) async throws {
        let pkt = ADBPacket(command: .wrte, arg0: localId, arg1: remoteId, payload: payload)
        try await sendPacket(pkt)
    }

    func sendClose(localId: UInt32, remoteId: UInt32) async {
        streams.removeValue(forKey: localId)
        let pkt = ADBPacket(command: .clse, arg0: localId, arg1: remoteId)
        try? await sendPacket(pkt)
    }

    private func sendOkay(localId: UInt32, remoteId: UInt32) async {
        let pkt = ADBPacket(command: .okay, arg0: localId, arg1: remoteId)
        try? await sendPacket(pkt)
    }

    // MARK: - Packet I/O

    private func sendPacket(_ packet: ADBPacket) async throws {
        guard let conn = nwConnection else {
            throw ADBError.connectionClosed
        }
        let data = packet.serialize()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: ADBError.connectionFailed(error.localizedDescription))
                } else {
                    cont.resume()
                }
            })
        }
    }

    private func startReceiveLoop() {
        readLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                do {
                    let chunk = try await self.receiveRawChunk()
                    await self.processIncomingBytes(chunk)
                } catch {
                    await self.handleDisconnect()
                    break
                }
            }
        }
    }

    private func receiveRawChunk() async throws -> Data {
        guard let conn = nwConnection else {
            throw ADBError.connectionClosed
        }
        return try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: ADBError.connectionFailed(error.localizedDescription))
                } else if let data, !data.isEmpty {
                    cont.resume(returning: data)
                } else if isComplete {
                    cont.resume(throwing: ADBError.connectionClosed)
                } else {
                    cont.resume(returning: Data())
                }
            }
        }
    }

    private func processIncomingBytes(_ chunk: Data) async {
        receiveBuffer.append(chunk)
        while receiveBuffer.count >= ADBConstants.headerSize {
            let headerData = Data(receiveBuffer.prefix(ADBConstants.headerSize))
            do {
                let header = try ADBPacket.parseHeader(headerData)
                let totalLen = ADBConstants.headerSize + Int(header.dataLength)
                guard receiveBuffer.count >= totalLen else {
                    return // Wait for full payload
                }
                let payload = Data(receiveBuffer.dropFirst(ADBConstants.headerSize).prefix(Int(header.dataLength)))
                receiveBuffer.removeFirst(totalLen)

                let packet = ADBPacket(command: header.command, arg0: header.arg0, arg1: header.arg1, payload: payload)
                await handlePacket(packet)
            } catch {
                handleDisconnect()
                return
            }
        }
    }

    private func handlePacket(_ packet: ADBPacket) async {
        switch packet.command {
        case .cnxn:
            let props = String(data: packet.payload, encoding: .utf8) ?? ""
            completeHandshake(with: .success(props))

        case .stls:
            completeHandshake(with: .failure(ADBError.tlsRequired))
            disconnect()

        case .auth:
            if packet.arg0 == ADBAuthType.token.rawValue {
                do {
                    if !sentRSAPublicKey {
                        sentRSAPublicKey = true
                        statusHandler?("收到设备令牌，正在验证 RSA 密钥…")
                        let sig = try keyPair.sign(token: packet.payload)
                        let reply = ADBPacket(command: .auth, arg0: ADBAuthType.signature.rawValue, arg1: 0, payload: sig)
                        try await sendPacket(reply)
                    } else {
                        statusHandler?("已发送公钥，请在 Android 手机上点击「允许调试」…")
                        let pub = try keyPair.adbPublicKeyPayload()
                        let reply = ADBPacket(command: .auth, arg0: ADBAuthType.rsaPublicKey.rawValue, arg1: 0, payload: pub)
                        try await sendPacket(reply)
                    }
                } catch {
                    completeHandshake(with: .failure(error))
                }
            }

        case .okay:
            let remoteId = packet.arg0
            let localId = packet.arg1
            if let openCont = pendingOpens.removeValue(forKey: localId) {
                openCont.resume(returning: remoteId)
            } else if let stream = streams[localId] {
                await stream.didReceiveOkay()
            }

        case .wrte:
            let remoteId = packet.arg0
            let localId = packet.arg1
            if let stream = streams[localId] {
                await stream.didReceiveData(packet.payload)
                await sendOkay(localId: localId, remoteId: remoteId)
            }

        case .clse:
            let localId = packet.arg1
            if let openCont = pendingOpens.removeValue(forKey: localId) {
                openCont.resume(throwing: ADBError.streamOpenFailed("Stream rejected by device"))
            } else if let stream = streams.removeValue(forKey: localId) {
                await stream.didClose()
            }

        case .open, .sync:
            break
        }
    }
}
