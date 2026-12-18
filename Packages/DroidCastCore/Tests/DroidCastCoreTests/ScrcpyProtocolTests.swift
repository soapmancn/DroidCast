import XCTest
@testable import DroidCastCore

final class ScrcpyProtocolTests: XCTestCase {
    func testInjectTouchSerialization() {
        let msg = ScrcpyControlMessage.injectTouch(
            action: .down,
            pointerId: ScrcpyControlMessage.pointerIdGenericFinger,
            x: 540,
            y: 1200,
            width: 1080,
            height: 2400,
            pressure: 1.0
        )
        let data = msg.serialize()
        XCTAssertEqual(data.count, 32)
        XCTAssertEqual(data[0], ScrcpyControlMessageType.injectTouchEvent.rawValue)
        XCTAssertEqual(data[1], AndroidMotionAction.down.rawValue)
        XCTAssertEqual(data.readUInt64BE(at: 2), ScrcpyControlMessage.pointerIdGenericFinger)
        XCTAssertEqual(data.readUInt32BE(at: 10), 540)
        XCTAssertEqual(data.readUInt32BE(at: 14), 1200)
        XCTAssertEqual(data.readUInt16BE(at: 18), 1080)
        XCTAssertEqual(data.readUInt16BE(at: 20), 2400)
        XCTAssertEqual(data.readUInt16BE(at: 22), 0xFFFF)
    }

    func testSetClipboardWithPasteSerialization() {
        let msg = ScrcpyControlMessage.setClipboard(sequence: 42, paste: true, text: "你好DroidCast")
        let data = msg.serialize()
        XCTAssertEqual(data[0], ScrcpyControlMessageType.setClipboard.rawValue)
        XCTAssertEqual(data.readUInt64BE(at: 1), 42)
        XCTAssertEqual(data[9], 1)
        let len = Int(data.readUInt32BE(at: 10))
        let text = String(data: data.subdata(in: 14 ..< (14 + len)), encoding: .utf8)
        XCTAssertEqual(text, "你好DroidCast")
    }

    func testDeviceClipboardMessageParsing() {
        var buf = Data()
        buf.append(0)
        let text = "Hello from Android"
        let utf8 = Data(text.utf8)
        buf.appendBigEndian(UInt32(utf8.count))
        buf.append(utf8)

        let parsed = ScrcpyDeviceMessage.parse(from: &buf)
        XCTAssertEqual(parsed, .clipboard(text))
        XCTAssertTrue(buf.isEmpty)
    }

    func testVideoPacketHeaderFlags() throws {
        var header = Data()
        let ptsFlags = ScrcpyVideoPacketHeader.flagKeyFrame | 123_456
        header.appendBigEndian(ptsFlags)
        header.appendBigEndian(UInt32(2048))

        let parsed = try ScrcpyVideoPacketHeader(headerData: header)
        XCTAssertFalse(parsed.isConfig)
        XCTAssertTrue(parsed.isKeyFrame)
        XCTAssertEqual(parsed.pts, 123_456)
        XCTAssertEqual(parsed.payloadSize, 2048)
    }

    func testAnnexBToAVCCAndSPSPPS() {
        let sps = Data([0x67, 0x42, 0x00, 0x1E])
        let pps = Data([0x68, 0xCE, 0x3C, 0x80])
        let idr = Data([0x65, 0x88, 0x84, 0x21])

        var annexB = Data()
        annexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        annexB.append(sps)
        annexB.append(contentsOf: [0x00, 0x00, 0x01])
        annexB.append(pps)
        annexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        annexB.append(idr)

        let extracted = H264AnnexBParser.extractSPSPPS(from: annexB)
        XCTAssertEqual(extracted.sps, sps)
        XCTAssertEqual(extracted.pps, pps)

        let avcc = H264AnnexBParser.convertToAVCC(annexB)
        XCTAssertEqual(avcc.count, 4 + idr.count)
        XCTAssertEqual(avcc.readUInt32BE(at: 0), UInt32(idr.count))

        let singlePass = H264AnnexBParser.parseH264Frame(annexB)
        XCTAssertEqual(singlePass.sps, sps)
        XCTAssertEqual(singlePass.pps, pps)
        XCTAssertEqual(singlePass.avcc, avcc)
    }

    func testHEVCAnnexBParsing() {
        let vps = Data([0x40, 0x01, 0x0C, 0x01]) // NAL type 32 (32 << 1 = 0x40)
        let sps = Data([0x42, 0x01, 0x01, 0x01]) // NAL type 33 (33 << 1 = 0x42)
        let pps = Data([0x44, 0x01, 0xC1, 0x73]) // NAL type 34 (34 << 1 = 0x44)
        let idr = Data([0x26, 0x01, 0xAF, 0x09]) // NAL type 19 (19 << 1 = 0x26)

        var annexB = Data()
        annexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        annexB.append(vps)
        annexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        annexB.append(sps)
        annexB.append(contentsOf: [0x00, 0x00, 0x01])
        annexB.append(pps)
        annexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        annexB.append(idr)

        let parsed = H264AnnexBParser.parseHEVCFrame(annexB)
        XCTAssertEqual(parsed.vps, vps)
        XCTAssertEqual(parsed.sps, sps)
        XCTAssertEqual(parsed.pps, pps)
        XCTAssertEqual(parsed.hvcc.count, 4 + idr.count)
        XCTAssertEqual(parsed.hvcc.readUInt32BE(at: 0), UInt32(idr.count))
    }
}
