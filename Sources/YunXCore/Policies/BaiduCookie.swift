// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (BaiduConstants.kt / BaiduLoginScreen.kt)

import Foundation

public enum BaiduCookie {
    private static let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-.^_~" + "\u{60}|")

    public static func fields(_ header: String) -> [String: String] {
        var values = [String: String]()
        var body = header.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.lowercased().hasPrefix("cookie:") { body.removeFirst(7) }
        for item in body.components(separatedBy: CharacterSet(charactersIn: ";\r\n")) {
            guard let separator = item.firstIndex(of: "=") else { continue }
            let key = item[..<separator].trimmingCharacters(in: .whitespaces)
            let value = item[item.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, key.unicodeScalars.allSatisfy(allowed.contains),
                  !value.isEmpty, !["null", "undefined"].contains(value.lowercased()),
                  value.rangeOfCharacter(from: .controlCharacters) == nil,
                  values[key] == nil else { continue }
            values[key] = value
        }
        return values
    }

    public static func sanitize(_ header: String) -> String {
        fields(header).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    public static func isComplete(_ header: String) -> Bool {
        let values = fields(header)
        return values["BDUSS"] != nil && values["STOKEN"] != nil
    }

    public static func header(from cookies: [HTTPCookie]) -> String {
        let candidates = cookies.filter { $0.path == "/" && ($0.expiresDate ?? .distantFuture) > Date() }
        func pairs(domain: String) -> [String] {
            candidates.filter {
                let host = $0.domain.lowercased()
                return host == domain || host == "." + domain
            }.map { "\($0.name)=\($0.value)" }
        }
        // Passport 与网盘的 STOKEN 不通用。优先采用 pan.baidu.com 的值。
        let pan = pairs(domain: "pan.baidu.com")
        let root = pairs(domain: "baidu.com").filter { !$0.hasPrefix("STOKEN=") }
        return sanitize((pan + root).joined(separator: "; "))
    }
}
