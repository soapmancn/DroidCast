import Foundation

public actor ADBConnection {
    public let host: String
    public let port: UInt16
    public private(set) var deviceProperties: String = ""
    public private(set) var isConnected = false
    public private(set) var supportsDelayedAck = false

    private let keyPair: ADBKeyPair
    private var transport: ADBSocketTransport?

    private var nextLocalId: UInt32 = 1
    private var streams: [UInt32: ADBStream] = [:]
    private var pendingOpens: [UInt32: CheckedContinuation<ADBStream, Error>] = [:]
    private var cnxnContinuation: CheckedContinuation<String, Error>?
    private var pendingHandshakeResult: Result<String, Error>?
    private var statusHandler: (@Sendable (String) -> Void)?

    private var receiveBuffer = Data()
    private var receiveOffset = 0
    private var sentRSAPublicKey = false
    private var upgradedToTLS = false
    private var readLoopTask: Task<Void, Never>?
    private var incomingContinuation: AsyncStream<Data>.Continuation?
    private var pendingAckBytes: [UInt32: (remoteId: UInt32, bytes: UInt32)] = [:]
    private var ackFlushTask: Task<Void, Never>?

    private static let initialDelayedAckBytes: UInt32 = 4 * 1024 * 1024
    private static let ackBatchThreshold: UInt32 = 131_072 // 128 KB

    public init(host: String, port: UInt16 = 5555, keyPair: ADBKeyPair) {
        self.host = host
        self.port = port
        self.keyPair = keyPair
    }

    public func connect(timeoutSeconds: TimeInterval = 30, onStatus: (@Sendable (String) -> Void)? = nil) async throws {
        guard !isConnected else { return }
        self.statusHandler = onStatus
        self.pendingHandshakeResult = nil
        self.sentRSAPublicKey = false
        self.upgradedToTLS = false
        self.supportsDelayedAck = false
        self.receiveBuffer.removeAll(keepingCapacity: false)
        self.receiveOffset = 0

        let sock = ADBSocketTransport()
        self.transport = sock

        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        self.incomingContinuation = continuation
        self.readLoopTask?.cancel()
        self.readLoopTask = Task { [weak self] in
            for await chunk in stream {
                await self?.processIncomingBytes(chunk)
            }
        }

        try await sock.start(
            host: host,
            port: port,
            timeoutSeconds: 15,
            onData: { data in
                continuation.yield(data)
            },
            onClose: { [weak self] err in
                continuation.finish()
                Task { await self?.handleDisconnect(error: err) }
            }
        )

        // Advertise delayed_ack without trailing NUL so AOSP adbd's std::string banner matches "delayed_ack" exactly
        statusHandler?("TCP 已连接，正在发送 ADB 握手…")
        let banner = "host::features=delayed_ack"
        let cnxn = ADBPacket(
            command: .cnxn,
            arg0: ADBConstants.protocolVersion,
            arg1: ADBConstants.maxPayload,
            payload: banner.data(using: .utf8) ?? Data()
        )
        try await sendPacket(cnxn)

        // Wait for CNXN response (with timeout for user RSA approval or TLS)
        let props = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await self.waitForCNXN()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                throw ADBError.timeout("等待 Android 授权超时")
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }

        statusHandler?("ADB 授权成功")
        self.deviceProperties = props
        self.supportsDelayedAck = Self.bannerSupportsFeature(props, feature: "delayed_ack")
        self.isConnected = true
    }

    static func bannerSupportsFeature(_ banner: String, feature: String) -> Bool {
        let cleaned = banner.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
        let pieces = cleaned.split(separator: ":", omittingEmptySubsequences: false)
        guard pieces.count > 2 else { return false }
        for prop in pieces[2].split(separator: ";") {
            let kv = prop.split(separator: "=", maxSplits: 1)
            if kv.count == 2 && kv[0] == "features" {
                let features = kv[1].split(separator: ",").map(String.init)
                return features.contains(feature)
            }
        }
        return false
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
        ackFlushTask?.cancel()
        ackFlushTask = nil
        pendingAckBytes.removeAll()
        incomingContinuation?.finish()
        incomingContinuation = nil
        readLoopTask?.cancel()
        readLoopTask = nil
        transport?.close()
        transport = nil
        handleDisconnect(error: nil)
    }

    private func handleDisconnect(error: Error?) {
        ackFlushTask?.cancel()
        ackFlushTask = nil
        pendingAckBytes.removeAll()
        isConnected = false
        let handshakeErr: Error = error ?? (upgradedToTLS ? ADBError.tlsPairingRequired : ADBError.connectionClosed)
        completeHandshake(with: .failure(handshakeErr))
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

    public func openStream(destination: String, timeoutSeconds: TimeInterval = 5) async throws -> ADBStream {
        guard isConnected else { throw ADBError.connectionClosed }
        let localId = nextLocalId
        nextLocalId &+= 1
        if nextLocalId == 0 { nextLocalId = 1 }

        var payload = destination.data(using: .utf8) ?? Data()
        payload.append(0)

        let openArg1: UInt32 = supportsDelayedAck ? Self.initialDelayedAckBytes : 0

        // The stream is created and registered inside the OKAY handler (same actor turn), so a WRTE that
        // arrives in the same TCP chunk right after the OKAY (e.g. scrcpy's dummy byte) is never dropped.
        let stream: ADBStream = try await withThrowingTaskGroup(of: ADBStream.self) { group in
            group.addTask {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { cont in
                        Task {
                            await self.registerAndSendOpen(localId: localId, arg1: openArg1, payload: payload, cont: cont)
                        }
                    }
                } onCancel: {
                    Task { await self.cancelPendingOpen(localId: localId, error: CancellationError()) }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                await self.cancelPendingOpen(localId: localId, error: ADBError.timeout("打开 ADB 流超时: \(destination)"))
                throw ADBError.timeout("打开 ADB 流超时: \(destination)")
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }

        return stream
    }

    private func registerAndSendOpen(
        localId: UInt32,
        arg1: UInt32,
        payload: Data,
        cont: CheckedContinuation<ADBStream, Error>
    ) async {
        guard isConnected else {
            cont.resume(throwing: ADBError.connectionClosed)
            return
        }
        pendingOpens[localId] = cont
        do {
            let pkt = ADBPacket(command: .open, arg0: localId, arg1: arg1, payload: payload)
            try await sendPacket(pkt)
        } catch {
            if let c = pendingOpens.removeValue(forKey: localId) {
                c.resume(throwing: error)
            }
        }
    }

    private func cancelPendingOpen(localId: UInt32, error: Error) {
        if let c = pendingOpens.removeValue(forKey: localId) {
            c.resume(throwing: error)
        }
    }

    public func shell(_ command: String) async throws -> String {
        let stream = try await openStream(destination: "shell:\(command)")
        let data = try await stream.readToEnd()
        await stream.close()
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - Device Lock Detection & Auto-Unlock

    public static func parseDeviceLocked(from dumpsysOutput: String) -> Bool {
        if dumpsysOutput.contains("deviceLocked=true")
            || dumpsysOutput.contains("deviceLocked=1")
            || dumpsysOutput.contains("isKeyguardShowing=true")
            || dumpsysOutput.contains("mShowingLockscreen=true")
            || dumpsysOutput.contains("mDreamingLockscreen=true")
            || dumpsysOutput.contains("isStatusBarKeyguard=true") {
            return true
        }
        return false
    }

    public static func numericPinKeycodes(_ pin: String) -> [Int]? {
        guard !pin.isEmpty else { return nil }
        var codes: [Int] = []
        codes.reserveCapacity(pin.count)
        for scalar in pin.unicodeScalars {
            guard scalar.value >= 48 && scalar.value <= 57 else {
                return nil
            }
            codes.append(7 + Int(scalar.value - 48)) // KEYCODE_0 = 7 .. KEYCODE_9 = 16
        }
        return codes
    }

    public static func shellEscapeSingleQuotes(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public func isDeviceLocked() async -> Bool {
        let cmd = "dumpsys window 2>/dev/null | grep -E 'mShowingLockscreen=|mDreamingLockscreen=|isStatusBarKeyguard=|isKeyguardShowing=' | head -n 8 ; dumpsys trust 2>/dev/null | grep -E 'deviceLocked=' | head -n 2"
        guard let output = try? await shell(cmd) else { return false }
        return Self.parseDeviceLocked(from: output)
    }

    public func dismissKeyguardMenuWake() async {
        _ = try? await shell("input keyevent 224")
        try? await Task.sleep(nanoseconds: 250_000_000)
        _ = try? await shell("input keyevent 82")
        try? await Task.sleep(nanoseconds: 450_000_000)
    }

    public func unlockDevice(pin: String, swipeUp: Bool, width: Int, height: Int) async throws {
        guard !pin.isEmpty else { return }
        let fallbackW = max(width, 720)
        let fallbackH = max(height, 1280)

        // Wake display first and give HyperOS touch surface time to come online
        _ = try? await shell("input keyevent 224")
        try? await Task.sleep(nanoseconds: 420_000_000)

        if swipeUp {
            let swipeCmd = """
            sz=$(wm size 2>/dev/null | awk -F': ' '/Physical size|Override size/{s=$2} END{print s}')
            w=\(fallbackW); h=\(fallbackH)
            if [ -n "$sz" ]; then pw=${sz%x*}; ph=${sz#*x}; if [ "$pw" -gt 0 ] 2>/dev/null && [ "$ph" -gt 0 ] 2>/dev/null; then w=$pw; h=$ph; fi; fi
            cx=$((w / 2)); sy=$((h * 4 / 5)); ey=$((h / 4))
            input swipe "$cx" "$sy" "$cx" "$ey" 220
            """
            _ = try? await shell(swipeCmd)
            try? await Task.sleep(nanoseconds: 550_000_000)
        }

        if let keycodes = Self.numericPinKeycodes(pin) {
            let seq = (keycodes + [66]).map(String.init).joined(separator: " ")
            _ = try await shell("input keyevent \(seq)")
        } else {
            let escaped = Self.shellEscapeSingleQuotes(pin)
            _ = try await shell("input text \(escaped) && input keyevent 66")
        }
    }

    // MARK: - Stream Helpers

    func sendWrite(localId: UInt32, remoteId: UInt32, payload: Data) async throws {
        let pkt = ADBPacket(command: .wrte, arg0: localId, arg1: remoteId, payload: payload)
        try await sendPacket(pkt)
    }

    func sendClose(localId: UInt32, remoteId: UInt32) async {
        if let pending = pendingAckBytes.removeValue(forKey: localId), pending.bytes > 0 {
            sendOkay(localId: localId, remoteId: pending.remoteId, ackBytes: pending.bytes)
        }
        streams.removeValue(forKey: localId)
        let pkt = ADBPacket(command: .clse, arg0: localId, arg1: remoteId)
        try? await sendPacket(pkt)
    }

    private func sendOkay(localId: UInt32, remoteId: UInt32, ackBytes: UInt32? = nil) {
        var payload = Data()
        if let ackBytes {
            payload.appendLittleEndian(ackBytes)
        }
        let pkt = ADBPacket(command: .okay, arg0: localId, arg1: remoteId, payload: payload)
        transport?.send(pkt.serialize())
    }

    private func queueDelayedAck(localId: UInt32, remoteId: UInt32, bytes: UInt32) {
        let updated = (pendingAckBytes[localId]?.bytes ?? 0) &+ bytes
        if updated >= Self.ackBatchThreshold {
            pendingAckBytes.removeValue(forKey: localId)
            sendOkay(localId: localId, remoteId: remoteId, ackBytes: updated)
        } else {
            pendingAckBytes[localId] = (remoteId, updated)
            if ackFlushTask == nil {
                ackFlushTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 30_000_000) // 30ms coalesce
                    await self?.flushPendingAcks()
                }
            }
        }
    }

    private func flushPendingAcks() {
        ackFlushTask = nil
        guard !pendingAckBytes.isEmpty else { return }
        let snapshot = pendingAckBytes
        pendingAckBytes.removeAll(keepingCapacity: true)
        for (localId, entry) in snapshot where entry.bytes > 0 {
            sendOkay(localId: localId, remoteId: entry.remoteId, ackBytes: entry.bytes)
        }
    }

    // MARK: - Packet I/O

    private func sendPacket(_ packet: ADBPacket) async throws {
        guard let transport else {
            throw ADBError.connectionClosed
        }
        transport.send(packet.serialize())
    }

    private func processIncomingBytes(_ chunk: Data) async {
        receiveBuffer.append(chunk)
        while receiveBuffer.count - receiveOffset >= ADBConstants.headerSize {
            let headerStart = receiveBuffer.startIndex + receiveOffset
            let headerData = Data(receiveBuffer[headerStart ..< (headerStart + ADBConstants.headerSize)])
            do {
                let header = try ADBPacket.parseHeader(headerData)
                let totalLen = ADBConstants.headerSize + Int(header.dataLength)
                guard receiveBuffer.count - receiveOffset >= totalLen else {
                    break
                }
                let payloadStart = headerStart + ADBConstants.headerSize
                let payload = Data(receiveBuffer[payloadStart ..< (payloadStart + Int(header.dataLength))])
                receiveOffset += totalLen

                let packet = ADBPacket(command: header.command, arg0: header.arg0, arg1: header.arg1, payload: payload)
                await handlePacket(packet)
            } catch {
                handleDisconnect(error: error)
                return
            }
        }

        if receiveOffset >= receiveBuffer.count {
            receiveBuffer.removeAll(keepingCapacity: true)
            receiveOffset = 0
        } else if receiveOffset >= 65_536 {
            receiveBuffer.removeFirst(receiveOffset)
            receiveOffset = 0
        }
    }

    private func handlePacket(_ packet: ADBPacket) async {
        switch packet.command {
        case .cnxn:
            let props = String(data: packet.payload, encoding: .utf8) ?? ""
            completeHandshake(with: .success(props))

        case .stls:
            do {
                statusHandler?("正在进行 TLS 1.3 加密握手…")
                upgradedToTLS = true
                try await sendPacket(ADBPacket(command: .stls, arg0: 0x0100_0000, arg1: 0))
                guard let transport else { throw ADBError.connectionClosed }
                let ctx = try ADBTLSContext(keyPair: keyPair)
                try await transport.upgradeToTLS(context: ctx)
                statusHandler?("TLS 握手成功，等待设备授权…")
            } catch {
                completeHandshake(with: .failure(error))
                disconnect()
            }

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
            let ackBytes: Int = packet.payload.count >= 4 ? Int(packet.payload.readUInt32LE(at: 0)) : 0
            if let openCont = pendingOpens.removeValue(forKey: localId) {
                let window: Int? = supportsDelayedAck
                    ? (packet.payload.count >= 4 ? ackBytes : Int(Self.initialDelayedAckBytes))
                    : nil
                let stream = ADBStream(localId: localId, remoteId: remoteId, delayedAckWindow: window, connection: self)
                streams[localId] = stream
                openCont.resume(returning: stream)
            } else if let stream = streams[localId] {
                await stream.didReceiveOkay(ackBytes: ackBytes)
            } else {
                // OKAY for an open that already timed out/was cancelled: close it on the device side.
                let pkt = ADBPacket(command: .clse, arg0: localId, arg1: remoteId)
                transport?.send(pkt.serialize())
            }

        case .wrte:
            let remoteId = packet.arg0
            let localId = packet.arg1
            if let stream = streams[localId] {
                if supportsDelayedAck {
                    queueDelayedAck(localId: localId, remoteId: remoteId, bytes: UInt32(packet.payload.count))
                } else {
                    sendOkay(localId: localId, remoteId: remoteId, ackBytes: nil)
                }
                await stream.didReceiveData(packet.payload)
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
