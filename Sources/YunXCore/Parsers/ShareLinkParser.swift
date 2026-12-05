// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (ShareLinkParser.kt)

import Foundation

public enum RegexHelp {
    public static func firstMatch(_ regex: NSRegularExpression, in text: String) -> [String]? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        return (0..<match.numberOfRanges).map { idx in
            let r = match.range(at: idx)
            guard r.location != NSNotFound, let swiftRange = Range(r, in: text) else { return "" }
            return String(text[swiftRange])
        }
    }

    public static func allMatches(_ regex: NSRegularExpression, in text: String) -> [[String]] {
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).map { match in
            (0..<match.numberOfRanges).map { idx in
                let r = match.range(at: idx)
                guard r.location != NSNotFound, let swiftRange = Range(r, in: text) else { return "" }
                return String(text[swiftRange])
            }
        }
    }

    public static func compile(_ pattern: String, caseInsensitive: Bool = false) -> NSRegularExpression {
        let opts: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        return try! NSRegularExpression(pattern: pattern, options: opts)
    }

    public static func extractFirstURL(from text: String, trailing: CharacterSet) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let urlMatch = firstMatch(urlRegex, in: trimmed)?.first else { return nil }
        return trimTrailing(urlMatch, chars: trailing)
    }

    public static func trimTrailing(_ str: String, chars: CharacterSet) -> String {
        var result = str
        while let last = result.unicodeScalars.last, chars.contains(last) {
            result.unicodeScalars.removeLast()
        }
        return result
    }

    public static let urlRegex = compile(#"https?://[^\s]+"#)
}

public enum ShareLinkParser {
    private static let trailingChars = CharacterSet(charactersIn: "。，,；;)]}\"'")

    private static let quarkRegex = RegexHelp.compile(#"pan\.quark\.cn/s/([A-Za-z0-9]+)"#, caseInsensitive: true)
    private static let ucRegex = RegexHelp.compile(#"drive\.uc\.cn/s/([A-Za-z0-9]+)"#, caseInsensitive: true)
    private static let xunleiRegex = RegexHelp.compile(#"pan\.xunlei\.com/s/([A-Za-z0-9_-]+)"#, caseInsensitive: true)
    private static let baiduRegex = RegexHelp.compile(#"pan\.baidu\.com/s/(1[A-Za-z0-9_-]+)"#, caseInsensitive: true)
    private static let c139Regex = RegexHelp.compile(#"yun\.139\.com/shareweb/.*?/w/i/([A-Za-z0-9_-]+)"#, caseInsensitive: true)
    private static let pan123Regex1 = RegexHelp.compile(#"123(?:865|pan)\.(?:com|cn)/s/([A-Za-z0-9]+-[A-Za-z0-9]+)"#, caseInsensitive: true)
    private static let pan123Regex2 = RegexHelp.compile(#"share\.123pan\.cn/123pan/([A-Za-z0-9-]+)"#, caseInsensitive: true)
    private static let pan123Regex3 = RegexHelp.compile(#"api/srr\?sk=([A-Za-z0-9-]+)"#, caseInsensitive: true)
    private static let pan115Regex = RegexHelp.compile(#"115(?:cdn|rc)?\.com/s/(sw[A-Za-z0-9]+)"#, caseInsensitive: true)
    private static let pan115CommandRegex = RegexHelp.compile(#"115(?:cdn|rc)?\.com/(sw[A-Za-z0-9]{8,})-([A-Za-z0-9]{4,8})"#, caseInsensitive: true)
    private static let guangyaRegex = RegexHelp.compile(#"guangyapan\.com/s/([A-Za-z0-9_-]+)"#, caseInsensitive: true)
    private static let ilanzouRegex = RegexHelp.compile(#"(?:^|[/.])ilanzou\.(?:com|net|org|cn)/s/([A-Za-z0-9_-]+)"#, caseInsensitive: true)
    private static let lanzouRegex = RegexHelp.compile(#"(?:^|[/.])(?:lanzou[a-z0-9-]*|lan[zs]o[ux]|lanzn)\.(?:com|net|org|cn)/([A-Za-z0-9]+)"#, caseInsensitive: true)

    private static let pwdInUrlRegex = RegexHelp.compile(#"[?&]pwd=([A-Za-z0-9]+)"#)
    private static let pwdIn115UrlRegex = RegexHelp.compile(#"[?&]password=([A-Za-z0-9]+)"#)
    private static let pwdInLanzouUrlRegex = RegexHelp.compile(#"[?&](?:pwd|pass|passcode|password)=([A-Za-z0-9]+)"#, caseInsensitive: true)
    private static let pwdInTextRegex = RegexHelp.compile(#"(?:提取码|访问码|密码)[：:]\s*([A-Za-z0-9]{4,8})"#)

    public static func parse(_ text: String) -> ParsedShare? {
        guard let url = RegexHelp.extractFirstURL(from: text, trailing: trailingChars) else {
            return nil
        }

        let standardPwd = {
            RegexHelp.firstMatch(pwdInUrlRegex, in: url)?[1]
                ?? RegexHelp.firstMatch(pwdInTextRegex, in: text)?[1]
        }

        if let m = RegexHelp.firstMatch(quarkRegex, in: url) {
            return ParsedShare(shareId: m[1], pwd: standardPwd(), platform: .quark)
        }
        if let m = RegexHelp.firstMatch(ucRegex, in: url) {
            return ParsedShare(shareId: m[1], pwd: standardPwd(), platform: .uc)
        }
        if let m = RegexHelp.firstMatch(xunleiRegex, in: url) {
            return ParsedShare(shareId: m[1], pwd: standardPwd(), platform: .xunlei)
        }
        if let m = RegexHelp.firstMatch(baiduRegex, in: url) {
            let sid = m[1]
            let surl = sid.hasPrefix("1") ? String(sid.dropFirst()) : sid
            return ParsedShare(shareId: surl, pwd: standardPwd(), platform: .baidu)
        }
        if let m = RegexHelp.firstMatch(c139Regex, in: url) {
            return ParsedShare(shareId: m[1], pwd: standardPwd(), platform: .c139)
        }
        if let m = RegexHelp.firstMatch(pan123Regex1, in: url)
            ?? RegexHelp.firstMatch(pan123Regex2, in: url)
            ?? RegexHelp.firstMatch(pan123Regex3, in: url) {
            return ParsedShare(shareId: m[1], pwd: standardPwd(), platform: .pan123)
        }
        if let m = RegexHelp.firstMatch(pan115Regex, in: url) {
            let pwd = RegexHelp.firstMatch(pwdIn115UrlRegex, in: url)?[1]
                ?? RegexHelp.firstMatch(pwdInTextRegex, in: text)?[1]
            return ParsedShare(shareId: m[1], pwd: pwd, platform: .pan115)
        }
        if let m = RegexHelp.firstMatch(pan115CommandRegex, in: url) {
            return ParsedShare(shareId: m[1], pwd: m[2], platform: .pan115)
        }
        if let m = RegexHelp.firstMatch(guangyaRegex, in: url) {
            return ParsedShare(shareId: m[1], pwd: standardPwd(), platform: .guangya)
        }
        // 蓝奏云优享版必须先于蓝奏云匹配
        if let m = RegexHelp.firstMatch(ilanzouRegex, in: url) {
            let pwd = RegexHelp.firstMatch(pwdInLanzouUrlRegex, in: url)?[1]
                ?? RegexHelp.firstMatch(pwdInTextRegex, in: text)?[1]
            return ParsedShare(shareId: m[1], pwd: pwd, platform: .ilanzou)
        }
        if let m = RegexHelp.firstMatch(lanzouRegex, in: url) {
            let pwd = RegexHelp.firstMatch(pwdInLanzouUrlRegex, in: url)?[1]
                ?? RegexHelp.firstMatch(pwdInTextRegex, in: text)?[1]
            return ParsedShare(shareId: m[1], pwd: pwd, platform: .lanzou)
        }
        return nil
    }
}
