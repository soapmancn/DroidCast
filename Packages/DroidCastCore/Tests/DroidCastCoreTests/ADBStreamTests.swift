import XCTest
@testable import DroidCastCore

final class ADBStreamTests: XCTestCase {
    /// Regression test for the v1.3.2–v1.4.1 freeze: a frame split across two WRTE packets
    /// made readExact spin on the actor forever, so the second chunk could never be delivered.
    func testReadExactCompletesWhenDataArrivesInChunks() async throws {
        let keyPair = try ADBKeyPair.loadOrCreate(useKeychain: false)
        let connection = ADBConnection(host: "127.0.0.1", port: 5555, keyPair: keyPair)
        let stream = ADBStream(localId: 1, remoteId: 2, delayedAckWindow: nil, connection: connection)

        let reader = Task { try await stream.readExact(10) }
        try await Task.sleep(nanoseconds: 20_000_000)
        await stream.didReceiveData(Data([1, 2, 3, 4]))
        try await Task.sleep(nanoseconds: 20_000_000)
        await stream.didReceiveData(Data([5, 6, 7, 8, 9, 10, 11]))

        let result = try await reader.value
        XCTAssertEqual(result, Data([1, 2, 3, 4, 5, 6, 7, 8, 9, 10]))

        let rest = try await stream.readExact(1)
        XCTAssertEqual(rest, Data([11]))
    }
}
