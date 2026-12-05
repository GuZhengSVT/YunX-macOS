// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import Foundation
import YunXCore
import YunXEngine

public enum PlatformHelpers {
    public static let chromeDesktopUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    public static let iphoneUA =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    public static func cookieMap(from cookieHeader: String) -> [String: String] {
        var map = [String: String]()
        for part in cookieHeader.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            let val = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                map[key] = val
            }
        }
        return map
    }

    public static func cookieString(from map: [String: String]) -> String {
        map.keys.sorted().map { "\($0)=\(map[$0] ?? "")" }.joined(separator: "; ")
    }

    public static func mergeCookies(existing: String, setCookies: [HTTPCookie], filterKeys: Set<String>? = nil) -> String {
        guard !setCookies.isEmpty else { return existing }
        var map = cookieMap(from: existing)
        for cookie in setCookies {
            if let filterKeys, !filterKeys.contains(cookie.name) { continue }
            map[cookie.name] = cookie.value
        }
        return cookieString(from: map)
    }

    public static func upsertCookiePair(in cookieHeader: String, name: String, value: String) -> String {
        var map = cookieMap(from: cookieHeader)
        map[name] = value
        return cookieString(from: map)
    }

    public static func removeCookie(named name: String, from cookieHeader: String) -> String {
        var map = cookieMap(from: cookieHeader)
        map.removeValue(forKey: name)
        return cookieString(from: map)
    }

    public static func jsonInt64(_ val: Any?) -> Int64 {
        if let n = val as? NSNumber { return n.int64Value }
        if let s = val as? String, let parsed = Int64(s) { return parsed }
        return 0
    }

    public static func jsonInt(_ val: Any?) -> Int {
        if let n = val as? NSNumber { return n.intValue }
        if let s = val as? String, let parsed = Int(s) { return parsed }
        return 0
    }

    public static func jsonString(_ val: Any?) -> String {
        if let s = val as? String { return s }
        if let n = val as? NSNumber { return n.stringValue }
        return ""
    }

    public static func jsonBool(_ val: Any?) -> Bool {
        if let b = val as? Bool { return b }
        if let n = val as? NSNumber { return n.intValue != 0 }
        if let s = val as? String { return s == "true" || s == "1" }
        return false
    }

    public static func unescapeJsQuotes(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\\"", with: "\"")
           .replacingOccurrences(of: "\\/", with: "/")
    }

    public static func ensureHttps(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("//") { return "https:" + trimmed }
        if trimmed.lowercased().hasPrefix("http://") { return "https://" + String(trimmed.dropFirst(7)) }
        return trimmed
    }

    public static func extractBalancedJson(after marker: String, in html: String) -> String? {
        guard let markerRange = html.range(of: marker) else { return nil }
        var idx = markerRange.upperBound
        while idx < html.endIndex && html[idx] != "{" && html[idx] != "[" {
            idx = html.index(after: idx)
        }
        guard idx < html.endIndex else { return nil }
        let openChar = html[idx]
        let closeChar: Character = (openChar == "{") ? "}" : "]"
        var depth = 0
        var inString = false
        var quoteChar: Character = "\""
        var escaped = false
        var cur = idx

        while cur < html.endIndex {
            let ch = html[cur]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == quoteChar {
                    inString = false
                }
            } else {
                if ch == "\"" || ch == "'" {
                    inString = true
                    quoteChar = ch
                } else if ch == openChar {
                    depth += 1
                } else if ch == closeChar {
                    depth -= 1
                    if depth == 0 {
                        return String(html[idx...cur])
                    }
                }
            }
            cur = html.index(after: cur)
        }
        return nil
    }

    /// 跨账号持久化/复用 temp-transfer 辅助：生成唯一临时目录名
    public static func uniqueTempFolderName(prefix: String = "tr_") -> String {
        let nano = UInt64(Date().timeIntervalSince1970 * 1_000_000_000)
        let rand = Int.random(in: 100_000...999_999)
        return "\(prefix)\(nano)_\(rand)"
    }
}

/// 所有网盘适配器共用默认下载/预览基础与辅助扩展
public final class CloudAdapterRegistry: @unchecked Sendable {
    public let adapters: [CloudPlatform: CloudDriveAdapter]

    public init(adapters: [CloudDriveAdapter]) {
        var map = [CloudPlatform: CloudDriveAdapter]()
        for a in adapters { map[a.platform] = a }
        self.adapters = map
    }

    public func adapter(for platform: CloudPlatform) -> CloudDriveAdapter? {
        adapters[platform]
    }
}
