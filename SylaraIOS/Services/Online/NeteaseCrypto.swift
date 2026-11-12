import CommonCrypto
import Foundation
import Security

/// Request signing for NetEase's `weapi` routes.
///
/// The desktop build gets this for free: `NeteaseCloudMusicApi` is a Node package
/// that performs the same two operations before every call. iOS has no Node
/// runtime, so the algorithm is reproduced here.
///
/// What `weapi` does, verbatim:
///
/// 1. `text = JSON.stringify(object)`
/// 2. `secKey` = 16 random characters from a base62 alphabet
/// 3. `params` = base64( AES-128-CBC( AES-128-CBC(text, presetKey), secKey ) )
///    both with the fixed IV `0102030405060708`
/// 4. `encSecKey` = secKey raised to 65537 modulo a 1024-bit constant, as hex
///
/// The fourth step is textbook (paddingless) RSA, which is why `Security`'s
/// `.rsaEncryptionRaw` is used instead of a PKCS#1-padded encrypt. Two details
/// make it match the reference implementation bit for bit:
///
/// * the reference reverses the 16 characters and then reads the bytes as a
///   big-endian integer — i.e. the original bytes are read little-endian, so the
///   block handed to RSA is those bytes *reversed*;
/// * raw RSA requires a block the size of the modulus, so the 16 bytes are
///   right-aligned in 128 zero bytes.
///
/// Get either wrong and the server answers `-460` with no further detail, which
/// is why this file is written to be read rather than clever.
enum NeteaseCrypto {
    /// The IV and preset key are public constants of the web client, not secrets.
    private static let iv = Data("0102030405060708".utf8)
    private static let presetKey = Data("0CoJUm6Qyw8W8jud".utf8)
    private static let base62 = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")

    /// 1024-bit RSA modulus of the web client. Written with its leading `00`
    /// because that is how the reference implementation stores it; the DER
    /// builder drops and re-adds that sign byte as needed.
    private static let modulusHex =
        "00e0b509f6259df8642dbc35662901477df22677ec152b5ff68ace615bb7b725"
        + "152b3ab17a876aea8a5aa76d2e417629ec4ee341f56135fccf695280104e0312"
        + "ecbda92557c93870114af6c9d05c4f7f0c3685b7a46bee255932575cce10b4"
        + "24d813cfe4875d3e82047b97ddef52741d546b8e289dc6935b3ece0462db0a22b8e7"

    private static let exponent: [UInt8] = [0x01, 0x00, 0x01]

    /// Returns the two form fields a `weapi` request needs.
    static func sign(_ object: [String: Any]) -> (params: String, encSecKey: String)? {
        guard JSONSerialization.isValidJSONObject(object),
              let json = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: json, encoding: .utf8) else {
            return nil
        }
        guard let secKey = randomSecretKey(),
              let inner = aesCBC(Data(text.utf8), key: presetKey),
              let outer = aesCBC(inner, key: Data(secKey.utf8)),
              let encSecKey = rsaEncrypt(secKey) else {
            return nil
        }
        return (outer.base64EncodedString(), encSecKey)
    }

    // MARK: - AES

    /// AES-128-CBC with PKCS#7 padding.
    ///
    /// CryptoKit has no CBC mode at all (only GCM and ChaChaPoly), so CommonCrypto
    /// is the only option that does not mean writing the cipher by hand.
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

    // MARK: - RSA

    private static func rsaEncrypt(_ secKey: String) -> String? {
        guard let key = publicKey else { return nil }

        // See the type comment: reversed, then right-aligned in one modulus.
        var block = [UInt8](repeating: 0, count: 128)
        let payload = Array(Array(secKey.utf8).reversed())
        guard payload.count <= block.count else { return nil }
        block.replaceSubrange((block.count - payload.count)..<block.count, with: payload)

        var error: Unmanaged<CFError>?
        guard let encrypted = SecKeyCreateEncryptedData(
            key,
            .rsaEncryptionRaw,
            Data(block) as CFData,
            &error
        ) else {
            AppLog.log("weapi RSA failed: \(String(describing: error))")
            return nil
        }
        return (encrypted as Data).map { String(format: "%02x", $0) }.joined()
    }

    private static let publicKey: SecKey? = makePublicKey()

    private static func makePublicKey() -> SecKey? {
        let modulus = hexBytes(modulusHex)
        guard modulus.count >= 64 else {
            AppLog.log("weapi: modulus constant is malformed")
            return nil
        }

        let pkcs1 = derSequence([derInteger(modulus), derInteger(exponent)])
        // `SecKeyCreateWithData` documents a SubjectPublicKeyInfo for public keys
        // but has historically accepted bare PKCS#1 as well. Both are offered, in
        // the documented order, because a mismatch here is silent: key creation
        // just returns nil.
        let spki = derSequence([algorithmIdentifier, derBitString(pkcs1)])

        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: 1024
        ]

        for candidate in [spki, pkcs1] {
            var error: Unmanaged<CFError>?
            if let key = SecKeyCreateWithData(
                Data(candidate) as CFData,
                attributes as CFDictionary,
                &error
            ) {
                return key
            }
        }
        AppLog.log("weapi: could not import the RSA public key")
        return nil
    }

    private static func hexBytes(_ hex: String) -> [UInt8] {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count % 2 != 0 {
            text = "0" + text
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.count / 2)
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            if let byte = UInt8(text[index..<next], radix: 16) {
                bytes.append(byte)
            }
            index = next
        }
        return bytes
    }

    // MARK: - Minimal DER

    private static let algorithmIdentifier = derSequence([
        [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01],
        [0x05, 0x00]
    ])

    private static func derInteger(_ bytes: [UInt8]) -> [UInt8] {
        var value = bytes
        while value.count > 1, value[0] == 0 {
            value.removeFirst()
        }
        // A leading byte with the high bit set would read as a negative number.
        if let first = value.first, first & 0x80 != 0 {
            value.insert(0, at: 0)
        }
        return [0x02] + derLength(value.count) + value
    }

    private static func derBitString(_ bytes: [UInt8]) -> [UInt8] {
        // One leading zero byte: the number of unused bits in the final octet.
        [0x03] + derLength(bytes.count + 1) + [0x00] + bytes
    }

    private static func derSequence(_ parts: [[UInt8]]) -> [UInt8] {
        let body = parts.flatMap { $0 }
        return [0x30] + derLength(body.count) + body
    }

    private static func derLength(_ length: Int) -> [UInt8] {
        if length < 0x80 { return [UInt8(length)] }
        if length <= 0xFF { return [0x81, UInt8(length)] }
        return [0x82, UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)]
    }
}
