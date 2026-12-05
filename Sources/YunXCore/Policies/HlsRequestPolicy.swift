// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (HlsRequestPolicy.kt)

import Foundation

public enum HlsRequestPolicy {
    private static let sensitiveHeaderNames: Set<String> = [
        "authorization",
        "cookie",
        "origin",
        "proxy-authorization",
        "referer"
    ]

    public static func initialURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              !(url.host?.isEmpty ?? true) else {
            throw YunXError.invalidArgument("HLS 仅允许有效的 HTTPS 链接")
        }
        return url
    }

    public static func resolve(base: URL, candidate: String) throws -> URL {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let resolved = URL(string: trimmed, relativeTo: base)?.absoluteURL,
              resolved.scheme?.lowercased() == "https",
              !(resolved.host?.isEmpty ?? true) else {
            throw YunXError.invalidArgument("HLS 分片或子清单仅允许 HTTPS 链接")
        }
        return resolved
    }

    public static func effectivePort(for url: URL) -> Int {
        if let p = url.port { return p }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return -1
        }
    }

    public static func sameOrigin(_ left: URL, _ right: URL) -> Bool {
        guard let ls = left.scheme?.lowercased(),
              let rs = right.scheme?.lowercased(),
              let lh = left.host?.lowercased(),
              let rh = right.host?.lowercased() else {
            return false
        }
        return ls == rs && lh == rh && effectivePort(for: left) == effectivePort(for: right)
    }

    public static func headers(for target: URL, credentialOrigin: URL, headers: [String: String]) -> [String: String] {
        if sameOrigin(target, credentialOrigin) {
            return headers
        }
        var filtered = [String: String]()
        for (k, v) in headers {
            if !sensitiveHeaderNames.contains(k.lowercased()) {
                filtered[k] = v
            }
        }
        return filtered
    }
}
