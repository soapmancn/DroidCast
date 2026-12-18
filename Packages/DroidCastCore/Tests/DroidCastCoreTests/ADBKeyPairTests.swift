import XCTest
import Security
@testable import DroidCastCore

final class ADBKeyPairTests: XCTestCase {
    func testKeyGenerationAndAndroidPubKeyFormat() throws {
        let keyPair = try ADBKeyPair.loadOrCreate(useKeychain: false)
        let rawStruct = try keyPair.encodeAndroidRSAPublicKey()
        XCTAssertEqual(rawStruct.count, 524)

        let wordLen = rawStruct.readUInt32LE(at: 0)
        XCTAssertEqual(wordLen, 64)

        let exponent = rawStruct.readUInt32LE(at: 520)
        XCTAssertEqual(exponent, 65537)

        let payload = try keyPair.adbPublicKeyPayload(label: "test@ios")
        XCTAssertEqual(payload.last, 0)
        let str = String(data: payload.dropLast(), encoding: .utf8)!
        XCTAssertTrue(str.hasSuffix(" test@ios"))
    }

    func testSignTokenProduces256ByteSignature() throws {
        let keyPair = try ADBKeyPair.loadOrCreate(useKeychain: false)
        let token = Data(repeating: 0xAB, count: 20)
        let sig = try keyPair.sign(token: token)
        XCTAssertEqual(sig.count, 256)

        var error: Unmanaged<CFError>?
        let verified = SecKeyVerifySignature(
            keyPair.publicKey,
            .rsaSignatureDigestPKCS1v15SHA1,
            token as CFData,
            sig as CFData,
            &error
        )
        XCTAssertTrue(verified, "Signature verification failed: \(String(describing: error))")
    }
}
