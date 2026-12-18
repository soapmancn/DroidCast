import XCTest
@testable import DroidCastCore

final class ADBPairingTests: XCTestCase {
    func testTLSContextCreation() throws {
        let keyPair = try ADBKeyPair.loadOrCreate(useKeychain: false)
        let ctx = try ADBTLSContext(keyPair: keyPair)
        let ssl = try ctx.makeSSL()
        XCTAssertNotNil(ssl)
    }

    func testSPAKE2AndAESGCMRoundTrip() throws {
        let password = Data("123456".utf8) + Data(repeating: 0x42, count: 64)

        let client = try ADBSPAKE2Session(role: .client)
        let server = try ADBSPAKE2Session(role: .server)

        let clientMsg = try client.generateMessage(password: password)
        let serverMsg = try server.generateMessage(password: password)

        let clientSecret = try client.processPeerMessage(serverMsg)
        let serverSecret = try server.processPeerMessage(clientMsg)
        XCTAssertEqual(clientSecret, serverSecret)

        let clientCipher = try ADBPairingCipher(sharedSecret: clientSecret)
        let serverCipher = try ADBPairingCipher(sharedSecret: serverSecret)

        let plaintext = Data("Hello Android 11+ Wireless Debugging".utf8)
        let encrypted = try clientCipher.encrypt(plaintext)
        let decrypted = try serverCipher.decrypt(encrypted)
        XCTAssertEqual(decrypted, plaintext)
    }
}
