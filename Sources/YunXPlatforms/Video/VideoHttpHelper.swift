// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (VideoHttp.kt / VideoLinkParser / VideoLoginScreen.kt)

import Foundation
import YunXCore
import YunXEngine

public enum VideoHttpHelper {
    public static func requireSuccess(_ response: HTTPResponse, what: String) throws {
        if response.isSuccessful { return }
        switch response.statusCode {
        case 403, 418, 429:
            throw VideoParseError(kind: .blocked, message: "\(what)被平台风控拦截 (HTTP \(response.statusCode))，请稍后重试")
        case 404, 410:
            throw VideoParseError(kind: .notFound, message: "\(what)对应的内容不存在或已删除 (HTTP \(response.statusCode))")
        default:
            throw VideoParseError(kind: .unknown, message: "\(what)请求失败 (HTTP \(response.statusCode))")
        }
    }

    public static func getText(
        url: URL,
        headers: [String: String] = [:],
        what: String = "解析视频",
        httpClient: HTTPClient
    ) async throws -> String {
        let resp: HTTPResponse
        do {
            resp = try await httpClient.get(url, headers: headers)
        } catch let e as VideoParseError {
            throw e
        } catch {
            try Task.checkCancellation()
            throw VideoParseError(kind: .network, message: "\(what)网络请求失败：\(error.localizedDescription)")
        }
        try requireSuccess(resp, what: what)
        return resp.text
    }

    public static func getJson(
        url: URL,
        headers: [String: String] = [:],
        what: String = "解析视频",
        httpClient: HTTPClient
    ) async throws -> [String: Any] {
        let text = try await getText(url: url, headers: headers, what: what, httpClient: httpClient)
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw VideoParseError(kind: .unknown, message: "\(what)返回的不是有效 JSON")
        }
        return obj
    }

    public static func postForm(
        url: URL,
        fields: [(String, String)],
        headers: [String: String] = [:],
        what: String = "解析视频",
        httpClient: HTTPClient
    ) async throws -> String {
        let resp: HTTPResponse
        do {
            resp = try await httpClient.postForm(url, headers: headers, fields: fields)
        } catch let e as VideoParseError {
            throw e
        } catch {
            try Task.checkCancellation()
            throw VideoParseError(kind: .network, message: "\(what)网络请求失败：\(error.localizedDescription)")
        }
        try requireSuccess(resp, what: what)
        return resp.text
    }

    public static func expandRedirect(
        url: String,
        headers: [String: String] = [:],
        httpClient: HTTPClient
    ) async -> String? {
        guard let parsed = URL(string: url) else { return nil }
        guard let resp = try? await httpClient.get(parsed, headers: headers, allowRedirects: false) else {
            return nil
        }
        if (300...399).contains(resp.statusCode) {
            let loc = resp.header("Location").trimmingCharacters(in: .whitespacesAndNewlines)
            if !loc.isEmpty {
                return URL(string: loc, relativeTo: parsed)?.absoluteString ?? loc
            }
        }
        let finalStr = resp.finalURL.absoluteString
        return finalStr != url ? finalStr : nil
    }

    public static func extractInlineJson(html: String, key: String, stopAt: String = "</script>") -> String? {
        let escapedKey = NSRegularExpression.escapedPattern(for: key)
        let escapedStop = NSRegularExpression.escapedPattern(for: stopAt)
        let pattern = "\(escapedKey)\\s*=\\s*(.*?)\(escapedStop)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
            return nil
        }
        let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
        guard let match = regex.firstMatch(in: html, options: [], range: nsRange),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: html) else {
            return nil
        }
        var raw = String(html[range]).trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix(";") {
            raw.removeLast()
            raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return raw.isEmpty ? nil : raw
    }

    public static func normalizePastedCookie(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = cleaned.range(of: #"^cookie\s*:\s*"#, options: [.regularExpression, .caseInsensitive]) {
            cleaned.removeSubrange(range)
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pairs = cookiePairsFromJson(cleaned), !pairs.isEmpty {
            return pairs.joined(separator: "; ")
        }
        return cleaned
    }

    private static func cookiePairsFromJson(_ text: String) -> [String]? {
        guard let data = text.data(using: .utf8) else { return nil }
        if text.hasPrefix("{") {
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            var pairs: [String] = []
            for key in obj.keys.sorted() {
                if let scalar = cookieScalar(obj[key]) {
                    pairs.append("\(key)=\(scalar)")
                }
            }
            return pairs
        }
        if text.hasPrefix("[") {
            guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
            var pairs: [String] = []
            for item in arr {
                guard let name = item["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                if let scalar = cookieScalar(item["value"]) {
                    pairs.append("\(name)=\(scalar)")
                }
            }
            return pairs
        }
        return nil
    }

    private static func cookieScalar(_ value: Any?) -> String? {
        guard let value else { return nil }
        if value is NSNull { return nil }
        if let s = value as? String { return s }
        if let n = value as? NSNumber {
            if CFGetTypeID(n as CFTypeRef) == CFBooleanGetTypeID() {
                return n.boolValue ? "true" : "false"
            }
            return n.stringValue
        }
        return nil
    }

    public static func fileBase(title: String, platform: VideoPlatform, id: String) -> String {
        let cleaned = String(DownloadPathPolicy.sanitizeName(title).prefix(80))
        return cleaned.isEmpty ? "\(platform.displayName)_\(id)" : cleaned
    }

    public static func optInt(_ val: Any?, default def: Int = 0) -> Int {
        guard let val, !(val is NSNull) else { return def }
        if let n = val as? NSNumber { return n.intValue }
        if let s = val as? String, let parsed = Int(s) { return parsed }
        return def
    }

    public static func optString(_ dict: [String: Any]?, _ key: String) -> String {
        guard let raw = dict?[key], !(raw is NSNull) else { return "" }
        let s = PlatformHelpers.jsonString(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return s == "null" ? "" : s
    }

    public static func parseFlexibleDate(_ raw: String) -> Int64 {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return 0 }
        if trimmed.allSatisfy(\.isNumber), let n = Int64(trimmed) {
            return n > 10_000_000_000 ? n / 1000 : n
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: trimmed) { return Int64(d.timeIntervalSince1970) }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: trimmed) { return Int64(d.timeIntervalSince1970) }

        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd", "EEE MMM dd HH:mm:ss Z yyyy"] {
            let fmt = DateFormatter()
            fmt.calendar = Calendar(identifier: .gregorian)
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = format
            if let d = fmt.date(from: trimmed) {
                return Int64(d.timeIntervalSince1970)
            }
        }
        return 0
    }

    public static func secureMediaUrls(_ result: VideoParseResult) -> VideoParseResult {
        let updated = result.medias.map { m in
            VideoMedia(
                kind: m.kind,
                url: PlatformHelpers.ensureHttps(m.url),
                fileName: m.fileName,
                size: m.size,
                quality: m.quality,
                partLabel: m.partLabel,
                headers: m.headers,
                isHls: m.isHls,
                audioUrl: m.audioUrl.isEmpty ? "" : PlatformHelpers.ensureHttps(m.audioUrl),
                audioHeaders: m.audioHeaders,
                motionUrl: m.motionUrl.isEmpty ? "" : PlatformHelpers.ensureHttps(m.motionUrl)
            )
        }
        return VideoParseResult(
            platform: result.platform,
            title: result.title,
            text: result.text,
            author: result.author,
            authorId: result.authorId,
            authorAvatar: result.authorAvatar.isEmpty ? "" : PlatformHelpers.ensureHttps(result.authorAvatar),
            coverUrl: result.coverUrl.isEmpty ? "" : PlatformHelpers.ensureHttps(result.coverUrl),
            timestampSeconds: result.timestampSeconds,
            medias: updated,
            originalUrl: result.originalUrl,
            notice: result.notice
        )
    }
}
