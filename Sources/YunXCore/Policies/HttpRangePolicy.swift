// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (HttpRangePolicy.kt)

import Foundation

public struct ParsedContentRange: Equatable, Sendable {
    public let start: Int64
    public let end: Int64
    public let total: Int64?

    public init(start: Int64, end: Int64, total: Int64?) {
        self.start = start
        self.end = end
        self.total = total
    }
}

public enum HttpRangePolicy {
    private static let regex = RegexHelp.compile(#"^bytes\s+(\d+)-(\d+)/(\d+|\*)$"#, caseInsensitive: true)

    public static func parse(_ headerValue: String?) -> ParsedContentRange? {
        guard let raw = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let m = RegexHelp.firstMatch(regex, in: raw),
              let start = Int64(m[1]),
              let end = Int64(m[2]),
              start >= 0,
              end >= start else {
            return nil
        }
        let totalStr = m[3]
        let total: Int64?
        if totalStr == "*" {
            total = nil
        } else {
            guard let t = Int64(totalStr), end < t else { return nil }
            total = t
        }
        return ParsedContentRange(start: start, end: end, total: total)
    }

    public static func matches(_ headerValue: String?, requestedStart: Int64, requestedEnd: Int64? = nil) -> Bool {
        guard let parsed = parse(headerValue), parsed.start == requestedStart else { return false }
        if let requestedEnd, parsed.end != requestedEnd { return false }
        return true
    }
}
