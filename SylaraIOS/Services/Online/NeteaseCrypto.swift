import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Request signing for NetEase's `weapi` routes.
///
/// The desktop build gets this from `NeteaseCloudMusicApi` (`util/crypto.js`),
/// a Node package that signs every call. iOS has no Node runtime, so the
/// algorithm is reproduced here from that implementation.
///
/// What the reference does, verbatim:
///
/// 1. `text = JSON.stringify(object)`
/// 2. `secretKey` = 16 characters drawn from a base62 alphabet
/// 3. `params` = base64( AES-128-CBC( base64( AES-128-CBC( text ) ) ) )
///
///    Both rounds use the fixed IV `0102030405060708`; the first uses the
///    constant `0CoJUm6Qyw8W8jud`, the second the random secret key. The outer
///    round encrypts the **base64 text** produced by the inner round — not its
///    raw bytes. Chaining the raw bytes instead produces a well-formed request
///    that the server rejects with `-460`.
///
/// 4. `encSecKey` = the reversed secret key, raised to 65537 modulo a 1024-bit
///    constant, as lowercase hex.
///
/// The fourth step is textbook (paddingless) RSA, which is what
/// `SecKeyAlgorithm.rsaEncryptionRaw` computes. Two details make it match the
/// reference bit for bit:
///
/// * the reference reverses the 16 characters first, then treats those bytes as
///   a big-endian integer — so the block handed to RSA is the reversed bytes,
///   right-aligned in 128 zero bytes;
/// * raw RSA takes exactly one modulus-sized block and returns exactly one, with
///   no padding of its own.
enum NeteaseCrypto {
    /// The IV and preset key are public constants of the web client, not secrets.
    private static let iv = Data("0102030405060708".utf8)
    private static let presetKey = Data("0CoJUm6Qyw8W8jud".utf8)
    private static let base62 = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")

    /// The web client's RSA public key, DER/SubjectPublicKeyInfo in base64.
    ///
    /// Taken verbatim from the reference implementation rather than copied as a
    /// hex modulus: a hand-transcribed 256-character constant is one typo away
    /// from a key that imports fine and signs requests the server rejects.
    private static let publicKeyBase64 = """
        MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDgtQn2JZ34ZC28NWYpAUd98iZ37BUrX/aKzmFbt7clFSs6sXqHauqKWqdtLkF2KexO40H1YTX8z2lSgBBOAxLsvaklV8k4cBFK9snQXE9/DDaFt6Rr7iVZMldczhC0JNgTz+SHXT6CBHuX3e9SdB1Ua44oncaTWz7OBGLbCiK45wIDAQAB
        """

    /// Returns the two form fields a `weapi` request needs.
    static func sign(_ object: [String: Any]) -> (params: String, encSecKey: String)? {
        guard JSONSerialization.isValidJSONObject(object),
              let json = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: json, encoding: .utf8) else {
            return nil
        }
        guard let secretKey = randomSecretKey(),
              let inner = aesCBC(Data(text.utf8), key: presetKey) else {
            return nil
        }
        // The inner result goes into the outer round as base64 text, exactly as
        // the reference does. Encrypting the raw ciphertext instead yields a
        // request that looks valid and is refused with -460.
        guard let outer = aesCBC(Data(inner.base64EncodedString().utf8), key: Data(secretKey.utf8)),
              let encSecKey = rsaEncrypt(secretKey) else {
            return nil
        }
        return (outer.base64EncodedString(), encSecKey)
    }

    // MARK: - AES

    /// AES-128-CBC with PKCS#7 padding.
    ///
    /// CryptoKit offers GCM and ChaChaPoly only — there is no CBC mode at all —
    /// so CommonCrypto is the only option that does not mean writing the cipher
    /// by hand.
    private static func aesCBC(_ data: Data, key: Data) -> Data? {
        let bufferSize = data.count + kCCBlockSizeAES128
        var output = Data(count: bufferSize)
        var moved = 0

        let status = output.withUnsafeMutableBytes { outBytes -> CCCryptorStatus in
            data.withUnsafeBytes { inBytes -> CCCryptorStatus in
                key.withUnsafeBytes { keyBytes -> CCCryptorStatus in
                    iv.withUnsafeBytes { ivBytes -> CCCryptorStatus in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress,
                            key.count,
                            ivBytes.baseAddress,
                            inBytes.baseAddress,
                            data.count,
                            outBytes.baseAddress,
                            bufferSize,
                            &moved
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess, moved > 0 else { return nil }
        output.removeSubrange(moved..<output.count)
        return output
    }

    private static func randomSecretKey() -> String? {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return nil
        }
        return String(bytes.map { base62[Int($0) % base62.count] })
    }

    // MARK: - eapi

    /// Signs a request for the `eapi` routes.
    ///
    /// A different scheme from `weapi`, used by the routes the reference calls
    /// with its default option — playlist detail is the one this app needs.
    ///
    /// 1. `message = "nobody" + uri + "use" + json + "md5forencrypt"`
    /// 2. `payload = uri + "-36cd479b6b5-" + json + "-36cd479b6b5-" + md5(message)`
    /// 3. `params` = AES-128-ECB(payload) as **uppercase** hex
    ///
    /// The uri inside the payload is the `/api/...` form, while the request is
    /// posted to `/eapi/...` — signing the request URL instead produces a body
    /// the server rejects.
    static func eapi(uri: String, object: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let json = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: json, encoding: .utf8) else {
            return nil
        }
        let digest = Insecure.MD5.hash(data: Data("nobody\(uri)use\(text)md5forencrypt".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let payload = "\(uri)-36cd479b6b5-\(text)-36cd479b6b5-\(digest)"
        guard let encrypted = aesECB(Data(payload.utf8), key: Data("e82ckenh8dichen8".utf8))
        else {
            return nil
        }
        // Uppercase, unlike every hex value in the weapi path.
        return encrypted.map { String(format: "%02X", $0) }.joined()
    }

    /// AES-128-ECB with PKCS#7 padding. No IV — ECB has none.
    private static func aesECB(_ data: Data, key: Data) -> Data? {
        let bufferSize = data.count + kCCBlockSizeAES128
        var output = Data(count: bufferSize)
        var moved = 0

        let status = output.withUnsafeMutableBytes { outBytes -> CCCryptorStatus in
            data.withUnsafeBytes { inBytes -> CCCryptorStatus in
                key.withUnsafeBytes { keyBytes -> CCCryptorStatus in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode),
                        keyBytes.baseAddress,
                        key.count,
                        nil,
                        inBytes.baseAddress,
                        data.count,
                        outBytes.baseAddress,
                        bufferSize,
                        &moved
                    )
                }
            }
        }

        guard status == kCCSuccess, moved > 0 else { return nil }
        output.removeSubrange(moved..<output.count)
        return output
    }

    // MARK: - RSA

    private static func rsaEncrypt(_ secretKey: String) -> String? {
        guard let key = publicKey else { return nil }

        // Reversed, then right-aligned in one modulus: see the type comment.
        var block = [UInt8](repeating: 0, count: 128)
        let payload = Array(Array(secretKey.utf8).reversed())
        guard payload.count <= block.count else { return nil }
        block.replaceSubrange((block.count - payload.count)..<block.count, with: payload)

        var error: Unmanaged<CFError>?
        guard let encrypted = SecKeyCreateEncryptedData(
            key,
            .rsaEncryptionRaw,
            Data(block) as CFData,
            &error
        ) else {
            AppLog.log("weapi: raw RSA failed — \(String(describing: error))")
            return nil
        }
        return (encrypted as Data).map { String(format: "%02x", $0) }.joined()
    }

    private static let publicKey: SecKey? = {
        guard let der = Data(base64Encoded: publicKeyBase64, options: [.ignoreUnknownCharacters])
        else {
            AppLog.log("weapi: public key base64 could not be decoded")
            return nil
        }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: 1024
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(
            der as CFData,
            attributes as CFDictionary,
            &error
        ) else {
            AppLog.log("weapi: public key import failed — \(String(describing: error))")
            return nil
        }
        return key
    }()
}
