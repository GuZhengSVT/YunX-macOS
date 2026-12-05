// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (MagnetLink.kt)

import Foundation

public enum MagnetLink {
    private static let maxNameChars = 80
    private static let btihRegex = RegexHelp.compile(#"xt=urn:btih:([A-Za-z0-9]+)"#, caseInsensitive: true)
    private static let dnRegex = RegexHelp.compile(#"[?&]dn=([^&#]+)"#, caseInsensitive: true)

    public static func isMagnet(_ url: String) -> Bool {
        let t = url.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > 7 && t.lowercased().hasPrefix("magnet:")
    }

    public static func infoHash(_ url: String) -> String? {
        guard isMagnet(url) else { return nil }
        return RegexHelp.firstMatch(btihRegex, in: url)?[1].uppercased()
    }

    public static func displayName(_ url: String, fallbackLabel: String = "磁力下载") -> String {
        guard isMagnet(url) else { return fallbackLabel }
        if let rawDn = RegexHelp.firstMatch(dnRegex, in: url)?[1], !rawDn.isEmpty {
            // 磁力链接用 %20 表示空格，保留字面 '+'（先转成 %2B 再做 percent 解码）
            let preserved = rawDn.replacingOccurrences(of: "+", with: "%2B")
            if let decoded = preserved.removingPercentEncoding {
                let collapsed = decoded
                    .replacingOccurrences(of: #"[\r\n\t]+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !collapsed.isEmpty {
                    return String(collapsed.prefix(maxNameChars))
                }
            }
        }
        if let hash = infoHash(url), !hash.isEmpty {
            return "magnet_\(String(hash.prefix(8)))"
        }
        return fallbackLabel
    }
}
