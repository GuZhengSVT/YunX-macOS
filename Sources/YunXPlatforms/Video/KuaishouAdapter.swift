// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (KuaishouParser.kt)

import Foundation
import YunXCore
import YunXEngine

public final class KuaishouAdapter: VideoPlatformAdapter, @unchecked Sendable {
    public let platform: VideoPlatform = .kuaishou
    private let httpClient: HTTPClient

    private static let referer = "https://v.kuaishou.com/"

    public init(httpClient: HTTPClient = .shared) {
        self.httpClient = httpClient
    }

    public func validateCookie(_ cookie: String) async throws -> String? {
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : ""
    }

    public func parse(link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        var headers: [String: String] = [
            "User-Agent": PlatformHelpers.iphoneUA,
            "Referer": Self.referer
        ]
        let cleanCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanCookie.isEmpty { headers["Cookie"] = cleanCookie }

        var pageUrlStr = (await VideoHttpHelper.expandRedirect(url: link.url, headers: headers, httpClient: httpClient)) ?? link.url
        pageUrlStr = pageUrlStr.replacingOccurrences(of: "/fw/long-video/", with: "/fw/photo/")
        guard let pageUrl = URL(string: pageUrlStr) else {
            throw VideoParseError(kind: .unknown, message: "快手分享链接无效")
        }

        let html = try await VideoHttpHelper.getText(url: pageUrl, headers: headers, what: "获取快手分享页", httpClient: httpClient)
        guard let jsonText = PlatformHelpers.extractBalancedJson(after: "window.INIT_STATE", in: html)
                ?? VideoHttpHelper.extractInlineJson(html: html, key: "window.INIT_STATE", stopAt: "</script>"),
              let data = jsonText.data(using: .utf8),
              let initState = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw VideoParseError(kind: .unknown, message: "未在快手页面中找到 INIT_STATE 数据")
        }

        var selectedEntry: [String: Any]?
        var selectedPhoto: [String: Any]?
        for key in initState.keys {
            if let entry = initState[key] as? [String: Any],
               let photo = entry["photo"] as? [String: Any] {
                selectedEntry = entry
                selectedPhoto = photo
                break
            }
        }
        guard let photo = selectedPhoto else {
            throw VideoParseError(kind: .notFound, message: "未找到快手作品内容（可能已失效或被风控）")
        }

        let caption = VideoHttpHelper.optString(photo, "caption")
        let author = VideoHttpHelper.optString(photo, "userName").replacingOccurrences(of: "\u{3164}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        let authorId = VideoHttpHelper.optString(photo, "userId")
        let avatar = VideoHttpHelper.optString(photo, "headUrl")
        let coverUrls = photo["coverUrls"] as? [[String: Any]] ?? []
        let coverUrl = VideoHttpHelper.optString(coverUrls.first, "url")
        let tsMs = PlatformHelpers.jsonInt64(photo["timestamp"])
        let timestampSeconds = tsMs > 10_000_000_000 ? tsMs / 1000 : tsMs

        var medias: [VideoMedia] = []
        let base = VideoHttpHelper.fileBase(title: caption, platform: platform, id: link.id)

        let mainMvUrls = photo["mainMvUrls"] as? [[String: Any]] ?? []
        let videoUrl = VideoHttpHelper.optString(mainMvUrls.first, "url")
        if !videoUrl.isEmpty {
            medias.append(
                VideoMedia(
                    kind: .video,
                    url: videoUrl,
                    fileName: "\(base).mp4",
                    headers: headers
                )
            )
        }

        let extParams = (selectedEntry?["ext_params"] as? [String: Any]) ?? (photo["ext_params"] as? [String: Any])
        if let atlas = (extParams?["atlas"] as? [String: Any]) ?? (photo["atlas"] as? [String: Any]) {
            let cdnList = atlas["cdnList"] as? [[String: Any]] ?? []
            let cdn = VideoHttpHelper.optString(cdnList.first, "cdn")
            let routes = atlas["list"] as? [String] ?? []
            if !cdn.isEmpty && !routes.isEmpty {
                for (index, route) in routes.enumerated() {
                    let trimmedRoute = route.hasPrefix("/") ? route : "/\(route)"
                    let imgUrl = "https://\(cdn)\(trimmedRoute)"
                    let ext = (URL(string: imgUrl)?.pathExtension).flatMap { $0.isEmpty ? nil : $0 } ?? "jpg"
                    medias.append(
                        VideoMedia(
                            kind: .image,
                            url: imgUrl,
                            fileName: "\(base)_\(index + 1).\(ext)",
                            headers: headers
                        )
                    )
                }
            }
        }

        guard !medias.isEmpty else {
            throw VideoParseError(kind: .unknown, message: "快手作品未包含可下载的视频或图片")
        }

        return VideoHttpHelper.secureMediaUrls(
            VideoParseResult(
                platform: platform,
                title: caption,
                text: caption,
                author: author,
                authorId: authorId,
                authorAvatar: avatar,
                coverUrl: coverUrl,
                timestampSeconds: timestampSeconds,
                medias: medias,
                originalUrl: link.url
            )
        )
    }
}
