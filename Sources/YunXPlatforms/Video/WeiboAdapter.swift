// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (WeiboParser.kt)

import Foundation
import YunXCore
import YunXEngine

public final class WeiboAdapter: VideoPlatformAdapter, @unchecked Sendable {
    public let platform: VideoPlatform = .weibo
    private let httpClient: HTTPClient

    private static let referer = "https://weibo.com/"

    public init(httpClient: HTTPClient = .shared) {
        self.httpClient = httpClient
    }

    public func validateCookie(_ cookie: String) async throws -> String? {
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : ""
    }

    public func parse(link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let cleanCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        switch link.kind {
        case "tv":
            let wid = WeiboSigning.midToId(link.id)
            guard !wid.isEmpty else {
                throw VideoParseError(kind: .unknown, message: "微博 tv mid 转换失败")
            }
            return try await parseStatus(wid: wid, originalLink: link, cookie: cleanCookie)
        case "fid":
            return try await parseFid(fid: link.id, originalLink: link, cookie: cleanCookie)
        default:
            return try await parseStatus(wid: link.id, originalLink: link, cookie: cleanCookie)
        }
    }

    private func parseStatus(
        wid: String,
        originalLink: DetectedVideoLink,
        cookie: String
    ) async throws -> VideoParseResult {
        let ms = Int64(Date().timeIntervalSince1970 * 1000)
        guard let url = URL(string: "https://m.weibo.cn/statuses/show?id=\(wid)&_=\(ms)") else {
            throw VideoParseError(kind: .unknown, message: "微博状态链接无效")
        }
        var headers: [String: String] = [
            "User-Agent": PlatformHelpers.chromeDesktopUA,
            "accept": "application/json, text/plain, */*",
            "referer": "https://m.weibo.cn/detail/\(wid)",
            "origin": "https://m.weibo.cn",
            "x-requested-with": "XMLHttpRequest",
            "mweibo-pwa": "1",
            "sec-fetch-site": "same-origin",
            "sec-fetch-mode": "cors",
            "sec-fetch-dest": "empty"
        ]
        if !cookie.isEmpty { headers["Cookie"] = cookie }

        let resp: HTTPResponse
        do {
            resp = try await httpClient.get(url, headers: headers, allowRedirects: false)
        } catch {
            throw VideoParseError(kind: .network, message: "请求微博详情失败：\(error.localizedDescription)")
        }

        if resp.statusCode == 404 || resp.statusCode == 410 {
            throw VideoParseError(kind: .notFound, message: "该微博不存在或已被删除")
        }
        if (300...399).contains(resp.statusCode) {
            throw VideoParseError(kind: .blocked, message: "微博接口触发登录重定向限制，请稍后重试")
        }
        let ct = resp.header("Content-Type").lowercased()
        guard resp.statusCode == 200 else {
            try VideoHttpHelper.requireSuccess(resp, what: "获取微博详情")
            throw VideoParseError(kind: .unknown, message: "获取微博详情失败 (HTTP \(resp.statusCode))")
        }
        guard ct.contains("application/json"), let root = try? resp.jsonObject() else {
            throw VideoParseError(kind: .blocked, message: "微博接口返回非 JSON 内容，可能触发风控验证")
        }

        guard PlatformHelpers.jsonInt(root["ok"]) == 1,
              let data = root["data"] as? [String: Any] else {
            let msg = VideoHttpHelper.optString(root, "msg")
            throw VideoParseError(kind: .notFound, message: msg.isEmpty ? "微博作品不可访问或已删除" : msg)
        }

        return try await buildFromStatusObject(data, originalLink: originalLink, cookie: cookie, allowRetweet: true)
    }

    private func buildFromStatusObject(
        _ data: [String: Any],
        originalLink: DetectedVideoLink,
        cookie: String,
        allowRetweet: Bool
    ) async throws -> VideoParseResult {
        let rawText = VideoHttpHelper.optString(data, "raw_text").isEmpty
            ? cleanStatusText(VideoHttpHelper.optString(data, "text"))
            : VideoHttpHelper.optString(data, "raw_text")
        let title = VideoHttpHelper.optString(data, "status_title").isEmpty ? rawText : VideoHttpHelper.optString(data, "status_title")
        let user = data["user"] as? [String: Any]
        let author = VideoHttpHelper.optString(user, "screen_name")
        let authorId = VideoHttpHelper.optString(user, "id")
        let avatar = VideoHttpHelper.optString(user, "profile_image_url")
        let ts = VideoHttpHelper.parseFlexibleDate(VideoHttpHelper.optString(data, "created_at"))
        let base = VideoHttpHelper.fileBase(title: title, platform: platform, id: originalLink.id)
        let headers = mediaHeaders(cookie: cookie)

        var medias: [VideoMedia] = []
        var coverUrl = ""

        if let pageInfo = data["page_info"] as? [String: Any] {
            let picObj = pageInfo["page_pic"] as? [String: Any]
            coverUrl = VideoHttpHelper.optString(picObj, "url")
            let videoUrl = extractWeiboVideoUrl(pageInfo)
            if !videoUrl.isEmpty {
                medias.append(VideoMedia(kind: .video, url: videoUrl, fileName: "\(base).mp4", headers: headers))
            }
        }

        if let pics = data["pics"] as? [[String: Any]], !pics.isEmpty {
            let resolvedPics = await resolvePics(pics, headers: headers)
            for (idx, item) in resolvedPics.enumerated() {
                let ext = item.motionUrl.isEmpty ? imageExtension(item.url) : "jpg"
                let fileName = "\(base)_\(idx + 1).\(ext)"
                medias.append(
                    VideoMedia(
                        kind: .image,
                        url: item.url,
                        fileName: fileName,
                        size: item.size,
                        quality: item.motionUrl.isEmpty ? "" : "动图",
                        headers: headers,
                        motionUrl: item.motionUrl
                    )
                )
            }
        }

        if medias.isEmpty && allowRetweet, let retweeted = data["retweeted_status"] as? [String: Any] {
            return try await buildFromStatusObject(retweeted, originalLink: originalLink, cookie: cookie, allowRetweet: false)
        }

        guard !medias.isEmpty else {
            throw VideoParseError(kind: .notFound, message: "该微博未包含可解析的视频或图片")
        }

        return VideoHttpHelper.secureMediaUrls(
            VideoParseResult(
                platform: platform,
                title: title,
                text: rawText,
                author: author,
                authorId: authorId,
                authorAvatar: avatar,
                coverUrl: coverUrl,
                timestampSeconds: ts,
                medias: medias,
                originalUrl: originalLink.url
            )
        )
    }

    private func parseFid(fid: String, originalLink: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        guard let url = URL(string: "https://h5.video.weibo.com/api/component?page=/show/\(fid)") else {
            throw VideoParseError(kind: .unknown, message: "微博视频 fid 参数无效")
        }
        var apiHeaders: [String: String] = [
            "User-Agent": PlatformHelpers.chromeDesktopUA,
            "Referer": "https://h5.video.weibo.com/show/\(fid)",
            "Origin": "https://h5.video.weibo.com"
        ]
        if !cookie.isEmpty { apiHeaders["Cookie"] = cookie }

        let payload = "{\"Component_Play_Playinfo\":{\"oid\":\"\(fid)\"}}"
        let text = try await VideoHttpHelper.postForm(
            url: url,
            fields: [("data", payload)],
            headers: apiHeaders,
            what: "获取微博视频组件信息",
            httpClient: httpClient
        )
        guard let data = text.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rootData = root["data"] as? [String: Any],
              let playInfo = rootData["Component_Play_Playinfo"] as? [String: Any] else {
            throw VideoParseError(kind: .unknown, message: "微博视频组件响应格式异常")
        }

        var videoUrl = ""
        if let urls = playInfo["urls"] as? [String: Any] {
            for (_, v) in urls {
                let candidate = PlatformHelpers.jsonString(v).trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty {
                    videoUrl = PlatformHelpers.ensureHttps(candidate)
                    break
                }
            }
        }
        if videoUrl.isEmpty {
            let stream = VideoHttpHelper.optString(playInfo, "stream_url")
            if !stream.isEmpty { videoUrl = PlatformHelpers.ensureHttps(stream) }
        }
        guard !videoUrl.isEmpty else {
            throw VideoParseError(kind: .notFound, message: "未获取到微博视频流地址")
        }

        let title = cleanFidText(VideoHttpHelper.optString(playInfo, "title"))
        let textContent = cleanFidText(VideoHttpHelper.optString(playInfo, "text"))
        let author = VideoHttpHelper.optString(playInfo, "author")
        let avatar = PlatformHelpers.ensureHttps(VideoHttpHelper.optString(playInfo, "avatar"))
        let cover = PlatformHelpers.ensureHttps(VideoHttpHelper.optString(playInfo, "cover_image"))
        let ts = VideoHttpHelper.parseFlexibleDate(VideoHttpHelper.optString(playInfo, "real_date"))
        let base = VideoHttpHelper.fileBase(title: title.isEmpty ? textContent : title, platform: platform, id: fid)

        return VideoHttpHelper.secureMediaUrls(
            VideoParseResult(
                platform: platform,
                title: title.isEmpty ? textContent : title,
                text: textContent.isEmpty ? title : textContent,
                author: author,
                authorAvatar: avatar,
                coverUrl: cover,
                timestampSeconds: ts,
                medias: [VideoMedia(kind: .video, url: videoUrl, fileName: "\(base).mp4", headers: mediaHeaders(cookie: cookie))],
                originalUrl: originalLink.url
            )
        )
    }

    private func extractWeiboVideoUrl(_ pageInfo: [String: Any]) -> String {
        if let urls = pageInfo["urls"] as? [String: Any] {
            for key in ["mp4_720p_mp4", "mp4_hd_mp4", "mp4_ld_mp4"] {
                let v = VideoHttpHelper.optString(urls, key)
                if !v.isEmpty { return PlatformHelpers.ensureHttps(v) }
            }
        }
        if let mediaInfo = pageInfo["media_info"] as? [String: Any] {
            for key in ["mp4_720p_mp4", "mp4_hd_mp4", "stream_url_hd", "stream_url"] {
                let v = VideoHttpHelper.optString(mediaInfo, key)
                if !v.isEmpty { return PlatformHelpers.ensureHttps(v) }
            }
        }
        return ""
    }

    private func resolvePics(
        _ pics: [[String: Any]],
        headers: [String: String]
    ) async -> [(url: String, size: Int64, motionUrl: String)] {
        await withTaskGroup(of: (Int, String, Int64, String).self) { group in
            for (idx, pic) in pics.enumerated() {
                let largest = pic["largest"] as? [String: Any]
                let large = pic["large"] as? [String: Any]
                let raw = VideoHttpHelper.optString(largest, "url").isEmpty
                    ? (VideoHttpHelper.optString(large, "url").isEmpty ? VideoHttpHelper.optString(pic, "url") : VideoHttpHelper.optString(large, "url"))
                    : VideoHttpHelper.optString(largest, "url")
                let motionUrl = VideoHttpHelper.optString(pic, "videoSrc")
                group.addTask { [self] in
                    let resolved = await self.resolveBestPic(rawUrl: PlatformHelpers.ensureHttps(raw), headers: headers)
                    return (idx, resolved.url, resolved.size, motionUrl)
                }
            }
            var out = [(Int, String, Int64, String)]()
            for await item in group { out.append(item) }
            return out.sorted { $0.0 < $1.0 }.filter { !$0.1.isEmpty }.map { ($0.1, $0.2, $0.3) }
        }
    }

    private func resolveBestPic(rawUrl: String, headers: [String: String]) async -> (url: String, size: Int64) {
        guard !rawUrl.isEmpty else { return ("", 0) }
        var candidates: [String] = []
        for spec in ["orj1080", "mw2000", "large"] {
            let rewritten = rewriteSize(rawUrl, size: spec)
            if !candidates.contains(rewritten) { candidates.append(rewritten) }
        }
        if !candidates.contains(rawUrl) { candidates.append(rawUrl) }

        var bestUrl = ""
        var bestSize: Int64 = -1
        await withTaskGroup(of: (String, Int64)?.self) { group in
            for cand in candidates {
                group.addTask { [httpClient] in
                    guard let u = URL(string: cand),
                          let resp = try? await httpClient.head(u, headers: headers) else {
                        return nil
                    }
                    guard (200...299).contains(resp.statusCode) else { return nil }
                    let ct = resp.header("Content-Type").lowercased()
                    guard ct.hasPrefix("image/") else { return nil }
                    let cl = Int64(resp.header("Content-Length")) ?? 0
                    return (cand, cl)
                }
            }
            for await res in group {
                if let res, res.1 >= bestSize {
                    if bestUrl.isEmpty || res.1 > bestSize {
                        bestSize = res.1
                        bestUrl = res.0
                    }
                }
            }
        }
        return bestUrl.isEmpty ? (rawUrl, 0) : (bestUrl, max(0, bestSize))
    }

    private func rewriteSize(_ rawUrl: String, size: String) -> String {
        guard var comps = URLComponents(string: rawUrl) else { return rawUrl }
        var segments = comps.path.split(separator: "/").map(String.init)
        guard !segments.isEmpty else { return rawUrl }
        segments[0] = size
        comps.path = "/" + segments.joined(separator: "/")
        return comps.string ?? rawUrl
    }

    private func mediaHeaders(cookie: String) -> [String: String] {
        var h: [String: String] = [
            "User-Agent": PlatformHelpers.chromeDesktopUA,
            "Referer": Self.referer
        ]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    private func cleanStatusText(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func cleanFidText(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func imageExtension(_ url: String) -> String {
        let ext = (URL(string: url)?.pathExtension ?? "").lowercased()
        return ["jpg", "jpeg", "png", "gif", "webp"].contains(ext) ? ext : "jpg"
    }
}
