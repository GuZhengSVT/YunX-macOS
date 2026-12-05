// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (UploadSigning.kt & UploadIo.kt)

import Foundation

public enum UploadSigning {
    private static let hexDigits = Array("0123456789ABCDEF")

    /// RFC 3986 编码：仅保留 A-Za-z0-9-._~，其余按 UTF-8 字节编码为 %XX（大写）
    public static func escapeRFC3986(_ raw: String) -> String {
        var out = String()
        out.reserveCapacity(raw.count)
        for byte in raw.utf8 {
            let safe = (byte >= 0x41 && byte <= 0x5A) || // A-Z
                (byte >= 0x61 && byte <= 0x7A) ||        // a-z
                (byte >= 0x30 && byte <= 0x39) ||        // 0-9
                byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E // - . _ ~
            if safe {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append("%")
                out.append(hexDigits[Int(byte >> 4)])
                out.append(hexDigits[Int(byte & 0x0F)])
            }
        }
        return out
    }

    public static func escapeObjectKeyPath(_ objectKey: String) -> String {
        objectKey.split(separator: "/", omittingEmptySubsequences: false)
            .map { escapeRFC3986(String($0)) }
            .joined(separator: "/")
    }

    public static func ossV1Authorization(
        accessKey: String,
        secretKey: String,
        method: String,
        contentType: String,
        date: String,
        canonicalResource: String,
        securityToken: String = ""
    ) -> String {
        let tokenPart = securityToken.isEmpty ? "" : "x-oss-security-token:\(securityToken)\n"
        let toSign = "\(method)\n\n\(contentType)\n\(date)\n\(tokenPart)\(canonicalResource)"
        let mac = HashAndCipher.hmacSha1(Data(toSign.utf8), key: Data(secretKey.utf8))
        return "OSS \(accessKey):\(mac.base64EncodedString())"
    }

    public static func awsS3V4Headers(
        method: String,
        host: String,
        path: String,
        parameters: [String: String],
        contentHash: String,
        accessKey: String,
        secretKey: String,
        region: String,
        securityToken: String = "",
        stamp: String = isoStamp()
    ) -> (headers: [String: String], canonicalQuery: String) {
        let date = String(stamp.prefix(8))
        var signedHeaders: [(String, String)] = [
            ("host", host),
            ("x-amz-content-sha256", contentHash),
            ("x-amz-date", stamp)
        ]
        if !securityToken.isEmpty {
            signedHeaders.append(("x-amz-security-token", securityToken))
        }
        signedHeaders.sort { $0.0 < $1.0 }

        let headerNames = signedHeaders.map(\.0).joined(separator: ";")
        let canonicalQuery = parameters.keys.sorted().map { k in
            "\(escapeRFC3986(k))=\(escapeRFC3986(parameters[k] ?? ""))"
        }.joined(separator: "&")
        let canonicalHeaders = signedHeaders.map { "\($0.0):\($0.1)\n" }.joined()
        let canonical = "\(method)\n\(path)\n\(canonicalQuery)\n\(canonicalHeaders)\n\(headerNames)\n\(contentHash)"
        let scope = "\(date)/\(region)/s3/aws4_request"
        let toSign = "AWS4-HMAC-SHA256\n\(stamp)\n\(scope)\n\(HashAndCipher.sha256Hex(canonical))"

        var key = HashAndCipher.hmacSha256(Data(date.utf8), key: Data(("AWS4" + secretKey).utf8))
        key = HashAndCipher.hmacSha256(Data(region.utf8), key: key)
        key = HashAndCipher.hmacSha256(Data("s3".utf8), key: key)
        key = HashAndCipher.hmacSha256(Data("aws4_request".utf8), key: key)
        let signature = HashAndCipher.hexLower(HashAndCipher.hmacSha256(Data(toSign.utf8), key: key))

        var headers: [String: String] = [
            "Host": host,
            "x-amz-content-sha256": contentHash,
            "x-amz-date": stamp,
            "Authorization": "AWS4-HMAC-SHA256 Credential=\(accessKey)/\(scope), SignedHeaders=\(headerNames), Signature=\(signature)"
        ]
        if !securityToken.isEmpty {
            headers["x-amz-security-token"] = securityToken
        }
        return (headers, canonicalQuery)
    }

    public static func xunleiGcidBlockSize(fileSize: Int64) -> Int64 {
        var blockSize: Int64 = 0x40000 // 256 KiB
        while fileSize / blockSize > 0x200 && blockSize < 0x200000 {
            blockSize *= 2
        }
        return blockSize
    }

    public static func xunleiGcid(blockSha1Digests: [Data]) -> String {
        var concat = Data()
        for d in blockSha1Digests {
            concat.append(d)
        }
        return HashAndCipher.hexUpper(HashAndCipher.sha1Data(concat))
    }

    public static func xmlEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    public static func xmlError(_ body: String) -> Bool {
        body.range(of: #"<(?:[\w-]+:)?Error(?:\s|>)"#, options: .regularExpression) != nil
    }

    public static func xmlValue(_ body: String, tag: String) -> String {
        let pattern = "<\(NSRegularExpression.escapedPattern(for: tag))>([\\s\\S]*?)</\(NSRegularExpression.escapedPattern(for: tag))>"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: body, range: NSRange(body.startIndex..., in: body)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: body) else {
            return ""
        }
        return String(body[range])
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    public static func completeXml(etags: [String]) -> String {
        var xml = "<CompleteMultipartUpload>"
        for (idx, etag) in etags.enumerated() {
            xml += "<Part><PartNumber>\(idx + 1)</PartNumber><ETag>\(xmlEscape(etag))</ETag></Part>"
        }
        xml += "</CompleteMultipartUpload>"
        return xml
    }

    public static func httpDate(date: Date = Date()) -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return fmt.string(from: date)
    }

    public static func isoStamp(date: Date = Date()) -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return fmt.string(from: date)
    }
}
