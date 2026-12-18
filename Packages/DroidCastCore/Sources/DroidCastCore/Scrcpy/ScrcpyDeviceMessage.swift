import Foundation

public enum ScrcpyDeviceMessage: Sendable, Equatable {
    case clipboard(String)
    case ackClipboard(sequence: UInt64)

    public static func parse(from buffer: inout Data) -> ScrcpyDeviceMessage? {
        guard !buffer.isEmpty else { return nil }
        let type = buffer[buffer.startIndex]

        switch type {
        case 0: // DEVICE_MSG_TYPE_CLIPBOARD
            guard buffer.count >= 5 else { return nil }
            let len = Int(buffer.readUInt32BE(at: 1))
            guard buffer.count >= 5 + len else { return nil }
            let textData = buffer.subdata(in: (buffer.startIndex + 5) ..< (buffer.startIndex + 5 + len))
            buffer.removeFirst(5 + len)
            let text = String(data: textData, encoding: .utf8) ?? ""
            return .clipboard(text)

        case 1: // DEVICE_MSG_TYPE_ACK_CLIPBOARD
            guard buffer.count >= 9 else { return nil }
            let seq = buffer.readUInt64BE(at: 1)
            buffer.removeFirst(9)
            return .ackClipboard(sequence: seq)

        case 2: // DEVICE_MSG_TYPE_UHID_OUTPUT
            guard buffer.count >= 5 else { return nil }
            let size = Int(buffer.readUInt16BE(at: 3))
            guard buffer.count >= 5 + size else { return nil }
            buffer.removeFirst(5 + size)
            // Ignore UHID output; continue parsing next message if available
            return parse(from: &buffer)

        default:
            // Unknown message type: discard 1 byte to avoid infinite loop
            buffer.removeFirst(1)
            return nil
        }
    }
}
