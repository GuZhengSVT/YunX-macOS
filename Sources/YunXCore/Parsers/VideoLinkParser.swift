// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ ae85eb0 (VideoLinkParser.kt)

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

    // 微信直链的查询串可能带签名，识别时读取组件，传给下载器时保留原始编码和参数顺序。
    private static func parseWeChat(_ input: String) -> DetectedVideoLink? {
        let url = input.replacingOccurrences(of: "&amp;", with: "&")
        guard let parts = URLComponents(string: url), parts.user == nil, parts.password == nil,
              let host = parts.host?.lowercased() else { return nil }
        let path = parts.percentEncodedPath
        func query(_ key: String) -> String {
            parts.queryItems?.first { $0.name.lowercased() == key }?.value ?? ""
        }
        func link(_ kind: String, _ id: String = "") -> DetectedVideoLink {
            DetectedVideoLink(platform: .wechatMP, kind: kind, id: id, url: url)
        }
        switch host {
        case "mp.weixin.qq.com":
            if path.range(of: #"^/s/[A-Za-z0-9_-]{6,}/?$"#, options: .regularExpression) != nil {
                return link("article", String(path.split(separator: "/")[1]))
            }
            if path == "/s", !query("__biz").isEmpty {
                // __biz 只标识公众号，同一账号的多篇文章需要按消息和篇次区分。
                let keys = ["__biz", "mid", "idx", "sn"]
                return link("article", HashAndCipher.sha256Hex(keys.map(query).joined(separator: "\0")))
            }
        case "weixin.qq.com" where path.hasPrefix("/sph/"):
            let id = path.dropFirst(5).prefix { $0 != "/" }
            if !id.isEmpty { return link("sph", String(id)) }
        case "channels.weixin.qq.com" where path == "/finder-preview/pages/sph":
            if !query("id").isEmpty { return link("sph", query("id")) }
        case "finder.video.qq.com" where path.lowercased().contains("/stodownload"):
            return link("direct")
        case "mpvideo.qpic.cn", "mmbiz.qpic.cn":
            if path.count > 1 { return link("direct") }
        default: break
        }
        return nil
    }

    public static func parse(_ text: String) -> DetectedVideoLink? {
        guard let url = RegexHelp.extractFirstURL(from: text, trailing: trailingChars) else {
            return nil
        }
        if let wechat = parseWeChat(url) { return wechat }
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
