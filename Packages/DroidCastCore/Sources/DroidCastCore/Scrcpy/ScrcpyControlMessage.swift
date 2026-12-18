import Foundation

public enum ScrcpyControlMessageType: UInt8, Sendable {
    case injectKeycode = 0
    case injectText = 1
    case injectTouchEvent = 2
    case injectScrollEvent = 3
    case backOrScreenOn = 4
    case expandNotificationPanel = 5
    case expandSettingsPanel = 6
    case collapsePanels = 7
    case getClipboard = 8
    case setClipboard = 9
    case setScreenPowerMode = 10
    case rotateDevice = 11
}

public enum AndroidKeyAction: UInt8, Sendable {
    case down = 0
    case up = 1
}

public enum AndroidMotionAction: UInt8, Sendable {
    case down = 0
    case up = 1
    case move = 2
}

public enum AndroidKeyCode: UInt32, Sendable {
    case home = 3
    case back = 4
    case volumeUp = 24
    case volumeDown = 25
    case power = 26
    case enter = 66
    case del = 67
    case appSwitch = 187
}

public enum ScrcpyScreenPowerMode: UInt8, Sendable {
    case off = 0
    case normal = 2
}

public enum ScrcpyCopyKey: UInt8, Sendable {
    case none = 0
    case copy = 1
    case cut = 2
}

public enum ScrcpyControlMessage: Sendable {
    case injectKeycode(action: AndroidKeyAction, keycode: UInt32, repeatCount: UInt32 = 0, metastate: UInt32 = 0)
    case injectText(String)
    case injectTouch(action: AndroidMotionAction, pointerId: UInt64, x: Int32, y: Int32, width: UInt16, height: UInt16, pressure: Float)
    case injectScroll(x: Int32, y: Int32, width: UInt16, height: UInt16, hScroll: Float, vScroll: Float)
    case backOrScreenOn(action: AndroidKeyAction)
    case expandNotificationPanel
    case expandSettingsPanel
    case collapsePanels
    case getClipboard(copyKey: ScrcpyCopyKey = .none)
    case setClipboard(sequence: UInt64, paste: Bool, text: String)
    case setScreenPowerMode(ScrcpyScreenPowerMode)
    case rotateDevice

    public static let pointerIdGenericFinger: UInt64 = UInt64(bitPattern: -2)
    public static let maxInjectTextLength = 300
    public static let maxClipboardLength = (1 << 18) - 14

    public func serialize() -> Data {
        var data = Data()
        switch self {
        case let .injectKeycode(action, keycode, repeatCount, metastate):
            data.append(ScrcpyControlMessageType.injectKeycode.rawValue)
            data.append(action.rawValue)
            data.appendBigEndian(keycode)
            data.appendBigEndian(repeatCount)
            data.appendBigEndian(metastate)

        case let .injectText(text):
            data.append(ScrcpyControlMessageType.injectText.rawValue)
            let utf8 = truncateUTF8(text, maxBytes: Self.maxInjectTextLength)
            data.appendBigEndian(UInt32(utf8.count))
            data.append(utf8)

        case let .injectTouch(action, pointerId, x, y, width, height, pressure):
            data.append(ScrcpyControlMessageType.injectTouchEvent.rawValue)
            data.append(action.rawValue)
            data.appendBigEndian(pointerId)
            data.appendBigEndian(UInt32(bitPattern: x))
            data.appendBigEndian(UInt32(bitPattern: y))
            data.appendBigEndian(width)
            data.appendBigEndian(height)
            let clamped = max(0.0, min(1.0, pressure))
            let fp16 = clamped >= 1.0 ? UInt16.max : UInt16(clamped * 65535.0)
            data.appendBigEndian(fp16)
            data.appendBigEndian(UInt32(0)) // action_button
            data.appendBigEndian(UInt32(0)) // buttons

        case let .injectScroll(x, y, width, height, hScroll, vScroll):
            data.append(ScrcpyControlMessageType.injectScrollEvent.rawValue)
            data.appendBigEndian(UInt32(bitPattern: x))
            data.appendBigEndian(UInt32(bitPattern: y))
            data.appendBigEndian(width)
            data.appendBigEndian(height)
            let hFP = floatToI16FP(hScroll)
            let vFP = floatToI16FP(vScroll)
            data.appendBigEndian(UInt16(bitPattern: hFP))
            data.appendBigEndian(UInt16(bitPattern: vFP))
            data.appendBigEndian(UInt32(0)) // buttons

        case let .backOrScreenOn(action):
            data.append(ScrcpyControlMessageType.backOrScreenOn.rawValue)
            data.append(action.rawValue)

        case .expandNotificationPanel:
            data.append(ScrcpyControlMessageType.expandNotificationPanel.rawValue)

        case .expandSettingsPanel:
            data.append(ScrcpyControlMessageType.expandSettingsPanel.rawValue)

        case .collapsePanels:
            data.append(ScrcpyControlMessageType.collapsePanels.rawValue)

        case let .getClipboard(copyKey):
            data.append(ScrcpyControlMessageType.getClipboard.rawValue)
            data.append(copyKey.rawValue)

        case let .setClipboard(sequence, paste, text):
            data.append(ScrcpyControlMessageType.setClipboard.rawValue)
            data.appendBigEndian(sequence)
            data.append(paste ? 1 : 0)
            let utf8 = truncateUTF8(text, maxBytes: Self.maxClipboardLength)
            data.appendBigEndian(UInt32(utf8.count))
            data.append(utf8)

        case let .setScreenPowerMode(mode):
            data.append(ScrcpyControlMessageType.setScreenPowerMode.rawValue)
            data.append(mode.rawValue)

        case .rotateDevice:
            data.append(ScrcpyControlMessageType.rotateDevice.rawValue)
        }
        return data
    }

    private func truncateUTF8(_ text: String, maxBytes: Int) -> Data {
        let raw = Data(text.utf8)
        if raw.count <= maxBytes {
            return raw
        }
        var end = maxBytes
        // Avoid cutting in the middle of a multi-byte UTF-8 sequence
        while end > 0 && (raw[end] & 0xC0) == 0x80 {
            end -= 1
        }
        return raw.prefix(end)
    }

    private func floatToI16FP(_ value: Float) -> Int16 {
        let clamped = max(-1.0, min(1.0, value))
        if clamped >= 1.0 { return Int16.max }
        if clamped <= -1.0 { return Int16.min }
        return Int16(clamped * 32767.0)
    }
}
