// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4

import Foundation

// MARK: - 123 云盘签名

public enum Pan123Signing {
    private static let signTable = Array("adefghlmyijnopkqrstubcvwsz")

    /// 与上游 Pan123Api.makeSign 一致（内部固定使用 web|3）
    public static func makeSign(
        path: String,
        timestampSeconds: Int64 = Int64(Date().timeIntervalSince1970),
        randomInt: Int? = nil
    ) -> (timestamp: String, random: String, authKey: String, authValue: String) {
        let rand = randomInt ?? Int.random(in: 0..<10_000_000)
        let tsStr = String(timestampSeconds)
        let randStr = String(rand)

        let shiftedDate = Date(timeIntervalSince1970: TimeInterval(timestampSeconds + 57_600))
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmm"
        let minuteStr = formatter.string(from: shiftedDate)

        var mapped = String()
        mapped.reserveCapacity(minuteStr.count)
        for scalar in minuteStr.unicodeScalars {
            let idx = Int(scalar.value) - 48
            if idx >= 0 && idx < signTable.count {
                mapped.append(signTable[idx])
            } else {
                mapped.append(Character(scalar))
            }
        }
        let authKey = HashAndCipher.crc32UnpaddedHex(mapped)
        let inner = "\(tsStr)|\(randStr)|\(path)|web|3|\(authKey)"
        let authValue = "\(tsStr)-\(randStr)-\(HashAndCipher.crc32UnpaddedHex(inner))"
        return (tsStr, randStr, authKey, authValue)
    }
}

// MARK: - 139（和彩云）签名与加解密

public enum C139Signing {
    public static let shareAesKey = Data("PVGDwmcvfs1uV3d1".utf8)           // 16B AES-128-CBC
    public static let koulingAesKey = Data("2olBaQGYnEKoStYomsd1n7ax".utf8) // 24B AES-192-CBC

    private static let alnumChars = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")

    public static func randomAlnum(length: Int = 16) -> String {
        String((0..<length).map { _ in alnumChars.randomElement()! })
    }

    /// 精确匹配 JavaScript `encodeURIComponent`：保留 `[A-Za-z0-9._~!*()-']`，空格编码为 `%20`
    public static func jsEncodeURIComponent(_ string: String) -> String {
        let unescaped: Set<UInt8> = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()".utf8)
        var out = String()
        for byte in string.utf8 {
            if unescaped.contains(byte) {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append(String(format: "%%%02X", byte))
            }
        }
        return out
    }

    public static func mcloudSign(
        plainBody: String,
        timestampString: String? = nil,
        randString: String? = nil
    ) -> String {
        let ts: String
        if let timestampString {
            ts = timestampString
        } else {
            let fmt = DateFormatter()
            fmt.calendar = Calendar(identifier: .gregorian)
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
            fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
            ts = fmt.string(from: Date())
        }
        let rand = randString ?? randomAlnum(length: 16)
        let encoded = jsEncodeURIComponent(plainBody)
        let sortedScalars = encoded.utf16.sorted()
        let sortedStr = String(decoding: sortedScalars, as: UTF16.self)
        let b64 = Data(sortedStr.utf8).base64EncodedString()
        let sign = HashAndCipher.md5Hex(HashAndCipher.md5Hex(b64) + HashAndCipher.md5Hex("\(ts):\(rand)")).uppercased()
        return "\(ts),\(rand),\(sign)"
    }

    public static func encryptBody(_ plainText: String, key: Data) throws -> String {
        let iv = HashAndCipher.randomBytes(count: 16)
        let cipher = try HashAndCipher.aesCrypt(data: Data(plainText.utf8), key: key, iv: iv, encrypt: true)
        var combined = Data()
        combined.reserveCapacity(16 + cipher.count)
        combined.append(iv)
        combined.append(cipher)
        return combined.base64EncodedString()
    }

    public static func decryptBody(_ responseText: String, key: Data, fallbackPrefixes: [String] = ["{", "<"]) throws -> String {
        let trimmed = responseText.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in fallbackPrefixes where trimmed.hasPrefix(prefix) {
            return trimmed
        }
        guard let raw = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters),
              raw.count > 16 else {
            throw YunXError.invalidArgument("139 加密响应解码失败")
        }
        let iv = Data(raw.prefix(16))
        let ct = Data(raw.dropFirst(16))
        var plain = try HashAndCipher.aesCrypt(data: ct, key: key, iv: iv, encrypt: false)
        if HashAndCipher.isGzip(plain) {
            plain = try HashAndCipher.gunzip(plain)
        }
        guard let text = String(data: plain, encoding: .utf8) else {
            throw YunXError.invalidArgument("139 响应 UTF-8 解码失败")
        }
        return text
    }
}

// MARK: - 蓝奏云 WAF acw_sc__v2

public enum LanzouSigning {
    private static let posTable: [Int] = [
        15, 35, 29, 24, 33, 16, 1, 38, 10, 9,
        19, 31, 40, 27, 22, 23, 25, 13, 6, 11,
        39, 18, 20, 8, 14, 21, 32, 26, 2, 30,
        7, 4, 17, 5, 3, 28, 34, 37, 12, 36
    ]
    private static let xorKeyHex = "3000176000856006061501533003690027800375"

    /// 精确复现阿里 WAF `acw_sc__v2` 挑战算法
    public static func acwScV2(arg1: String) -> String? {
        let chars = Array(arg1.trimmingCharacters(in: .whitespacesAndNewlines))
        guard chars.count == 40 else { return nil }
        var q = [Character](repeating: "0", count: 40)
        for x in 0..<40 {
            for z in 0..<40 where posTable[z] == x + 1 {
                q[z] = chars[x]
            }
        }
        guard let qData = HashAndCipher.dataFromHex(String(q)),
              let maskData = HashAndCipher.dataFromHex(xorKeyHex),
              qData.count == maskData.count else {
            return nil
        }
        var out = Data(count: qData.count)
        for i in 0..<qData.count {
            out[i] = qData[i] ^ maskData[i]
        }
        return HashAndCipher.hexLower(out)
    }
}

// MARK: - 迅雷签名与设备指纹

public enum XunleiSigning {
    public static let appClientId = "Xp6vsxz_7IYVw2BB"
    public static let appClientSecret = "Xp6vsy4tN9toTVdMSpomVdXpRmES"
    public static let appClientVersion = "8.31.0.9726"
    public static let appPackageName = "com.xunlei.downloadprovider"
    public static let webClientId = "Xqp0kJBXWhwaTpB6"
    public static let webClientVersion = "1.93.10"
    public static let webSignHost = "pan.xunlei.com"

    public static let appCaptchaSalts: [String] = [
        "9uJNVj/wLmdwKrJaVj/omlQ",
        "Oz64Lp0GigmChHMf/6TNfxx7O9PyopcczMsnf",
        "Eb+L7Ce+Ej48u",
        "jKY0",
        "ASr0zCl6v8W4aidjPK5KHd1Lq3t+vBFf41dqv5+fnOd",
        "wQlozdg6r1qxh0eRmt3QgNXOvSZO6q/GXK",
        "gmirk+ciAvIgA/cxUUCema47jr/YToixTT+Q6O",
        "5IiCoM9B1/788ntB",
        "P07JH0h6qoM6TSUAK2aL9T5s2QBVeY9JWvalf",
        "+oK0AN"
    ]

    public static let webCaptchaSalts: [String] = [
        "DVM8BRQfJWDsIE0JbH5GCUM0z0jU1yGymBTj4Eyloazv1F+w0G7ig",
        "T",
        "a1fUxfjOO1/dW++DpGupRgw9P93L",
        "aktKbp+/lQc3MvlMHIupt65LjAgJOL6ttMFvTKK+7+WKubSf9rT",
        "SB/ne9FQUnQmWz4Wuv9KqKfGOBOCUubpHpECxOHfD4hNoMclYA2Yq",
        "sOZFBQ8IMFy3OFjAIf/eA65iqFvS9TIKzLyrhiT6",
        "ZhJdLgL7MGh2GanboB0yk",
        "Osf",
        "v"
    ]

    public static func deviceSign(deviceId: String) -> String {
        let sha1 = HashAndCipher.sha1Hex(deviceId + appPackageName + "40" + "34a062aaa22f906fca4fefe9fb3a3021")
        let md5 = HashAndCipher.md5Hex(sha1)
        return "div101.\(deviceId)\(md5)"
    }

    public static func appCaptchaSign(deviceId: String, timestampMs: Int64) -> String {
        var h = "\(appClientId)\(appClientVersion)\(appPackageName)\(deviceId)\(timestampMs)"
        for salt in appCaptchaSalts {
            h = HashAndCipher.md5Hex(h + salt)
        }
        return "1.\(h)"
    }

    public static func webCaptchaSign(deviceId: String, timestampMs: Int64) -> String {
        var h = "\(webClientId)\(webClientVersion)\(webSignHost)\(deviceId)\(timestampMs)"
        for salt in webCaptchaSalts {
            h = HashAndCipher.md5Hex(h + salt)
        }
        return "1.\(h)"
    }
}

// MARK: - 微博 mid -> wid base62

public enum WeiboSigning {
    private static let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")

    public static func midToId(_ mid: String) -> String {
        let rev = String(mid.reversed())
        var chunks = [String]()
        var idx = rev.startIndex
        while idx < rev.endIndex {
            let end = rev.index(idx, offsetBy: 7, limitedBy: rev.endIndex) ?? rev.endIndex
            chunks.append(String(rev[idx..<end].reversed()))
            idx = end
        }
        var outChunks = [String]()
        for (i, chunk) in chunks.enumerated() {
            guard let num = UInt64(chunk) else { return mid }
            var encoded = encodeBase62(num)
            if i < chunks.count - 1 && encoded.count < 4 {
                encoded = String(repeating: "0", count: 4 - encoded.count) + encoded
            }
            outChunks.append(encoded)
        }
        return outChunks.reversed().joined()
    }

    private static func encodeBase62(_ value: UInt64) -> String {
        if value == 0 { return "0" }
        var v = value
        var chars = [Character]()
        while v > 0 {
            chars.append(alphabet[Int(v % 62)])
            v /= 62
        }
        return String(chars.reversed())
    }
}
