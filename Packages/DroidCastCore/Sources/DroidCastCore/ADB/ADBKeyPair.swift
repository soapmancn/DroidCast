import Foundation
import Security

public final class ADBKeyPair: @unchecked Sendable {
    private static let keychainTag = "com.droidcast.adb.rsa2048".data(using: .utf8)!
    private static let wordCount = 64 // 2048 bits / 32 bits per word

    public let privateKey: SecKey
    public let publicKey: SecKey

    private init(privateKey: SecKey, publicKey: SecKey) {
        self.privateKey = privateKey
        self.publicKey = publicKey
    }

    /// Loads an existing RSA-2048 keypair from Keychain or generates and stores a new one.
    /// Falls back to ephemeral in-memory generation if Keychain is unavailable (e.g. unit tests without entitlements).
    public static func loadOrCreate(useKeychain: Bool = true) throws -> ADBKeyPair {
        if useKeychain, let existing = loadFromKeychain() {
            return existing
        }
        return try generate(saveToKeychain: useKeychain)
    }

    private static func loadFromKeychain() -> ADBKeyPair? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: keychainTag,
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecReturnRef as String: true
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let priv = item else {
            return nil
        }
        let privateKey = priv as! SecKey
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            return nil
        }
        return ADBKeyPair(privateKey: privateKey, publicKey: publicKey)
    }

    private static func generate(saveToKeychain: Bool) throws -> ADBKeyPair {
        var attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048
        ]
        if saveToKeychain {
            attributes[kSecPrivateKeyAttrs as String] = [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: keychainTag,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
        }

        var error: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            // If Keychain save failed (e.g., missing entitlement in CLI test), retry in-memory
            if saveToKeychain {
                return try generate(saveToKeychain: false)
            }
            let desc = error?.takeRetainedValue().localizedDescription ?? "Unknown error"
            throw ADBError.keyGenerationFailed(desc)
        }
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw ADBError.keyGenerationFailed("Could not derive public key")
        }
        return ADBKeyPair(privateKey: privateKey, publicKey: publicKey)
    }

    /// Exports the RSA private key as PKCS#1 DER data.
    public func exportPrivateKeyDER() throws -> Data {
        var error: Unmanaged<CFError>?
        guard let derData = SecKeyCopyExternalRepresentation(privateKey, &error) as Data? else {
            let desc = error?.takeRetainedValue().localizedDescription ?? "Private key export failed"
            throw ADBError.keyGenerationFailed(desc)
        }
        return derData
    }

    /// Signs a 20-byte ADB AUTH token using raw PKCS#1 v1.5 SHA-1 DigestInfo (no double hashing).
    public func sign(token: Data) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            privateKey,
            .rsaSignatureDigestPKCS1v15SHA1,
            token as CFData,
            &error
        ) as Data? else {
            let desc = error?.takeRetainedValue().localizedDescription ?? "Signing failed"
            throw ADBError.keyGenerationFailed(desc)
        }
        return signature
    }

    /// Returns the Android ADB public key payload (base64(524-byte RSAPublicKey) + " droidcast@ios\0").
    public func adbPublicKeyPayload(label: String = "droidcast@ios") throws -> Data {
        let rawStruct = try encodeAndroidRSAPublicKey()
        let b64 = rawStruct.base64EncodedString()
        guard var data = "\(b64) \(label)".data(using: .utf8) else {
            throw ADBError.keyGenerationFailed("Failed to encode public key label")
        }
        data.append(0)
        return data
    }

    /// Encodes the RSA-2048 public key into Android's 524-byte Montgomery RSAPublicKey structure.
    public func encodeAndroidRSAPublicKey() throws -> Data {
        var error: Unmanaged<CFError>?
        guard let derData = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            let desc = error?.takeRetainedValue().localizedDescription ?? "Export failed"
            throw ADBError.keyGenerationFailed(desc)
        }

        let (modulusData, exponent) = try parsePKCS1RSAPublicKey(derData)
        let modulusBE = [UInt8](modulusData)
        guard modulusBE.count == 256 else {
            throw ADBError.keyGenerationFailed("Expected 256-byte modulus, got \(modulusBE.count)")
        }

        // Convert big-endian 256-byte modulus into 64 little-endian UInt32 words (LSB word first)
        var nWords = [UInt32](repeating: 0, count: Self.wordCount)
        for i in 0..<Self.wordCount {
            let byteOffset = 256 - (i + 1) * 4
            let w = (UInt32(modulusBE[byteOffset]) << 24)
                | (UInt32(modulusBE[byteOffset + 1]) << 16)
                | (UInt32(modulusBE[byteOffset + 2]) << 8)
                | UInt32(modulusBE[byteOffset + 3])
            nWords[i] = w
        }

        // n0inv = -N[0]^(-1) mod 2^32
        let n0Inv = Self.montgomeryN0Inv(nWords[0])

        // rr = (2^2048)^2 mod N = 2^4096 mod N
        let rrWords = Self.computeRR(modulusWords: nWords)

        var out = Data(capacity: 524)
        out.appendLittleEndian(UInt32(Self.wordCount)) // len = 64
        out.appendLittleEndian(n0Inv)                  // n0inv
        for w in nWords { out.appendLittleEndian(w) }  // n[64]
        for w in rrWords { out.appendLittleEndian(w) } // rr[64]
        out.appendLittleEndian(exponent)               // exponent
        return out
    }

    // MARK: - ASN.1 PKCS#1 RSAPublicKey Parser

    private func parsePKCS1RSAPublicKey(_ data: Data) throws -> (modulus: Data, exponent: UInt32) {
        var idx = data.startIndex
        func readLength() throws -> Int {
            guard idx < data.endIndex else { throw ADBError.keyGenerationFailed("Truncated ASN.1 length") }
            let first = data[idx]; idx += 1
            if first & 0x80 == 0 {
                return Int(first)
            }
            let count = Int(first & 0x7F)
            guard count > 0, count <= 4, idx + count <= data.endIndex else {
                throw ADBError.keyGenerationFailed("Invalid ASN.1 length")
            }
            var len = 0
            for _ in 0..<count {
                len = (len << 8) | Int(data[idx])
                idx += 1
            }
            return len
        }

        func readInteger() throws -> Data {
            guard idx < data.endIndex, data[idx] == 0x02 else {
                throw ADBError.keyGenerationFailed("Expected ASN.1 INTEGER")
            }
            idx += 1
            let len = try readLength()
            guard idx + len <= data.endIndex else {
                throw ADBError.keyGenerationFailed("Truncated ASN.1 INTEGER")
            }
            var bytes = Data(data[idx..<idx + len])
            idx += len
            // Strip leading zero sign byte if present
            while bytes.count > 1 && bytes.first == 0x00 {
                bytes.removeFirst()
            }
            return bytes
        }

        guard idx < data.endIndex, data[idx] == 0x30 else {
            throw ADBError.keyGenerationFailed("Expected ASN.1 SEQUENCE")
        }
        idx += 1
        _ = try readLength()

        let modulus = try readInteger()
        let expBytes = try readInteger()
        var exp: UInt32 = 0
        for b in expBytes {
            exp = (exp << 8) | UInt32(b)
        }
        return (modulus, exp)
    }

    // MARK: - Montgomery Math Helpers

    private static func montgomeryN0Inv(_ n0: UInt32) -> UInt32 {
        // Newton's method for modular inverse mod 2^32: x = x * (2 - n0 * x) mod 2^32
        var x: UInt32 = 1
        for _ in 0..<5 {
            x = x &* (2 &- n0 &* x)
        }
        return 0 &- x
    }

    private static func computeRR(modulusWords: [UInt32]) -> [UInt32] {
        // Compute 2^4096 mod N by starting at 1 and doubling 4096 times modulo N.
        var r = [UInt32](repeating: 0, count: wordCount)
        r[0] = 1
        for _ in 0..<(wordCount * 32 * 2) {
            let carry = shiftLeftOne(&r)
            if carry || compareWords(r, modulusWords) >= 0 {
                subtractWords(&r, modulusWords)
            }
        }
        return r
    }

    private static func shiftLeftOne(_ a: inout [UInt32]) -> Bool {
        var carry: UInt32 = 0
        for i in 0..<a.count {
            let nextCarry = a[i] >> 31
            a[i] = (a[i] << 1) | carry
            carry = nextCarry
        }
        return carry != 0
    }

    private static func compareWords(_ a: [UInt32], _ b: [UInt32]) -> Int {
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            if a[i] != b[i] {
                return a[i] > b[i] ? 1 : -1
            }
        }
        return 0
    }

    private static func subtractWords(_ a: inout [UInt32], _ b: [UInt32]) {
        var borrow: UInt64 = 0
        for i in 0..<a.count {
            let ai = UInt64(a[i])
            let bi = UInt64(b[i]) + borrow
            if ai >= bi {
                a[i] = UInt32(ai - bi)
                borrow = 0
            } else {
                a[i] = UInt32((1 << 32) + ai - bi)
                borrow = 1
            }
        }
    }
}
