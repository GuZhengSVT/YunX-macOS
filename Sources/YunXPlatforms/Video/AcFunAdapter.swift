// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (AcFunParser.kt)

import Foundation
import YunXCore
import YunXEngine

public final class AcFunAdapter: VideoPlatformAdapter, @unchecked Sendable {
    public let platform: VideoPlatform = .acfun
    private let httpClient: HTTPClient

    private static let referer = "https://www.acfun.cn/"

    public init(httpClient: HTTPClient = .shared) {
        self.httpClient = httpClient
    }

    public func validateCookie(_ cookie: String) async throws -> String? {
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : ""
    }

    public func parse(link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        guard let url = URL(string: "https://www.acfun.cn/v/ac\(link.id)?quickViewId=videoInfo_new&ajaxpipe=1") else {
            throw VideoParseError(kind: .unknown, message: "AcFun 链接格式无效")
        }
        var headers: [String: String] = [
            "User-Agent": PlatformHelpers.chromeDesktopUA,
            "Referer": Self.referer
        ]
        let cleanCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanCookie.isEmpty { headers["Cookie"] = cleanCookie }

        let html = try await VideoHttpHelper.getText(url: url, headers: headers, what: "获取 AcFun 页面", httpClient: httpClient)
        guard let rawJson = VideoHttpHelper.extractInlineJson(html: html, key: "window.videoInfo", stopAt: "</script>") else {
            throw VideoParseError(kind: .unknown, message: "未在 AcFun 页面中找到视频信息")
        }
        let unescaped = PlatformHelpers.unescapeJsQuotes(
            rawJson.replacingOccurrences(of: "\\\\\"", with: "\\\"")
        )
        guard let data = unescaped.data(using: .utf8),
              let videoInfo = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw VideoParseError(kind: .unknown, message: "解析 AcFun videoInfo JSON 失败")
        }

        let currentVideoInfo = videoInfo["currentVideoInfo"] as? [String: Any]
        let ksPlayDict: [String: Any]?
        if let dict = currentVideoInfo?["ksPlayJson"] as? [String: Any] {
            ksPlayDict = dict
        } else if let str = currentVideoInfo?["ksPlayJson"] as? String,
                  let d = str.data(using: .utf8) {
            ksPlayDict = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        } else {
            ksPlayDict = nil
        }

        let adaptationSet = ksPlayDict?["adaptationSet"] as? [[String: Any]] ?? []
        let representations = adaptationSet.first?["representation"] as? [[String: Any]] ?? []
        let chosen = representations.count > 3 ? representations[3] : representations.first
        let streamUrl = VideoHttpHelper.optString(chosen, "url")
        guard !streamUrl.isEmpty else {
            throw VideoParseError(kind: .unknown, message: "AcFun 未返回可用的播放流地址")
        }

        let title = VideoHttpHelper.optString(videoInfo, "title")
        let desc = VideoHttpHelper.optString(videoInfo, "description")
        let user = videoInfo["user"] as? [String: Any]
        let author = VideoHttpHelper.optString(user, "name")
        let authorId = VideoHttpHelper.optString(user, "id")
        let avatar = VideoHttpHelper.optString(user, "headUrl")
        let cover = VideoHttpHelper.optString(videoInfo, "coverUrl")

        var timestampSeconds: Int64 = 0
        if let tsRaw = videoInfo["createTimeMillis"] {
            let ms = PlatformHelpers.jsonInt64(tsRaw)
            if ms > 0 { timestampSeconds = ms / 1000 }
        }
        if timestampSeconds == 0 {
            timestampSeconds = VideoHttpHelper.parseFlexibleDate(VideoHttpHelper.optString(videoInfo, "createTime"))
        }

        let base = VideoHttpHelper.fileBase(title: title, platform: platform, id: link.id)
        let qualityLabel = VideoHttpHelper.optString(chosen, "qualityLabel").isEmpty ? "720P" : VideoHttpHelper.optString(chosen, "qualityLabel")
        let media = VideoMedia(
            kind: .video,
            url: PlatformHelpers.ensureHttps(streamUrl),
            fileName: "\(base).mp4",
            quality: qualityLabel,
            headers: headers,
            isHls: true
        )

        return VideoHttpHelper.secureMediaUrls(
            VideoParseResult(
                platform: platform,
                title: title,
                text: desc,
                author: author,
                authorId: authorId,
                authorAvatar: avatar,
                coverUrl: cover,
                timestampSeconds: timestampSeconds,
                medias: [media],
                originalUrl: link.url
            )
        )
    }
}
