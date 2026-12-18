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
}
