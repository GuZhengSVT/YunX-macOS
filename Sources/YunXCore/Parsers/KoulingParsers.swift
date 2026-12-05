// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (C139Kouling.kt / XunleiKouling.kt / StarSeaApi.kt)

import Foundation

public struct C139Kouling: Equatable, Sendable {
    public let code: String
    public let codeType: Int
    public let password: String

    public init(code: String, codeType: Int, password: String = "") {
        self.code = code
        self.codeType = codeType
        self.password = password
    }
}

public enum C139KoulingParser {
    private static let commandRegex = RegexHelp.compile(#"/\*([\p{L}\p{N}_-]{1,64}):/"#)
    private static let explicitPwdRegex = RegexHelp.compile(#"(?:提取码|访问码|密码)\s*[：:]\s*([A-Za-z0-9]{4,8})"#, caseInsensitive: true)

    public static func parse(_ text: String) -> C139Kouling? {
        guard let m = RegexHelp.firstMatch(commandRegex, in: text) else { return nil }
        let code = m[1]
        let pwd = RegexHelp.firstMatch(explicitPwdRegex, in: text)?[1] ?? ""
        let isPureCjk = !code.isEmpty && code.unicodeScalars.allSatisfy { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
        return C139Kouling(code: code, codeType: isPureCjk ? 2 : 1, password: pwd)
    }
}

public enum XunleiKoulingDetector {
    private static let maxLength = 64
    private static let decorations = CharacterSet(charactersIn: "「」『』【】《》〈〉“”‘’\"'`()（）[]{}<>.,，。;；:：!！?？、|")
    private static let shareIdRegex = RegexHelp.compile(#"pan\.xunlei\.com/s/([A-Za-z0-9_-]+)"#, caseInsensitive: true)
    private static let pwdRegex = RegexHelp.compile(#"[?&]pwd=([A-Za-z0-9]+)"#)

    public static func normalize(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: decorations)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func looksLikeKouling(_ text: String) -> Bool {
        let t = normalize(text)
        guard !t.isEmpty, t.count <= maxLength else { return false }
        guard t.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else { return false }
        return t.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
    }

    public static func shareUrlFromLocation(_ location: String?) -> String? {
        guard let loc = location?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty,
              let shareId = RegexHelp.firstMatch(shareIdRegex, in: loc)?[1], !shareId.isEmpty else {
            return nil
        }
        if let pwd = RegexHelp.firstMatch(pwdRegex, in: loc)?[1], !pwd.isEmpty {
            return "https://pan.xunlei.com/s/\(shareId)?pwd=\(pwd)"
        }
        return "https://pan.xunlei.com/s/\(shareId)"
    }
}

public enum StarSeaDetector {
    public static func looksLikeCommand(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 120 else { return false }
        let lower = t.lowercased()
        return !lower.contains("http://") && !lower.contains("https://") && !lower.hasPrefix("magnet:")
    }
}
