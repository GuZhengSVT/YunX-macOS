// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import CommonCrypto
import CryptoKit
import Foundation
import zlib

public enum HashAndCipher {
    // MARK: - Digests

    public static func md5Data(_ data: Data) -> Data {
        Data(Insecure.MD5.hash(data: data))
    }

    public static func md5Hex(_ data: Data) -> String {
        hexLower(md5Data(data))
    }

    public static func md5Hex(_ string: String) -> String {
        md5Hex(Data(string.utf8))
    }

    public static func sha1Data(_ data: Data) -> Data {
        Data(Insecure.SHA1.hash(data: data))
    }

    public static func sha1Hex(_ data: Data) -> String {
        hexLower(sha1Data(data))
    }

    public static func sha1Hex(_ string: String) -> String {
        sha1Hex(Data(string.utf8))
    }

    public static func sha256Data(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    public static func sha256Hex(_ data: Data) -> String {
        hexLower(sha256Data(data))
    }

    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    // MARK: - HMAC

    public static func hmacSha1(_ data: Data, key: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        return Data(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: symKey))
    }

    public static func hmacSha256(_ data: Data, key: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        return Data(HMAC<SHA256>.authenticationCode(for: data, using: symKey))
    }

    // MARK: - Hex & Base64

    public static func hexLower(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func hexUpper(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined()
    }

    public static func dataFromHex(_ hex: String) -> Data? {
        let chars = Array(hex)
        guard chars.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(chars.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            let s = String([chars[i], chars[i + 1]])
            guard let b = UInt8(s, radix: 16) else { return nil }
            bytes.append(b)
        }
        return Data(bytes)
    }

    public static func base64UrlEncode(_ data: Data, keepPadding: Bool = true) -> String {
        var encoded = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        if !keepPadding {
            encoded = encoded.replacingOccurrences(of: "=", with: "")
        }
        return encoded
    }

    public static func base64UrlDecode(_ string: String) -> Data? {
        var b64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 {
            b64 += String(repeating: "=", count: 4 - rem)
        }
        return Data(base64Encoded: b64)
    }

    // MARK: - IEEE CRC-32

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                if (c & 1) != 0 {
                    c = 0xEDB88320 ^ (c >> 1)
                } else {
                    c >>= 1
                }
            }
            return c
        }
    }()

    public static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crc32Table[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFFFFFF
    }

    /// 123 云盘签名用的无前导零小写十六进制 CRC-32
    public static func crc32UnpaddedHex(_ string: String) -> String {
        String(crc32(Data(string.utf8)), radix: 16, uppercase: false)
    }

    // MARK: - PBKDF2-HMAC-SHA256

    public static func pbkdf2HmacSha256(
        password: String,
        salt: Data,
        iterations: Int,
        keyLength: Int
    ) throws -> Data {
        let passwordData = Data(password.utf8)
        var derived = Data(count: keyLength)
        let status: Int32 = derived.withUnsafeMutableBytes { derivedBuf in
            salt.withUnsafeBytes { saltBuf in
                passwordData.withUnsafeBytes { passBuf in
                    let passPtr = passBuf.bindMemory(to: Int8.self).baseAddress
                    let saltPtr = saltBuf.bindMemory(to: UInt8.self).baseAddress
                    let outPtr = derivedBuf.bindMemory(to: UInt8.self).baseAddress
                    return CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passPtr,
                        passwordData.count,
                        saltPtr,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        outPtr,
                        keyLength
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw YunXError.invalidArgument("PBKDF2 密钥派生失败 (status=\(status))")
        }
        return derived
    }

    // MARK: - AES (CBC / ECB, PKCS7)

    public static func aesCrypt(
        data: Data,
        key: Data,
        iv: Data?,
        encrypt: Bool,
        ecb: Bool = false
    ) throws -> Data {
        guard [kCCKeySizeAES128, kCCKeySizeAES192, kCCKeySizeAES256].contains(key.count) else {
            throw YunXError.invalidArgument("AES 密钥长度无效: \(key.count)")
        }
        if !ecb {
            guard let iv, iv.count == kCCBlockSizeAES128 else {
                throw YunXError.invalidArgument("AES-CBC IV 长度无效")
            }
        }
        let operation = CCOperation(encrypt ? kCCEncrypt : kCCDecrypt)
        var options = CCOptions(kCCOptionPKCS7Padding)
        if ecb {
            options |= CCOptions(kCCOptionECBMode)
        }
        let bufferSize = data.count + kCCBlockSizeAES128
        var outData = Data(count: bufferSize)
        var numBytes = 0

        let status: CCCryptorStatus = outData.withUnsafeMutableBytes { outBuf in
            data.withUnsafeBytes { dataBuf in
                key.withUnsafeBytes { keyBuf in
                    if let iv {
                        return iv.withUnsafeBytes { ivBuf in
                            CCCrypt(
                                operation,
                                CCAlgorithm(kCCAlgorithmAES),
                                options,
                                keyBuf.baseAddress,
                                key.count,
                                ivBuf.baseAddress,
                                dataBuf.baseAddress,
                                data.count,
                                outBuf.baseAddress,
                                bufferSize,
                                &numBytes
                            )
                        }
                    } else {
                        return CCCrypt(
                            operation,
                            CCAlgorithm(kCCAlgorithmAES),
                            options,
                            keyBuf.baseAddress,
                            key.count,
                            nil,
                            dataBuf.baseAddress,
                            data.count,
                            outBuf.baseAddress,
                            bufferSize,
                            &numBytes
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw YunXError.invalidArgument("AES \(encrypt ? "加密" : "解密")失败 (status=\(status))")
        }
        outData.removeSubrange(numBytes..<outData.count)
        return outData
    }

    // MARK: - Gzip

    public static func isGzip(_ data: Data) -> Bool {
        data.count >= 2 && data[data.startIndex] == 0x1F && data[data.startIndex + 1] == 0x8B
    }

    public static func gunzip(_ data: Data) throws -> Data {
        guard !data.isEmpty else { return Data() }
        var stream = z_stream()
        var status = inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else {
            throw YunXError.invalidArgument("zlib inflateInit2 失败 (\(status))")
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 16 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        data.withUnsafeBytes { srcBuf in
            guard let srcBase = srcBuf.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: srcBase)
            stream.avail_in = uInt(data.count)

            repeat {
                let produced: Int = buffer.withUnsafeMutableBytes { dstBuf in
                    stream.next_out = dstBuf.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = inflate(&stream, Z_NO_FLUSH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced > 0 {
                    output.append(buffer, count: produced)
                }
            } while status == Z_OK
        }

        guard status == Z_STREAM_END else {
            throw YunXError.invalidArgument("gzip 解压失败 (\(status))")
        }
        return output
    }

    public static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return Data(bytes)
    }

    public static func randomHexLower(byteCount: Int) -> String {
        hexLower(randomBytes(count: byteCount))
    }
}
