import Foundation

public enum ADBCommand: UInt32, Sendable {
    case sync = 0x434E5953 // "SYNC"
    case cnxn = 0x4E584E43 // "CNXN"
    case open = 0x4E45504F // "OPEN"
    case okay = 0x59414B4F // "OKAY"
    case clse = 0x45534C43 // "CLSE"
    case wrte = 0x45545257 // "WRTE"
    case auth = 0x48545541 // "AUTH"
    case stls = 0x534C5453 // "STLS"
}

public enum ADBAuthType: UInt32, Sendable {
    case token = 1
    case signature = 2
    case rsaPublicKey = 3
}

public enum ADBConstants {
    public static let protocolVersion: UInt32 = 0x0100_0001
    public static let maxPayload: UInt32 = 256 * 1024
    public static let headerSize = 24
}

public struct ADBPacket: Sendable, Equatable {
    public let command: ADBCommand
    public let arg0: UInt32
    public let arg1: UInt32
    public let payload: Data

    public init(command: ADBCommand, arg0: UInt32, arg1: UInt32, payload: Data = Data()) {
        self.command = command
        self.arg0 = arg0
        self.arg1 = arg1
        self.payload = payload
    }

    public static func checksum(of data: Data) -> UInt32 {
        var sum: UInt32 = 0
        for byte in data {
            sum = sum &+ UInt32(byte)
        }
        return sum
    }

    public var magic: UInt32 {
        command.rawValue ^ 0xFFFF_FFFF
    }

    public func serialize() -> Data {
        var data = Data(capacity: ADBConstants.headerSize + payload.count)
        data.appendLittleEndian(command.rawValue)
        data.appendLittleEndian(arg0)
        data.appendLittleEndian(arg1)
        data.appendLittleEndian(UInt32(payload.count))
        data.appendLittleEndian(Self.checksum(of: payload))
        data.appendLittleEndian(magic)
        data.append(payload)
        return data
    }

    public static func parseHeader(_ header: Data) throws -> (command: ADBCommand, arg0: UInt32, arg1: UInt32, dataLength: UInt32, dataCheck: UInt32) {
        guard header.count == ADBConstants.headerSize else {
            throw ADBError.invalidPacket("Header must be 24 bytes, got \(header.count)")
        }
        let rawCmd = header.readUInt32LE(at: 0)
        let arg0 = header.readUInt32LE(at: 4)
        let arg1 = header.readUInt32LE(at: 8)
        let length = header.readUInt32LE(at: 12)
        let check = header.readUInt32LE(at: 16)
        let magic = header.readUInt32LE(at: 20)

        guard magic == (rawCmd ^ 0xFFFF_FFFF) else {
            throw ADBError.invalidPacket("Invalid ADB magic for command 0x\(String(rawCmd, radix: 16))")
        }
        guard let cmd = ADBCommand(rawValue: rawCmd) else {
            throw ADBError.invalidPacket("Unknown ADB command 0x\(String(rawCmd, radix: 16))")
        }
        guard length <= ADBConstants.maxPayload else {
            throw ADBError.invalidPacket("Payload too large: \(length)")
        }
        return (cmd, arg0, arg1, length, check)
    }
}

public enum ADBError: Error, LocalizedError, Sendable {
    case connectionFailed(String)
    case connectionClosed
    case invalidPacket(String)
    case authRejected
    case tlsRequired
    case tlsPairingRequired
    case keyGenerationFailed(String)
    case streamClosed
    case streamOpenFailed(String)
    case timeout(String)
    case syncError(String)

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let msg): return "ADB 连接失败: \(msg)"
        case .connectionClosed: return "ADB 连接已断开"
        case .invalidPacket(let msg): return "ADB 数据包异常: \(msg)"
        case .authRejected: return "ADB 授权被拒绝，请在 Android 手机上点击「允许调试」。"
        case .tlsRequired: return "当前连接的是 Android 11+「无线调试」TLS 加密端口，正在尝试 TLS 握手。"
        case .tlsPairingRequired: return "设备尚未与本机配对。请先点击右上角「配对」输入手机上的 6 位无线调试配对码完成配对，然后再连接。"
        case .keyGenerationFailed(let msg): return "ADB 密钥错误: \(msg)"
        case .streamClosed: return "ADB 数据流已关闭"
        case .streamOpenFailed(let msg): return "无法打开 ADB 数据流: \(msg)"
        case .timeout(let msg): return "ADB 超时: \(msg)"
        case .syncError(let msg): return "ADB 文件传输错误: \(msg)"
        }
    }
}

extension Data {
    mutating func appendLittleEndian(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendLittleEndian(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }

    mutating func appendBigEndian(_ value: UInt16) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    mutating func appendBigEndian(_ value: UInt32) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    mutating func appendBigEndian(_ value: UInt64) {
        var be = value.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        let sub = self[startIndex + offset ..< startIndex + offset + 4]
        return sub.withUnsafeBytes { raw in
            var val: UInt32 = 0
            memcpy(&val, raw.baseAddress!, 4)
            return UInt32(littleEndian: val)
        }
    }

    func readUInt16BE(at offset: Int) -> UInt16 {
        let sub = self[startIndex + offset ..< startIndex + offset + 2]
        return sub.withUnsafeBytes { raw in
            var val: UInt16 = 0
            memcpy(&val, raw.baseAddress!, 2)
            return UInt16(bigEndian: val)
        }
    }

    func readUInt32BE(at offset: Int) -> UInt32 {
        let sub = self[startIndex + offset ..< startIndex + offset + 4]
        return sub.withUnsafeBytes { raw in
            var val: UInt32 = 0
            memcpy(&val, raw.baseAddress!, 4)
            return UInt32(bigEndian: val)
        }
    }

    func readUInt64BE(at offset: Int) -> UInt64 {
        let sub = self[startIndex + offset ..< startIndex + offset + 8]
        return sub.withUnsafeBytes { raw in
            var val: UInt64 = 0
            memcpy(&val, raw.baseAddress!, 8)
            return UInt64(bigEndian: val)
        }
    }
}
