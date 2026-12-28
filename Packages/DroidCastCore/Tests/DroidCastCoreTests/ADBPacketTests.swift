import XCTest
@testable import DroidCastCore

final class ADBPacketTests: XCTestCase {
    func testChecksumIsByteSum() {
        let data = Data([0x01, 0x02, 0xFF, 0x10])
        XCTAssertEqual(ADBPacket.checksum(of: data), 0x01 + 0x02 + 0xFF + 0x10)
    }

    func testSerializeAndParseRoundTrip() throws {
        let payload = "host::features=shell_v2\0".data(using: .utf8)!
        let packet = ADBPacket(
            command: .cnxn,
            arg0: ADBConstants.protocolVersion,
            arg1: ADBConstants.maxPayload,
            payload: payload
        )

        let bytes = packet.serialize()
        XCTAssertEqual(bytes.count, 24 + payload.count)

        let header = try ADBPacket.parseHeader(bytes.prefix(24))
        XCTAssertEqual(header.command, .cnxn)
        XCTAssertEqual(header.arg0, ADBConstants.protocolVersion)
        XCTAssertEqual(header.arg1, ADBConstants.maxPayload)
        XCTAssertEqual(header.dataLength, UInt32(payload.count))
        XCTAssertEqual(header.dataCheck, ADBPacket.checksum(of: payload))
    }

    func testInvalidMagicThrows() {
        var bytes = ADBPacket(command: .okay, arg0: 1, arg1: 2).serialize()
        bytes[20] ^= 0xFF
        XCTAssertThrowsError(try ADBPacket.parseHeader(bytes.prefix(24)))
    }

    func testSTLSHeaderParsing() throws {
        let packet = ADBPacket(command: .stls, arg0: ADBConstants.protocolVersion, arg1: 0)
        let bytes = packet.serialize()
        let parsed = try ADBPacket.parseHeader(bytes.prefix(24))
        XCTAssertEqual(parsed.command, .stls)
        XCTAssertEqual(parsed.dataLength, 0)
    }

    func testDelayedAckOkayPayload() throws {
        var ackPayload = Data()
        ackPayload.appendLittleEndian(UInt32(65_536))
        let packet = ADBPacket(command: .okay, arg0: 1, arg1: 2, payload: ackPayload)
        let bytes = packet.serialize()
        let header = try ADBPacket.parseHeader(bytes.prefix(24))
        XCTAssertEqual(header.command, .okay)
        XCTAssertEqual(header.dataLength, 4)
        XCTAssertEqual(bytes.subdata(in: 24..<28).readUInt32LE(at: 0), 65_536)
    }

    func testBannerFeatureParsing() {
        XCTAssertTrue(ADBConnection.bannerSupportsFeature("device::ro.product.name=redmi;features=shell_v2,delayed_ack\0", feature: "delayed_ack"))
        XCTAssertFalse(ADBConnection.bannerSupportsFeature("device::ro.product.name=redmi;features=shell_v2,delayed_ack\0", feature: "delayed_ack\0"))
        XCTAssertFalse(ADBConnection.bannerSupportsFeature("device::ro.product.name=redmi", feature: "delayed_ack"))
    }

    func testLockStateAndShellEscaping() {
        XCTAssertTrue(ADBConnection.parseDeviceLocked(from: "deviceLocked=true\nisKeyguardShowing=false"))
        XCTAssertTrue(ADBConnection.parseDeviceLocked(from: "deviceLocked=1"))
        XCTAssertTrue(ADBConnection.parseDeviceLocked(from: "mShowingLockscreen=true"))
        XCTAssertTrue(ADBConnection.parseDeviceLocked(from: "mDreamingLockscreen=true"))
        XCTAssertTrue(ADBConnection.parseDeviceLocked(from: "isStatusBarKeyguard=true"))
        XCTAssertFalse(ADBConnection.parseDeviceLocked(from: "deviceLocked=false\nisKeyguardShowing=false"))
        XCTAssertFalse(ADBConnection.parseDeviceLocked(from: "showing=true"))
        XCTAssertEqual(ADBConnection.numericPinKeycodes("0192"), [7, 8, 16, 9])
        XCTAssertNil(ADBConnection.numericPinKeycodes("ab12"))
        XCTAssertNil(ADBConnection.numericPinKeycodes(""))
        XCTAssertEqual(ADBConnection.shellEscapeSingleQuotes("1234'56"), "'1234'\\''56'")
    }
}
