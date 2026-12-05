// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (PixivParser.kt)

import Foundation
import YunXCore
import YunXEngine

public final class PixivAdapter: VideoPlatformAdapter, @unchecked Sendable {
    public let platform: VideoPlatform = .pixiv
    private let httpClient: HTTPClient

    private static let referer = "https://www.pixiv.net/"

    public init(httpClient: HTTPClient = .shared) {
        self.httpClient = httpClient
    }

    public func validateCookie(_ cookie: String) async throws -> String? {
        let normalized = VideoHttpHelper.normalizePastedCookie(cookie)
        guard !normalized.isEmpty, let url = URL(string: "https://www.pixiv.net/dashboard/works") else {
            return nil
        }
        let headers: [String: String] = [
            "User-Agent": PlatformHelpers.chromeDesktopUA,
            "Referer": Self.referer,
            "Cookie": normalized
        ]
        do {
            let resp = try await httpClient.get(url, headers: headers, allowRedirects: false)
            if (300...399).contains(resp.statusCode) {
                let loc = resp.header("Location").lowercased()
                if loc.contains("return_to=") || loc.contains("/login") || loc.contains("accounts.pixiv.net") {
                    return nil
                }
            }
            if (200...299).contains(resp.statusCode) {
                return ""
            }
            return nil
        } catch {
            // 网络不可达时不锁定用户保存配置（与上游行为一致）
            return ""
        }
    }

    public func parse(link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let normalizedCookie = VideoHttpHelper.normalizePastedCookie(cookie)
        let headers = mediaHeaders(cookie: normalizedCookie)
        var apiHeaders = headers
        apiHeaders["Accept"] = "application/json"

        guard let infoUrl = URL(string: "https://www.pixiv.net/ajax/illust/\(link.id)") else {
            throw VideoParseError(kind: .unknown, message: "Pixiv 链接无效")
        }
        let infoResp: HTTPResponse
        do {
            infoResp = try await httpClient.get(infoUrl, headers: apiHeaders)
        } catch {
            throw VideoParseError(kind: .network, message: "请求 Pixiv 作品详情失败：\(error.localizedDescription)")
        }

        if let json = try? infoResp.jsonObject() {
            if PlatformHelpers.jsonBool(json["error"]) {
                let msg = VideoHttpHelper.optString(json, "message")
                let lower = msg.lowercased()
                if lower.contains("not found") || infoResp.statusCode == 404 {
                    throw VideoParseError(kind: .notFound, message: msg.isEmpty ? "Pixiv 作品不存在或已删除" : msg)
                }
                if lower.contains("login") || lower.contains("session") || normalizedCookie.isEmpty {
                    throw VideoParseError(kind: .unsupported, message: "该作品需要登录后查看（请在账号页手动填入 Pixiv Cookie）")
                }
                throw VideoParseError(kind: .blocked, message: msg.isEmpty ? "Pixiv 拒绝访问" : msg)
            }

            try VideoHttpHelper.requireSuccess(infoResp, what: "获取 Pixiv 详情")
            guard let body = json["body"] as? [String: Any] else {
                throw VideoParseError(kind: .unknown, message: "Pixiv 详情响应缺少 body")
            }

            let illustType = PlatformHelpers.jsonInt(body["illustType"])
            if illustType == 2 {
                throw VideoParseError(kind: .unsupported, message: "暂不支持 Pixiv 动图（Ugoira）作品")
            }

            let title = VideoHttpHelper.optString(body, "illustTitle").isEmpty
                ? VideoHttpHelper.optString(body, "title")
                : VideoHttpHelper.optString(body, "illustTitle")
            let desc = cleanDescription(VideoHttpHelper.optString(body, "description"))
            let author = VideoHttpHelper.optString(body, "userName")
            let authorId = VideoHttpHelper.optString(body, "userId")
            let timestamp = VideoHttpHelper.parseFlexibleDate(VideoHttpHelper.optString(body, "createDate"))
            let urlsObj = body["urls"] as? [String: Any]
            let coverUrl = VideoHttpHelper.optString(urlsObj, "regular").isEmpty
                ? VideoHttpHelper.optString(urlsObj, "small")
                : VideoHttpHelper.optString(urlsObj, "regular")

            var imageUrls: [String] = []
            if let pagesUrl = URL(string: "https://www.pixiv.net/ajax/illust/\(link.id)/pages"),
               let pagesJson = try? await VideoHttpHelper.getJson(url: pagesUrl, headers: apiHeaders, what: "获取 Pixiv 分页原图", httpClient: httpClient),
               let pages = pagesJson["body"] as? [[String: Any]] {
                for page in pages {
                    let pUrls = page["urls"] as? [String: Any]
                    let orig = VideoHttpHelper.optString(pUrls, "original")
                    if !orig.isEmpty { imageUrls.append(orig) }
                }
            }
            if imageUrls.isEmpty {
                let singleOrig = VideoHttpHelper.optString(urlsObj, "original")
                if !singleOrig.isEmpty { imageUrls.append(singleOrig) }
            }
            guard !imageUrls.isEmpty else {
                throw VideoParseError(kind: .unknown, message: "未获取到 Pixiv 作品原图链接")
            }

            let base = VideoHttpHelper.fileBase(title: title, platform: platform, id: link.id)
            let medias = imageUrls.enumerated().map { idx, rawUrl -> VideoMedia in
                let ext = (URL(string: rawUrl)?.pathExtension).flatMap { $0.isEmpty ? nil : $0 } ?? "jpg"
                let fileName = imageUrls.count == 1 ? "\(base).\(ext)" : "\(base)_\(idx + 1).\(ext)"
                return VideoMedia(kind: .image, url: rawUrl, fileName: fileName, headers: headers)
            }

            return VideoHttpHelper.secureMediaUrls(
                VideoParseResult(
                    platform: platform,
                    title: title,
                    text: desc,
                    author: author,
                    authorId: authorId,
                    coverUrl: coverUrl,
                    timestampSeconds: timestamp,
                    medias: medias,
                    originalUrl: link.url
                )
            )
        } else {
            try VideoHttpHelper.requireSuccess(infoResp, what: "获取 Pixiv 详情")
            throw VideoParseError(kind: .unknown, message: "Pixiv 响应格式异常")
        }
    }

    private func mediaHeaders(cookie: String) -> [String: String] {
        var h: [String: String] = [
            "User-Agent": PlatformHelpers.chromeDesktopUA,
            "Referer": Self.referer
        ]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    private func cleanDescription(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
