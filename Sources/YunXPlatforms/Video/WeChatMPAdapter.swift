// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Adapted from CYQawa/YunX @ ae85eb0 (WechatMpParser.kt), Copyright (C) 2026 CYQawa.

import Foundation
import YunXCore
import YunXEngine

public final class WeChatMPAdapter: VideoPlatformAdapter {
    public let platform: VideoPlatform = .wechatMP
    private let httpClient: HTTPClient
    private static let userAgent = "Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"

    public init(httpClient: HTTPClient = .shared) {
        self.httpClient = httpClient
    }

    public func validateCookie(_ cookie: String) async throws -> String? { nil }

    private static func headers(finder: Bool = false) -> [String: String] {
        ["User-Agent": userAgent, "Referer": finder ? "https://channels.weixin.qq.com/" : "https://mp.weixin.qq.com/"]
    }

    public func parse(link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        guard let url = URL(string: PlatformHelpers.ensureHttps(link.url)), link.platform == platform else {
            throw VideoParseError(kind: .unsupported, message: "微信链接无效")
        }
        switch link.kind {
        case "direct":
            let image = url.host?.lowercased() == "mmbiz.qpic.cn"
            let finder = url.host?.lowercased() == "finder.video.qq.com"
            let date = DateFormatter()
            date.locale = Locale(identifier: "en_US_POSIX")
            date.dateFormat = "yyyyMMdd-HHmmss"
            let ext = image ? Self.imageExtension(link.url) : "mp4"
            let media = VideoMedia(
                kind: image ? .image : .video, url: url.absoluteString,
                fileName: "wx_\(date.string(from: Date())).\(ext)",
                quality: image ? "原图" : "", headers: Self.headers(finder: finder)
            )
            return VideoParseResult(platform: platform, title: image ? "微信图片直链" : "微信视频直链",
                                    medias: [media], originalUrl: link.url)
        case "article":
            var headers = Self.headers()
            headers["Accept-Language"] = "zh-CN,zh;q=0.9"
            let html = try await VideoHttpHelper.getText(url: url, headers: headers, what: "获取微信公众号文章", httpClient: httpClient)
            try Task.checkCancellation()
            return try article(html: html, link: link)
        default:
            throw VideoParseError(kind: .unsupported, message: "微信视频号分享页不提供视频地址，请粘贴有效的视频号媒体直链。")
        }
    }

    private func article(html: String, link: DetectedVideoLink) throws -> VideoParseResult {
        let title = Self.first(in: html, patterns: [
            #"\bmsg_title\s*=\s*['"]([^'"]+)"#,
            #"class=['"]js_title_inner['"][^>]*>([^<]+)"#,
            #"property=['"]og:title['"][^>]*content=['"]([^"']+)"#
        ])
        let author = Self.first(in: html, patterns: [
            #"\bnickname\s*=\s*['"]([^'"]+)"#, #"id=['"]js_name['"][^>]*>([^<]+)"#
        ])
        let time = Self.first(in: html, patterns: [#"\bct\s*=\s*['"]?(\d{9,13})"#])
        let name = DownloadPathPolicy.sanitizeName(title)
        let base = name.isEmpty ? "wechat_\(link.id.prefix(40))" : String(name.prefix(40))
        let covers = Self.coverURLs(html)
        let images = Self.unique(covers + Self.imageURLs(html))
        var medias = images.enumerated().map { index, url in
            VideoMedia(kind: .image, url: url, fileName: "\(base)_\(index + 1).\(Self.imageExtension(url))",
                       quality: "原图", headers: Self.headers())
        }
        let embedded = Self.matches(#"<video\b[^>]*?\bsrc\s*=\s*['"](https?://[^'"]+)"#, in: html)
        let direct = Self.matches(#"(https?://mpvideo\.qpic\.cn/[^"'\\\s<>)]+)"#, in: html)
        let videos = Self.unique((embedded + direct).compactMap(Self.mediaURL))
        for (index, url) in videos.enumerated() {
            let finder = URL(string: url)?.host?.lowercased() == "finder.video.qq.com"
            medias.append(VideoMedia(kind: .video, url: url, fileName: "\(base)_video_\(index + 1).mp4",
                                     headers: Self.headers(finder: finder)))
        }
        guard !medias.isEmpty else {
            if html.contains("环境异常") || html.contains("wappoc_appmsgcaptcha") {
                throw VideoParseError(kind: .blocked, message: "微信要求安全验证，暂时无法读取文章。")
            }
            throw VideoParseError(kind: .unsupported, message: "该文章没有可下载的图片或视频")
        }
        return VideoParseResult(platform: platform, title: title, author: author,
                                coverUrl: covers.first ?? images.first ?? "",
                                timestampSeconds: VideoHttpHelper.parseFlexibleDate(time),
                                medias: medias, originalUrl: link.url)
    }

    private static let cdnPattern = #"\bcdn_url['"]?\s*:\s*['"](https?://[^'"]+)"#

    private static func coverURLs(_ html: String) -> [String] {
        // 不把图片列表或水印元数据里的 cdn_url 误当作页面级封面。
        let wide = first(in: html, patterns: [
            #"\bcdn_url_235_1['"]?\s*:\s*['"](https?://[^'"]+)"#,
            #"\bmsg_cdn_url\s*=\s*['"](https?://[^'"]+)"#,
            #"property=['"]og:image['"][^>]*content=['"](https?://[^"']+)"#
        ])
        let square = first(in: html, patterns: [#"\bcdn_url_1_1['"]?\s*:\s*['"](https?://[^'"]+)"#])
        var banner = wide
        if banner.isEmpty {
            let end = ["picture_page_info_list", "watermark_info"].compactMap { html.range(of: $0)?.lowerBound }.min() ?? html.endIndex
            banner = first(in: String(html[..<end]), patterns: [cdnPattern])
        }
        return [banner, square].compactMap(originalImage)
    }

    private static func imageURLs(_ html: String) -> [String] {
        let start = html.range(of: #"id\s*=\s*['"]js_content['"]"#, options: .regularExpression)?.upperBound ?? html.startIndex
        let body = String(html[start...])
        var urls = matches(#"<img\b[^>]*?\bdata-src\s*=\s*['"](https?://[^'"]+)"#, in: body)
        // 图集页的原图仅在列表中，其他字段还会出现头像、分享图和水印副本。
        if urls.isEmpty, let list = PlatformHelpers.extractBalancedJson(after: "picture_page_info_list", in: html) {
            urls = matches(cdnPattern, in: list)
        }
        if urls.isEmpty {
            var fallback = html
            if let watermark = PlatformHelpers.extractBalancedJson(after: "watermark_info", in: html) {
                fallback = html.replacingOccurrences(of: watermark, with: "")
            }
            urls = matches(#"(https?://mmbiz\.qpic\.cn/[^"'\\\s<>)]+)"#, in: fallback)
        }
        return urls.compactMap(originalImage)
    }

    private static func originalImage(_ raw: String) -> String? {
        guard let url = mediaURL(raw), var parts = URLComponents(string: url) else { return nil }
        parts.percentEncodedPath = parts.percentEncodedPath.replacingOccurrences(
            of: #"/(?:640|750|1080)$"#, with: "/0", options: .regularExpression
        )
        return parts.string
    }

    private static func mediaURL(_ raw: String) -> String? {
        let value = PlatformHelpers.ensureHttps(decode(raw))
        guard let url = URL(string: value), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil else { return nil }
        return url.absoluteString
    }

    private static func imageExtension(_ url: String) -> String {
        let format = URLComponents(string: url)?.queryItems?.first { $0.name == "wx_fmt" }?.value?.lowercased() ?? ""
        return ["png", "webp", "gif"].contains(format) ? format : "jpg"
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static func matches(_ pattern: String, in text: String) -> [String] {
        RegexHelp.allMatches(RegexHelp.compile(pattern, caseInsensitive: true), in: text).map { $0[1] }
    }

    private static func first(in text: String, patterns: [String]) -> String {
        for pattern in patterns {
            if let value = RegexHelp.firstMatch(RegexHelp.compile(pattern, caseInsensitive: true), in: text)?[1] {
                let clean = decode(value).trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { return clean }
            }
        }
        return ""
    }

    private static func decode(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: #"\x26"#, with: "&")
            .replacingOccurrences(of: #"\u0026"#, with: "&")
    }
}
