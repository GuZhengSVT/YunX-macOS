// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (LogRedactor.kt)

import Foundation

public enum LogRedactor {
    private static let absoluteUrlRegex = RegexHelp.compile(#"(?:https?|baidu-p2p)://[^\s"'<>]+"#, caseInsensitive: true)
    private static let secretRegex = RegexHelp.compile(
        #"\b(cookie|authorization|access[_-]?token|refresh[_-]?token|captcha[_-]?token|bduss|stoken|__puus|__pus|rmkey|signature|sign)\b(["']?\s*[=:]\s*["']?)((?:(?:bearer|basic|token)[ \t]+)?[^\s,;"']+)"#,
        caseInsensitive: true
    )

    public static func url(_ rawValue: String?) -> String {
        guard let raw = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return "<none>"
        }
        if raw.lowercased().hasPrefix("baidu-p2p://") { return "baidu-p2p://<redacted>" }
        guard let parsed = URL(string: raw) else {
            return "<invalid-url>"
        }
        guard let scheme = parsed.scheme?.lowercased(), !scheme.isEmpty else {
            return "<relative-url>"
        }
        guard let host = parsed.host?.lowercased(), !host.isEmpty else {
            return "<\(scheme)-url>"
        }
        let port = parsed.port
        let isDefault = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
        let portPart = (port != nil && !isDefault) ? ":\(port!)" : ""
        return "\(scheme)://\(host)\(portPart)"
    }

    public static func line(_ raw: String) -> String {
        var result = raw
        let matches = absoluteUrlRegex.matches(in: result, range: NSRange(result.startIndex..., in: result))
        for m in matches.reversed() {
            if let r = Range(m.range, in: result) {
                let redacted = url(String(result[r]))
                result.replaceSubrange(r, with: redacted)
            }
        }
        let secMatches = secretRegex.matches(in: result, range: NSRange(result.startIndex..., in: result))
        for m in secMatches.reversed() {
            if m.numberOfRanges >= 4,
               let fullRange = Range(m.range, in: result),
               let r1 = Range(m.range(at: 1), in: result),
               let r2 = Range(m.range(at: 2), in: result) {
                let replacement = "\(result[r1])\(result[r2])<redacted>"
                result.replaceSubrange(fullRange, with: replacement)
            }
        }
        return result
    }
}
