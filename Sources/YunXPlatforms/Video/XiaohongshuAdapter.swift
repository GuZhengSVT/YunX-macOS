// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ ae85eb0 (XhsParser.kt)

import Foundation
import YunXCore
import YunXEngine

public final class XiaohongshuAdapter: VideoPlatformAdapter, @unchecked Sendable {
    public let platform: VideoPlatform = .xhs
    private let httpClient: HTTPClient

    private static let referer = "https://www.xiaohongshu.com/"

    public init(httpClient: HTTPClient = .shared) {
        self.httpClient = httpClient
    }

    public func validateCookie(_ cookie: String) async throws -> String? {
        let clean = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let url = URL(string: "https://www.xiaohongshu.com/explore") else {
            return nil
        }
        let resp = try await httpClient.get(url, headers: exploreHeaders(cookie: clean), timeout: 15)
        let finalStr = resp.finalURL.absoluteString.lowercased()
        if isLoginWall(finalStr) || isLoginWall(resp.header("Location").lowercased()) {
            return nil
        }
        // 游客也能拿到 web_session 与 HTTP 200 的探索页。必须由站点明确确认登录。
        guard resp.isSuccessful,
              let state = try? extractInitialState(html: resp.text),
              let user = state["user"] as? [String: Any],
              let loggedIn = user["loggedIn"],
              CFGetTypeID(loggedIn as CFTypeRef) == CFBooleanGetTypeID(),
              loggedIn as? Bool == true else { return nil }
        let info = user["userInfo"] as? [String: Any]
        return VideoHttpHelper.optString(info, "nickname")
    }

    public func parse(link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let cleanCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = queryOf(link: link)

        do {
            return try await parseExplore(id: link.id, query: query, link: link, cookie: cleanCookie)
        } catch let err as VideoParseError where err.kind == .unsupported {
            throw err
        } catch {
            return try await parseDiscovery(id: link.id, query: query, link: link, cookie: cleanCookie)
        }
    }

    private func parseExplore(id: String, query: String, link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        guard let url = URL(string: "https://www.xiaohongshu.com/explore/\(id)\(query)") else {
            throw VideoParseError(kind: .unknown, message: "小红书链接无效")
        }
        let resp: HTTPResponse
        do {
            resp = try await httpClient.get(url, headers: exploreHeaders(cookie: cookie))
        } catch {
            throw VideoParseError(kind: .network, message: "请求小红书页面失败：\(error.localizedDescription)")
        }
        if isLoginWall(resp.finalURL.absoluteString.lowercased()) {
            throw VideoParseError(kind: .unsupported, message: "小红书需要登录态（请先到账号页登录小红书）")
        }
        try VideoHttpHelper.requireSuccess(resp, what: "获取小红书笔记")

        let state = try extractInitialState(html: resp.text)
        guard let noteObj = state["note"] as? [String: Any],
              let detailMap = noteObj["noteDetailMap"] as? [String: Any],
              let entry = detailMap[id] as? [String: Any],
              let note = entry["note"] as? [String: Any] else {
            throw VideoParseError(kind: .notFound, message: "未在小红书页面中找到笔记详情（可能需要重新登录或携带 xsec_token）")
        }

        let user = note["user"] as? [String: Any]
        let author = VideoHttpHelper.optString(user, "nickname")
        let authorId = xhsAuthorId(user)
        let avatar = VideoHttpHelper.optString(user, "avatar")
        let title = VideoHttpHelper.optString(note, "title")
        let desc = VideoHttpHelper.optString(note, "desc")
        let tsMs = PlatformHelpers.jsonInt64(note["time"])
        let timestampSeconds = tsMs > 10_000_000_000 ? tsMs / 1000 : tsMs
        let rawImages = imageUrls(note["imageList"] as? [[String: Any]] ?? []) { item in
            let urlDefault = VideoHttpHelper.optString(item, "urlDefault")
            return urlDefault.isEmpty ? VideoHttpHelper.optString(item, "url") : urlDefault
        }

        return try await buildResult(
            note: note,
            title: title,
            desc: desc,
            author: author,
            authorId: authorId,
            avatar: avatar,
            timestampSeconds: timestampSeconds,
            rawImages: rawImages,
            fallbackCovers: rawImages,
            link: link,
            cookie: cookie
        )
    }

    private func parseDiscovery(id: String, query: String, link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        guard let url = URL(string: "https://www.xiaohongshu.com/discovery/item/\(id)\(query)") else {
            throw VideoParseError(kind: .unknown, message: "小红书链接无效")
        }
        let resp: HTTPResponse
        do {
            resp = try await httpClient.get(url, headers: discoveryHeaders(cookie: cookie))
        } catch {
            throw VideoParseError(kind: .network, message: "请求小红书发现页失败：\(error.localizedDescription)")
        }
        if isLoginWall(resp.finalURL.absoluteString.lowercased()) {
            throw VideoParseError(kind: .unsupported, message: "小红书需要登录态（请先到账号页登录小红书）")
        }
        try VideoHttpHelper.requireSuccess(resp, what: "获取小红书发现页")

        let state = try extractInitialState(html: resp.text)
        guard let noteDataWrap = state["noteData"] as? [String: Any],
              let outerData = noteDataWrap["data"] as? [String: Any],
              let note = outerData["noteData"] as? [String: Any] else {
            throw VideoParseError(kind: .notFound, message: "未在小红书发现页中找到笔记数据")
        }

        let user = note["user"] as? [String: Any]
        let author = VideoHttpHelper.optString(user, "nickName").isEmpty
            ? VideoHttpHelper.optString(user, "nickname")
            : VideoHttpHelper.optString(user, "nickName")
        let authorId = xhsAuthorId(user)
        let avatar = VideoHttpHelper.optString(user, "avatar")
        let title = VideoHttpHelper.optString(note, "title")
        let desc = VideoHttpHelper.optString(note, "desc")
        let tsMs = PlatformHelpers.jsonInt64(note["time"])
        let timestampSeconds = tsMs > 10_000_000_000 ? tsMs / 1000 : tsMs

        let rawImages = imageUrls(note["imageList"] as? [[String: Any]] ?? []) { item in
            let u = VideoHttpHelper.optString(item, "url")
            return u.isEmpty ? VideoHttpHelper.optString(item, "urlDefault") : u
        }
        let preload = noteDataWrap["normalNotePreloadData"] as? [String: Any]
        let preloadCovers = imageUrls(preload?["imagesList"] as? [[String: Any]] ?? []) { item in
            let large = VideoHttpHelper.optString(item, "urlSizeLarge")
            return large.isEmpty ? VideoHttpHelper.optString(item, "url") : large
        }

        return try await buildResult(
            note: note,
            title: title,
            desc: desc,
            author: author,
            authorId: authorId,
            avatar: avatar,
            timestampSeconds: timestampSeconds,
            rawImages: rawImages,
            fallbackCovers: preloadCovers.isEmpty ? rawImages : preloadCovers,
            link: link,
            cookie: cookie
        )
    }

    private func buildResult(
        note: [String: Any],
        title: String,
        desc: String,
        author: String,
        authorId: String,
        avatar: String,
        timestampSeconds: Int64,
        rawImages: [String],
        fallbackCovers: [String],
        link: DetectedVideoLink,
        cookie: String
    ) async throws -> VideoParseResult {
        let headers = mediaHeaders(cookie: cookie)
        let base = VideoHttpHelper.fileBase(title: title.isEmpty ? desc : title, platform: platform, id: link.id)
        let coverUrl = fallbackCovers.first ?? ""

        if let videoObj = note["video"] as? [String: Any] {
            let videos = videoStreams(videoObj, base: base, headers: headers)
            guard !videos.isEmpty else {
                throw VideoParseError(kind: .unknown, message: "检测到小红书视频笔记，但未解析出有效视频流地址")
            }
            return VideoHttpHelper.secureMediaUrls(
                VideoParseResult(
                    platform: platform,
                    title: title,
                    text: desc,
                    author: author,
                    authorId: authorId,
                    authorAvatar: avatar,
                    coverUrl: coverUrl,
                    timestampSeconds: timestampSeconds,
                    medias: videos,
                    originalUrl: link.url
                )
            )
        }

        guard !rawImages.isEmpty else {
            throw VideoParseError(kind: .notFound, message: "小红书笔记未包含图片或视频内容")
        }

        let resolved = await resolveImages(rawImages: rawImages, headers: headers)
        let medias = resolved.urls.enumerated().map { idx, u in
            VideoMedia(kind: .image, url: u, fileName: "\(base)_\(idx + 1).jpg", headers: headers)
        }
        let notice = resolved.degradedCount > 0
            ? "有 \(resolved.degradedCount) 张图片无法获取无水印原图，已回退为默认图"
            : nil

        return VideoHttpHelper.secureMediaUrls(
            VideoParseResult(
                platform: platform,
                title: title,
                text: desc,
                author: author,
                authorId: authorId,
                authorAvatar: avatar,
                coverUrl: coverUrl,
                timestampSeconds: timestampSeconds,
                medias: medias,
                originalUrl: link.url,
                notice: notice
            )
        )
    }

    private func videoStreams(_ video: [String: Any], base: String, headers: [String: String]) -> [VideoMedia] {
        guard let media = video["media"] as? [String: Any],
              let stream = media["stream"] as? [String: Any] else { return [] }
        let codecs = [("h265", "H.265"), ("h264", "H.264"), ("av1", "AV1"), ("h266", "H.266")]
        var streams = [(url: String, height: Int, codec: String)]()
        var seen = Set<String>()
        for (key, codec) in codecs {
            for case let item as [String: Any] in stream[key] as? [Any] ?? [] {
                let master = VideoHttpHelper.optString(item, "masterUrl")
                let url = PlatformHelpers.ensureHttps(master.isEmpty ? VideoHttpHelper.optString(item, "master_url") : master)
                guard let parsed = URL(string: url), parsed.scheme == "https", parsed.host != nil,
                      seen.insert(url).inserted else { continue }
                let height = VideoHttpHelper.optInt(item["height"])
                streams.append((url, (144...4320).contains(height) ? height : 0, codec))
            }
        }
        // 稳定排序使同分辨率保持平台的编码偏好。同一编码还可能提供多个码率。
        streams.sort { $0.height > $1.height }
        let heights = Dictionary(grouping: streams, by: \.height)
        var counts: [String: Int] = [:]
        return streams.enumerated().map { index, item in
            let size = item.height > 0 ? "\(item.height)P" : ""
            let shared = (heights[item.height]?.count ?? 0) > 1
            var quality = size.isEmpty ? item.codec : (shared ? "\(size) · \(item.codec)" : size)
            var suffix = (size.isEmpty ? "" : "\(size)_") + item.codec.replacingOccurrences(of: ".", with: "")
            counts[suffix, default: 0] += 1
            if let count = counts[suffix], count > 1 {
                quality += " (\(count))"
                suffix += "_\(count)"
            }
            return VideoMedia(kind: .video, url: item.url, fileName: index == 0 ? "\(base).mp4" : "\(base)_\(suffix).mp4",
                              quality: quality, headers: headers)
        }
    }

    private func resolveImages(rawImages: [String], headers: [String: String]) async -> (urls: [String], degradedCount: Int) {
        await withTaskGroup(of: (Int, String, Bool).self) { group in
            for (idx, raw) in rawImages.enumerated() {
                let candidate = Self.watermarkFreeOrRaw(raw)
                group.addTask { [httpClient] in
                    if candidate == raw {
                        return (idx, raw, false)
                    }
                    guard let url = URL(string: candidate),
                          let resp = try? await httpClient.head(url, headers: headers) else {
                        return (idx, candidate, false)
                    }
                    if resp.statusCode == 404 || resp.statusCode == 410 {
                        return (idx, raw, true)
                    }
                    return (idx, candidate, false)
                }
            }
            var items: [(Int, String, Bool)] = []
            for await item in group { items.append(item) }
            items.sort { $0.0 < $1.0 }
            let urls = items.map { $0.1 }
            let degraded = items.filter { $0.2 }.count
            return (urls, degraded)
        }
    }

    public static func watermarkFreeOrRaw(_ raw: String) -> String {
        let httpsRaw = PlatformHelpers.ensureHttps(raw)
        guard let comps = URLComponents(string: httpsRaw) else { return httpsRaw }
        let segments = comps.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard segments.count > 2 else { return httpsRaw }
        let tail = segments.dropFirst(2).joined(separator: "/")
        let token = tail.split(separator: "!", maxSplits: 1).first.map(String.init) ?? tail
        guard !token.isEmpty else { return httpsRaw }
        return "https://sns-img-bd.xhscdn.com/\(token)"
    }

    private func extractInitialState(html: String) throws -> [String: Any] {
        guard let raw = PlatformHelpers.extractBalancedJson(after: "window.__INITIAL_STATE__", in: html)
                ?? VideoHttpHelper.extractInlineJson(html: html, key: "window.__INITIAL_STATE__", stopAt: "</script>") else {
            throw VideoParseError(kind: .unknown, message: "未在小红书页面中找到 __INITIAL_STATE__")
        }
        var sanitized = raw
        sanitized = sanitized.replacingOccurrences(of: #":\s*undefined\b"#, with: ": null", options: .regularExpression)
        sanitized = sanitized.replacingOccurrences(of: #",\s*undefined\b"#, with: ", null", options: .regularExpression)
        sanitized = sanitized.replacingOccurrences(of: #"\[\s*undefined\b"#, with: "[null", options: .regularExpression)
        guard let data = sanitized.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw VideoParseError(kind: .unknown, message: "小红书 __INITIAL_STATE__ JSON 解析失败")
        }
        return obj
    }

    private func queryOf(link: DetectedVideoLink) -> String {
        guard let comps = URLComponents(string: link.url),
              let q = comps.percentEncodedQuery, !q.isEmpty else {
            return ""
        }
        return "?\(q)"
    }

    private func isLoginWall(_ urlStr: String) -> Bool {
        urlStr.contains("/login") || urlStr.contains("website-login") || urlStr.contains("captcha")
    }

    private func exploreHeaders(cookie: String) -> [String: String] {
        var h: [String: String] = [
            "User-Agent": PlatformHelpers.chromeDesktopUA,
            "Referer": Self.referer,
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
        ]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    private func discoveryHeaders(cookie: String) -> [String: String] {
        var h: [String: String] = [
            "User-Agent": PlatformHelpers.iphoneUA,
            "Referer": Self.referer,
            "Origin": "https://www.xiaohongshu.com",
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "x-requested-with": "XMLHttpRequest",
            "sec-fetch-site": "same-origin",
            "sec-fetch-mode": "cors",
            "sec-fetch-dest": "empty"
        ]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    private func mediaHeaders(cookie: String) -> [String: String] {
        var h: [String: String] = [
            "User-Agent": PlatformHelpers.chromeDesktopUA,
            "Referer": Self.referer
        ]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    private func imageUrls(_ array: [[String: Any]], pick: ([String: Any]) -> String) -> [String] {
        array.compactMap { item in
            let u = pick(item).trimmingCharacters(in: .whitespacesAndNewlines)
            return u.isEmpty ? nil : u
        }
    }

    private func xhsAuthorId(_ user: [String: Any]?) -> String {
        guard let user else { return "" }
        let uid = VideoHttpHelper.optString(user, "userId")
        if !uid.isEmpty { return uid }
        for k in ["redId", "red_id", "redIdStr", "userNum"] {
            let v = VideoHttpHelper.optString(user, k)
            if !v.isEmpty { return v }
        }
        return ""
    }
}
