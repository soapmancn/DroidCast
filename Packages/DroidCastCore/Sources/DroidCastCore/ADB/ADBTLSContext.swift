import Foundation
import CNIOBoringSSL

/// Manages a BoringSSL TLS 1.3 `SSL_CTX` backed by `ADBKeyPair`'s RSA-2048 private key
/// and a self-signed X.509 client certificate (required by Android 11+ `adbd` TLS & pairing).
public final class ADBTLSContext: @unchecked Sendable {
    public let sslCtx: OpaquePointer

    public init(keyPair: ADBKeyPair) throws {
        let privDER = try keyPair.exportPrivateKeyDER()

        // 1. Parse PKCS#1 RSA private key into BoringSSL EVP_PKEY
        var rsaPtr: OpaquePointer?
        privDER.withUnsafeBytes { raw in
            var p = raw.bindMemory(to: UInt8.self).baseAddress
            rsaPtr = CNIOBoringSSL_d2i_RSAPrivateKey(nil, &p, privDER.count)
        }
        guard let rsa = rsaPtr else {
            throw ADBError.keyGenerationFailed("BoringSSL failed to parse RSA private key")
        }

        guard let evpKey = CNIOBoringSSL_EVP_PKEY_new() else {
            CNIOBoringSSL_RSA_free(rsa)
            throw ADBError.keyGenerationFailed("Failed to allocate EVP_PKEY")
        }
        defer { CNIOBoringSSL_EVP_PKEY_free(evpKey) }

        guard CNIOBoringSSL_EVP_PKEY_assign_RSA(evpKey, rsa) == 1 else {
            CNIOBoringSSL_RSA_free(rsa)
            throw ADBError.keyGenerationFailed("Failed to assign RSA key to EVP_PKEY")
        }

        // 2. Create self-signed X.509 certificate
        guard let x509 = CNIOBoringSSL_X509_new() else {
            throw ADBError.keyGenerationFailed("Failed to allocate X509")
        }
        defer { CNIOBoringSSL_X509_free(x509) }

        CNIOBoringSSL_X509_set_version(x509, 2) // v3
        CNIOBoringSSL_ASN1_INTEGER_set(CNIOBoringSSL_X509_get_serialNumber(x509), 1)
        CNIOBoringSSL_X509_gmtime_adj(CNIOBoringSSL_X509_getm_notBefore(x509), -86400)
        CNIOBoringSSL_X509_gmtime_adj(CNIOBoringSSL_X509_getm_notAfter(x509), 10 * 365 * 86400)
        CNIOBoringSSL_X509_set_pubkey(x509, evpKey)

        if let name = CNIOBoringSSL_X509_get_subject_name(x509) {
            "remote@ios".withCString { cstr in
                _ = CNIOBoringSSL_X509_NAME_add_entry_by_txt(
                    name,
                    "CN",
                    MBSTRING_ASC,
                    UnsafeRawPointer(cstr).assumingMemoryBound(to: UInt8.self),
                    -1,
                    -1,
                    0
                )
            }
            CNIOBoringSSL_X509_set_issuer_name(x509, name)
        }

        guard CNIOBoringSSL_X509_sign(x509, evpKey, CNIOBoringSSL_EVP_sha256()) > 0 else {
            throw ADBError.keyGenerationFailed("Failed to self-sign X509 certificate")
        }

        // 3. Build TLS 1.3 client SSL_CTX
        guard let ctx = CNIOBoringSSL_SSL_CTX_new(CNIOBoringSSL_TLS_client_method()) else {
            throw ADBError.keyGenerationFailed("Failed to create SSL_CTX")
        }

        guard CNIOBoringSSL_SSL_CTX_set_min_proto_version(ctx, UInt16(TLS1_3_VERSION)) == 1,
              CNIOBoringSSL_SSL_CTX_set_max_proto_version(ctx, UInt16(TLS1_3_VERSION)) == 1 else {
            CNIOBoringSSL_SSL_CTX_free(ctx)
            throw ADBError.keyGenerationFailed("Failed to configure TLS 1.3")
        }

        // Android adbd uses self-signed certificates verified via SPAKE2 / pairing trust
        CNIOBoringSSL_SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, nil)

        // Our I/O loop retries SSL_write from a Data buffer that may grow/reallocate between attempts.
        // Without these modes BoringSSL fails the retry with BAD_WRITE_RETRY and the connection dies.
        _ = CNIOBoringSSL_SSL_CTX_set_mode(ctx, UInt32(SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER))

        guard CNIOBoringSSL_SSL_CTX_use_certificate(ctx, x509) == 1,
              CNIOBoringSSL_SSL_CTX_use_PrivateKey(ctx, evpKey) == 1,
              CNIOBoringSSL_SSL_CTX_check_private_key(ctx) == 1 else {
            CNIOBoringSSL_SSL_CTX_free(ctx)
            throw ADBError.keyGenerationFailed("Failed to attach client cert/key to SSL_CTX")
        }

        self.sslCtx = ctx
    }

    deinit {
        CNIOBoringSSL_SSL_CTX_free(sslCtx)
    }

    public func makeSSL() throws -> OpaquePointer {
        guard let ssl = CNIOBoringSSL_SSL_new(sslCtx) else {
            throw ADBError.connectionFailed("SSL_new failed")
        }
        return ssl
    }
}
