import XCTest
@testable import DroidCastCore

final class ADBSyncTests: XCTestCase {
    func testSyncCodecFraming() {
        let req = ADBSyncCodec.encodeRequest(tag: "LIST", path: "/sdcard")
        XCTAssertEqual(String(data: req.prefix(4), encoding: .ascii), "LIST")
        XCTAssertEqual(req.readUInt32LE(at: 4), 7)
        XCTAssertEqual(String(data: req.dropFirst(8), encoding: .utf8), "/sdcard")

        let chunk = ADBSyncCodec.encodeDataChunk(Data([1, 2, 3]))
        XCTAssertEqual(String(data: chunk.prefix(4), encoding: .ascii), "DATA")
        XCTAssertEqual(chunk.readUInt32LE(at: 4), 3)

        let done = ADBSyncCodec.encodeDone(mtime: 1_700_000_000)
        XCTAssertEqual(String(data: done.prefix(4), encoding: .ascii), "DONE")
        XCTAssertEqual(done.readUInt32LE(at: 4), 1_700_000_000)
    }

    func testFileEntryDirectoryFlag() {
        let dir = ADBFileEntry(name: "Download", path: "/sdcard/Download", mode: 0o040755, size: 0, modifiedTime: 0)
        let file = ADBFileEntry(name: "test.txt", path: "/sdcard/test.txt", mode: 0o100644, size: 128, modifiedTime: 0)
        XCTAssertTrue(dir.isDirectory)
        XCTAssertFalse(file.isDirectory)
    }
}
