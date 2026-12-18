import Foundation
import CNIOBoringSSL

/// Implements AOSP `adb/pairing_auth` (SPAKE2 + HKDF-SHA256 + AES-128-GCM).
public final class ADBPairingCipher {
    private var aeadCtx = EVP_AEAD_CTX()
    private var initialized = false
    private var encSequence: UInt64 = 0
    private var decSequence: UInt64 = 0

    public init(sharedSecret: Data) throws {
        var key = [UInt8](repeating: 0, count: 16)
        let info = Array("adb pairing_auth aes-128-gcm key".utf8) // 32 bytes, no NUL

        let hkdfOK = sharedSecret.withUnsafeBytes { secretRaw in
            info.withUnsafeBytes { infoRaw -> Int32 in
                CNIOBoringSSL_HKDF(
                    &key,
                    key.count,
                    CNIOBoringSSL_EVP_sha256(),
                    secretRaw.bindMemory(to: UInt8.self).baseAddress,
                    sharedSecret.count,
                    nil,
                    0,
                    infoRaw.bindMemory(to: UInt8.self).baseAddress,
                    info.count
                )
            }
        }
        guard hkdfOK == 1 else {
            throw ADBError.connectionFailed("HKDF key derivation failed")
        }

        let initOK = key.withUnsafeBytes { keyRaw -> Int32 in
            CNIOBoringSSL_EVP_AEAD_CTX_init(
                &aeadCtx,
                CNIOBoringSSL_EVP_aead_aes_128_gcm(),
                keyRaw.bindMemory(to: UInt8.self).baseAddress,
                key.count,
                0, // EVP_AEAD_DEFAULT_TAG_LENGTH
                nil
            )
        }
        guard initOK == 1 else {
            throw ADBError.connectionFailed("EVP_AEAD_CTX_init failed")
        }
        initialized = true
    }

    deinit {
        if initialized {
            CNIOBoringSSL_EVP_AEAD_CTX_cleanup(&aeadCtx)
        }
    }

    public func encrypt(_ plaintext: Data) throws -> Data {
        var nonce = [UInt8](repeating: 0, count: 12)
        var seqLE = encSequence.littleEndian
        withUnsafeBytes(of: &seqLE) { raw in
            nonce.replaceSubrange(0..<8, with: raw)
        }

        let maxOutLen = plaintext.count + 16
        var out = Data(count: maxOutLen)
        var outLen = 0

        let ok = plaintext.withUnsafeBytes { inRaw in
            out.withUnsafeMutableBytes { outRaw -> Int32 in
                CNIOBoringSSL_EVP_AEAD_CTX_seal(
                    &aeadCtx,
                    outRaw.bindMemory(to: UInt8.self).baseAddress,
                    &outLen,
                    maxOutLen,
                    &nonce,
                    nonce.count,
                    inRaw.bindMemory(to: UInt8.self).baseAddress,
                    plaintext.count,
                    nil,
                    0
                )
            }
        }
        guard ok == 1 else {
            throw ADBError.connectionFailed("AES-128-GCM encrypt failed")
        }
        encSequence &+= 1
        out.count = outLen
        return out
    }

    public func decrypt(_ ciphertext: Data) throws -> Data {
        var nonce = [UInt8](repeating: 0, count: 12)
        var seqLE = decSequence.littleEndian
        withUnsafeBytes(of: &seqLE) { raw in
            nonce.replaceSubrange(0..<8, with: raw)
        }

        var out = Data(count: ciphertext.count)
        var outLen = 0

        let ok = ciphertext.withUnsafeBytes { inRaw in
            out.withUnsafeMutableBytes { outRaw -> Int32 in
                CNIOBoringSSL_EVP_AEAD_CTX_open(
                    &aeadCtx,
                    outRaw.bindMemory(to: UInt8.self).baseAddress,
                    &outLen,
                    ciphertext.count,
                    &nonce,
                    nonce.count,
                    inRaw.bindMemory(to: UInt8.self).baseAddress,
                    ciphertext.count,
                    nil,
                    0
                )
            }
        }
        guard ok == 1 else {
            throw ADBError.authRejected
        }
        decSequence &+= 1
        out.count = outLen
        return out
    }
}

public final class ADBSPAKE2Session {
    public enum Role {
        case client
        case server
    }

    private let ctx: OpaquePointer

    public init(role: Role) throws {
        let clientName = Array("adb pair client".utf8) + [0] // 16 bytes
        let serverName = Array("adb pair server".utf8) + [0] // 16 bytes
        let spakeRole = (role == .client) ? spake2_role_alice : spake2_role_bob
        let myName = (role == .client) ? clientName : serverName
        let theirName = (role == .client) ? serverName : clientName

        guard let created = myName.withUnsafeBytes({ myRaw in
            theirName.withUnsafeBytes { theirRaw in
                CNIOBoringSSL_SPAKE2_CTX_new(
                    spakeRole,
                    myRaw.bindMemory(to: UInt8.self).baseAddress,
                    myName.count,
                    theirRaw.bindMemory(to: UInt8.self).baseAddress,
                    theirName.count
                )
            }
        }) else {
            throw ADBError.connectionFailed("SPAKE2_CTX_new failed")
        }
        self.ctx = created
    }

    deinit {
        CNIOBoringSSL_SPAKE2_CTX_free(ctx)
    }

    public func generateMessage(password: Data) throws -> Data {
        let maxLen = Int(SPAKE2_MAX_MSG_SIZE)
        var msg = Data(count: maxLen)
        var msgLen = 0
        let ok = msg.withUnsafeMutableBytes { msgRaw in
            password.withUnsafeBytes { pwRaw -> Int32 in
                CNIOBoringSSL_SPAKE2_generate_msg(
                    ctx,
                    msgRaw.bindMemory(to: UInt8.self).baseAddress,
                    &msgLen,
                    maxLen,
                    pwRaw.bindMemory(to: UInt8.self).baseAddress,
                    password.count
                )
            }
        }
        guard ok == 1 else {
            throw ADBError.connectionFailed("SPAKE2_generate_msg failed")
        }
        msg.count = msgLen
        return msg
    }

    public func processPeerMessage(_ peerMessage: Data) throws -> Data {
        let maxLen = Int(SPAKE2_MAX_KEY_SIZE)
        var key = Data(count: maxLen)
        var keyLen = 0
        let ok = key.withUnsafeMutableBytes { keyRaw in
            peerMessage.withUnsafeBytes { peerRaw -> Int32 in
                CNIOBoringSSL_SPAKE2_process_msg(
                    ctx,
                    keyRaw.bindMemory(to: UInt8.self).baseAddress,
                    &keyLen,
                    maxLen,
                    peerRaw.bindMemory(to: UInt8.self).baseAddress,
                    peerMessage.count
                )
            }
        }
        guard ok == 1 else {
            throw ADBError.connectionFailed("SPAKE2_process_msg failed（配对码可能不正确）")
        }
        key.count = keyLen
        return key
    }
}

public enum ADBPairingClient {
    private static let packetVersion: UInt8 = 1
    private static let typeSPAKE2Msg: UInt8 = 0
    private static let typePeerInfo: UInt8 = 1
    private static let peerInfoSize = 8192

    /// Pairs this iOS device with an Android 11+ device using its 6-digit Wireless Debugging pairing code.
    /// Returns the paired Android device's GUID on success.
    public static func pair(
        host: String,
        port: UInt16,
        pairingCode: String,
        keyPair: ADBKeyPair,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        let trimmedCode = pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCode.isEmpty else {
            throw ADBError.connectionFailed("请输入 6 位配对码")
        }

        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let transport = ADBPairingTransport()
                defer { transport.close() }

                do {
                    onStatus?("正在连接配对端口 \(host):\(port)…")
                    let tlsCtx = try ADBTLSContext(keyPair: keyPair)
                    try transport.connect(host: host, port: port, context: tlsCtx, timeoutSeconds: 12)

                    onStatus?("TLS 1.3 已建立，正在交换 SPAKE2 密钥…")
                    let exported = try transport.exportKeyingMaterial(label: "adb-label", length: 64)
                    var password = Data(trimmedCode.utf8)
                    password.append(exported)

                    let spake2 = try ADBSPAKE2Session(role: .client)
                    let ourMsg = try spake2.generateMessage(password: password)

                    // Send our SPAKE2_MSG
                    try writePacket(type: typeSPAKE2Msg, payload: ourMsg, to: transport)

                    // Read peer's SPAKE2_MSG
                    let (peerType, peerMsg) = try readPacket(from: transport)
                    guard peerType == typeSPAKE2Msg else {
                        throw ADBError.connectionFailed("收到非预期的配对数据包类型 \(peerType)")
                    }

                    let sharedSecret = try spake2.processPeerMessage(peerMsg)
                    let cipher = try ADBPairingCipher(sharedSecret: sharedSecret)

                    onStatus?("正在验证并交换设备公钥…")
                    // Build 8192-byte PeerInfo: [type=0 (ADB_RSA_PUB_KEY), adbkey.pub zero-padded]
                    let pubKeyPayload = try keyPair.adbPublicKeyPayload()
                    var ourPeerInfo = Data(count: peerInfoSize)
                    ourPeerInfo[0] = 0 // ADB_RSA_PUB_KEY
                    let copyLen = min(pubKeyPayload.count, peerInfoSize - 1)
                    ourPeerInfo.replaceSubrange(1 ..< (1 + copyLen), with: pubKeyPayload.prefix(copyLen))

                    let encryptedPeerInfo = try cipher.encrypt(ourPeerInfo)
                    try writePacket(type: typePeerInfo, payload: encryptedPeerInfo, to: transport)

                    // Read and decrypt peer's PeerInfo
                    let (infoType, encryptedResp) = try readPacket(from: transport)
                    guard infoType == typePeerInfo else {
                        throw ADBError.connectionFailed("收到非预期的 PeerInfo 数据包")
                    }

                    let peerInfo: Data
                    do {
                        peerInfo = try cipher.decrypt(encryptedResp)
                    } catch {
                        throw ADBError.connectionFailed("配对码验证失败，请核对手机上的 6 位配对码后重试")
                    }

                    let guidData = peerInfo.dropFirst().prefix(while: { $0 != 0 })
                    let guid = String(data: guidData, encoding: .utf8) ?? "Android"
                    onStatus?("配对成功！")
                    cont.resume(returning: guid)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private static func writePacket(type: UInt8, payload: Data, to transport: ADBPairingTransport) throws {
        var header = Data(capacity: 6)
        header.append(packetVersion)
        header.append(type)
        header.appendBigEndian(UInt32(payload.count))
        try transport.writeAll(header)
        try transport.writeAll(payload)
    }

    private static func readPacket(from transport: ADBPairingTransport) throws -> (type: UInt8, payload: Data) {
        let header = try transport.readExact(6)
        let version = header[0]
        guard version == packetVersion else {
            throw ADBError.invalidPacket("不支持的配对协议版本 \(version)")
        }
        let type = header[1]
        let length = Int(header.readUInt32BE(at: 2))
        guard length > 0 && length <= peerInfoSize * 2 else {
            throw ADBError.invalidPacket("配对数据包大小异常: \(length)")
        }
        let payload = try transport.readExact(length)
        return (type, payload)
    }
}
