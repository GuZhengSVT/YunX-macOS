// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (AuthCrypto.kt)

import CryptoKit
import Foundation

/// `.yunx` 认证备份加解密（100% 兼容 Android V1 / V2 线格式）
/// 二进制布局（Base64 无换行编码前）：
/// [ magic: 12B ] [ salt: 16B ] [ iv: 12B ] [ ciphertext: NB ] [ gcmTag: 16B ]
public enum AuthCrypto {
    public static let magicV1 = Data("YUNX_AUTH_V1".utf8)
    public static let magicV2 = Data("YUNX_AUTH_V2".utf8)
    public static let saltSize = 16
    public static let ivSize = 12
    public static let tagSize = 16
    public static let iterationsV1 = 10_000
    public static let iterationsV2 = 210_000
    public static let keyLength = 32
    public static let minPasswordLength = 8

    public enum AuthCryptoError: LocalizedError, Sendable {
        case passwordTooShort
        case invalidBackupFormat
        case invalidPasswordOrCorrupted

        public var errorDescription: String? {
            switch self {
            case .passwordTooShort:
                return "备份口令至少需要 \(AuthCrypto.minPasswordLength) 位字符"
            case .invalidBackupFormat:
                return "不是有效的加密认证备份文件"
            case .invalidPasswordOrCorrupted:
                return "口令错误或备份文件已损坏"
            }
        }
    }

    public static func isEncrypted(_ data: String) -> Bool {
        let trimmed = data.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let raw = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters) else {
            return false
        }
        return raw.starts(with: magicV2) || raw.starts(with: magicV1)
    }

    /// 使用 V2（PBKDF2 210,000 次 + AES-256-GCM）加密明文 JSON
    public static func encrypt(_ plaintext: String, password: String) throws -> String {
        guard password.count >= minPasswordLength else {
            throw AuthCryptoError.passwordTooShort
        }
        let salt = HashAndCipher.randomBytes(count: saltSize)
        let iv = HashAndCipher.randomBytes(count: ivSize)
        let keyData = try HashAndCipher.pbkdf2HmacSha256(
            password: password,
            salt: salt,
            iterations: iterationsV2,
            keyLength: keyLength
        )
        let key = SymmetricKey(data: keyData)
        let nonce = try AES.GCM.Nonce(data: iv)
        let sealed = try AES.GCM.seal(Data(plaintext.utf8), using: key, nonce: nonce)

        var payload = Data()
        payload.reserveCapacity(magicV2.count + saltSize + ivSize + sealed.ciphertext.count + tagSize)
        payload.append(magicV2)
        payload.append(salt)
        payload.append(iv)
        payload.append(sealed.ciphertext)
        payload.append(sealed.tag)
        return payload.base64EncodedString()
    }

    /// 兼容解密 V1 与 V2 格式的 `.yunx` 备份内容
    public static func decrypt(_ encoded: String, password: String) throws -> String {
        let trimmed = encoded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let payload = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters) else {
            throw AuthCryptoError.invalidBackupFormat
        }
        let iterations: Int
        let magicLen: Int
        if payload.starts(with: magicV2) {
            iterations = iterationsV2
            magicLen = magicV2.count
        } else if payload.starts(with: magicV1) {
            iterations = iterationsV1
            magicLen = magicV1.count
        } else {
            throw AuthCryptoError.invalidBackupFormat
        }

        let minLen = magicLen + saltSize + ivSize + tagSize
        guard payload.count >= minLen else {
            throw AuthCryptoError.invalidBackupFormat
        }

        let saltStart = magicLen
        let ivStart = saltStart + saltSize
        let cipherStart = ivStart + ivSize
        let tagStart = payload.count - tagSize

        let salt = payload[saltStart..<ivStart]
        let iv = payload[ivStart..<cipherStart]
        let ciphertext = payload[cipherStart..<tagStart]
        let tag = payload[tagStart..<payload.count]

        let keyData = try HashAndCipher.pbkdf2HmacSha256(
            password: password,
            salt: Data(salt),
            iterations: iterations,
            keyLength: keyLength
        )
        let key = SymmetricKey(data: keyData)
        do {
            let nonce = try AES.GCM.Nonce(data: iv)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            let decrypted = try AES.GCM.open(box, using: key)
            guard let text = String(data: decrypted, encoding: .utf8) else {
                throw AuthCryptoError.invalidPasswordOrCorrupted
            }
            return text
        } catch {
            throw AuthCryptoError.invalidPasswordOrCorrupted
        }
    }
}
