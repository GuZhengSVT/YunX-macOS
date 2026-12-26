// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (VideoLinkParser.kt)

import Foundation

public enum VideoLinkParser {
    private static let trailingChars = CharacterSet(charactersIn: "。，,；;)]}\"'、！？…")

    private struct Rule {
        let platform: VideoPlatform
        let kind: String
        let regex: NSRegularExpression
    }

    private static let rules: [Rule] = [
        // 抖音
        Rule(platform: .douyin, kind: "short", regex: RegexHelp.compile(#"v\.douyin\.com/[A-Za-z0-9_\-]+"#, caseInsensitive: true)),
        Rule(platform: .douyin, kind: "short", regex: RegexHelp.compile(#"jx\.douyin\.com/[A-Za-z0-9_\-]+"#, caseInsensitive: true)),
        Rule(platform: .douyin, kind: "video", regex: RegexHelp.compile(#"(?:www\.)?douyin\.com/(video|note)/(\d{10,})"#, caseInsensitive: true)),
        Rule(platform: .douyin, kind: "video", regex: RegexHelp.compile(#"douyin\.com/[^\s]*[?&]modal_id=(\d{10,})"#, caseInsensitive: true)),
        Rule(platform: .douyin, kind: "video", regex: RegexHelp.compile(#"iesdouyin\.com/share/(?:slides|video|note)/(\d{10,})"#, caseInsensitive: true)),
        Rule(platform: .douyin, kind: "video", regex: RegexHelp.compile(#"m\.douyin\.com/share/(?:slides|video|note)/(\d{10,})"#, caseInsensitive: true)),
        Rule(platform: .douyin, kind: "video", regex: RegexHelp.compile(#"jingxuan\.douyin\.com/m/(?:slides|video|note)/(\d{10,})"#, caseInsensitive: true)),
        // 小红书
        Rule(platform: .xhs, kind: "short", regex: RegexHelp.compile(#"xhslink\.(?:com|cn)/[A-Za-z0-9._?%&+=/#@\-]+"#, caseInsensitive: true)),
        Rule(platform: .xhs, kind: "note", regex: RegexHelp.compile(#"xiaohongshu\.com/(?:explore|discovery/item|discovery)/([0-9a-zA-Z]{10,})"#, caseInsensitive: true)),
        // 快手
        Rule(platform: .kuaishou, kind: "short", regex: RegexHelp.compile(#"v\.kuaishou\.com/[A-Za-z\d._?%&+\-=/#]+"#, caseInsensitive: true)),
        Rule(platform: .kuaishou, kind: "photo", regex: RegexHelp.compile(#"(?:www\.)?kuaishou\.com/(?:short-video|fw/photo|fw/long-video)/([A-Za-z\d]+)"#, caseInsensitive: true)),
        Rule(platform: .kuaishou, kind: "photo", regex: RegexHelp.compile(#"(?:www\.)?kuaishou\.com/f/([A-Za-z\d]+)"#, caseInsensitive: true)),
        Rule(platform: .kuaishou, kind: "photo", regex: RegexHelp.compile(#"(?:v\.m\.)?chenzhongtech\.com/fw/(?:photo|long-video)/([A-Za-z\d]+)"#, caseInsensitive: true)),
        // 微博
        Rule(platform: .weibo, kind: "tv", regex: RegexHelp.compile(#"weibo\.com/tv/show/\d{4}:\d+\?mid=(\d+)"#, caseInsensitive: true)),
        Rule(platform: .weibo, kind: "fid", regex: RegexHelp.compile(#"video\.weibo\.com/show\?fid=(\d+:\d+)"#, caseInsensitive: true)),
        Rule(platform: .weibo, kind: "status", regex: RegexHelp.compile(#"weibo\.cn/(?:status|statuses|detail)/([0-9a-zA-Z]+)"#, caseInsensitive: true)),
        Rule(platform: .weibo, kind: "status", regex: RegexHelp.compile(#"weibo\.com/\d+/([0-9a-zA-Z]{6,})"#, caseInsensitive: true)),
        // AcFun
        Rule(platform: .acfun, kind: "ac", regex: RegexHelp.compile(#"acfun\.cn/.*(?:ac=|/ac)(\d+)"#, caseInsensitive: true)),
        // 哔哩哔哩
        Rule(platform: .bilibili, kind: "short", regex: RegexHelp.compile(#"b23\.tv/[A-Za-z\d]+"#, caseInsensitive: true)),
        Rule(platform: .bilibili, kind: "short", regex: RegexHelp.compile(#"bili2233\.cn/[A-Za-z\d]+"#, caseInsensitive: true)),
        Rule(platform: .bilibili, kind: "video", regex: RegexHelp.compile(#"bilibili\.com/(?:[a-z]{2}(?:-[a-z]{2,4})?/)?video/(BV[0-9a-zA-Z]{10}|av\d+)"#, caseInsensitive: true)),
        // Pixiv
        Rule(platform: .pixiv, kind: "artwork", regex: RegexHelp.compile(#"pixiv\.net/(?:[a-z]{2}/)?artworks/(\d+)"#, caseInsensitive: true)),
        Rule(platform: .pixiv, kind: "artwork", regex: RegexHelp.compile(#"pixiv\.net/member_illust\.php\?[^\s]*illust_id=(\d+)"#, caseInsensitive: true))
    ]

    public static func parse(_ text: String) -> DetectedVideoLink? {
        guard let url = RegexHelp.extractFirstURL(from: text, trailing: trailingChars) else {
            return nil
        }
        for rule in rules {
            guard let groups = RegexHelp.firstMatch(rule.regex, in: url) else { continue }
            let isShort = rule.kind == "short"
            let id = isShort ? "" : (groups.last ?? "")
            if !isShort && id.isEmpty { continue }
            return DetectedVideoLink(
                platform: rule.platform,
                kind: rule.kind,
                id: id,
                url: url,
                isShortLink: isShort
            )
        }
        return nil
    }
}
