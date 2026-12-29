// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ ae85eb0 (BilibiliParser.kt)

import CoreFoundation
import Foundation
import YunXCore
import YunXEngine

public final class BilibiliAdapter: VideoPlatformAdapter, @unchecked Sendable {
    public let platform: VideoPlatform = .bilibili
    private let httpClient: HTTPClient

    private static let referer = "https://www.bilibili.com/"

    public init(httpClient: HTTPClient = .shared) {
        self.httpClient = httpClient
    }

    public func validateCookie(_ cookie: String) async throws -> String? {
        let clean = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let url = URL(string: "https://api.bilibili.com/x/web-interface/nav") else {
            return nil
        }
        let resp = try await httpClient.get(url, headers: mediaHeaders(cookie: clean))
        guard resp.isSuccessful, let root = try? resp.jsonObject() else {
            return nil
        }
        guard VideoHttpHelper.optInt(root["code"], default: -1) == 0,
              let data = root["data"] as? [String: Any],
              let isLoginRaw = data["isLogin"],
              CFGetTypeID(isLoginRaw as CFTypeRef) == CFBooleanGetTypeID(),
              (isLoginRaw as? Bool) == true else {
            return nil
        }
        return VideoHttpHelper.optString(data, "uname")
    }

    public func parse(link: DetectedVideoLink, cookie: String) async throws -> VideoParseResult {
        let cleanCookie = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        let headers = mediaHeaders(cookie: cleanCookie)

        let queryParam: String
        if link.id.lowercased().hasPrefix("av") {
            let aid = String(link.id.dropFirst(2))
            queryParam = "aid=\(aid)"
        } else {
            queryParam = "bvid=\(link.id)"
        }
        guard let viewUrl = URL(string: "https://api.bilibili.com/x/web-interface/view?\(queryParam)") else {
            throw VideoParseError(kind: .unknown, message: "哔哩哔哩链接无效")
        }
        let viewJson = try await VideoHttpHelper.getJson(url: viewUrl, headers: headers, what: "获取 B 站视频信息", httpClient: httpClient)
        let code = VideoHttpHelper.optInt(viewJson["code"], default: -1)
        guard code == 0, let data = viewJson["data"] as? [String: Any] else {
            if code == -404 || code == 62002 {
                throw VideoParseError(kind: .notFound, message: "视频不存在或已被删除")
            }
            let msg = VideoHttpHelper.optString(viewJson, "message")
            throw VideoParseError(kind: .unknown, message: msg.isEmpty ? "获取 B 站视频详情失败 (\(code))" : msg)
        }

        let bvid = VideoHttpHelper.optString(data, "bvid").isEmpty ? link.id : VideoHttpHelper.optString(data, "bvid")
        let pages = data["pages"] as? [Any] ?? []
        var parts = [(page: Int, cid: Int64, title: String)]()
        for (index, value) in pages.enumerated() {
            guard let page = value as? [String: Any] else { continue }
            let cid = PlatformHelpers.jsonInt64(page["cid"])
            guard cid > 0 else { continue }
            let number = VideoHttpHelper.optInt(page["page"])
            let name = DownloadPathPolicy.sanitizeName(VideoHttpHelper.optString(page, "part"))
            parts.append((number > 0 ? number : index + 1, cid, String(name.prefix(24))))
        }
        if parts.isEmpty {
            let cid = PlatformHelpers.jsonInt64(data["cid"])
            guard cid > 0 else {
                throw VideoParseError(kind: .unknown, message: "未获取到 B 站视频分 P CID")
            }
            parts.append((1, cid, ""))
        }

        let title = VideoHttpHelper.optString(data, "title")
        let desc = VideoHttpHelper.optString(data, "desc")
        let cover = VideoHttpHelper.optString(data, "pic")
        let pubdate = PlatformHelpers.jsonInt64(data["pubdate"])
        let owner = data["owner"] as? [String: Any]
        let author = VideoHttpHelper.optString(owner, "name")
        let authorId = VideoHttpHelper.optString(owner, "mid")
        let avatar = VideoHttpHelper.optString(owner, "face")
        let base = VideoHttpHelper.fileBase(title: title, platform: platform, id: bvid)

        var medias: [VideoMedia] = []
        var failed: [String] = []
        var firstError: Error?
        for part in parts {
            try Task.checkCancellation()
            let suffix = part.title.isEmpty ? "" : "_\(part.title)"
            let label = parts.count > 1 ? "P\(part.page)\(suffix)" : ""
            let fileBase = label.isEmpty ? base : "\(base)_\(label)"
            do {
                if !cleanCookie.isEmpty, let dash = await tryFetchDash(
                    bvid: bvid, cid: part.cid, fileBase: fileBase, partLabel: label, headers: headers
                ) {
                    medias.append(dash)
                } else {
                    try Task.checkCancellation()
                    medias.append(try await fetchProgressive(
                        bvid: bvid, cid: part.cid, fileBase: fileBase, partLabel: label, headers: headers
                    ))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if firstError == nil { firstError = error }
                failed.append("P\(part.page)")
            }
        }
        try Task.checkCancellation()
        if medias.isEmpty, let firstError { throw firstError }
        let skipped = failed.prefix(10).joined(separator: "、") + (failed.count > 10 ? " 等 \(failed.count) P" : "")
        let notice = failed.isEmpty ? nil : "\(skipped) 解析失败，已列出其余 \(medias.count) P。"

        return VideoHttpHelper.secureMediaUrls(
            VideoParseResult(
                platform: platform,
                title: title,
                text: desc,
                author: author,
                authorId: authorId,
                authorAvatar: avatar,
                coverUrl: cover,
                timestampSeconds: pubdate,
                medias: medias,
                originalUrl: "https://www.bilibili.com/video/\(bvid)",
                notice: notice
            )
        )
    }

    private func tryFetchDash(bvid: String, cid: Int64, fileBase: String, partLabel: String, headers: [String: String]) async -> VideoMedia? {
        guard let url = URL(string: "https://api.bilibili.com/x/player/playurl?bvid=\(bvid)&cid=\(cid)&qn=120&fnval=4048&fnver=0&fourk=1") else {
            return nil
        }
        guard let json = try? await VideoHttpHelper.getJson(url: url, headers: headers, what: "获取 B 站 DASH 流", httpClient: httpClient),
              VideoHttpHelper.optInt(json["code"], default: -1) == 0,
              let data = json["data"] as? [String: Any],
              let dash = data["dash"] as? [String: Any] else {
            return nil
        }
        let videos = dash["video"] as? [[String: Any]] ?? []
        let audios = dash["audio"] as? [[String: Any]] ?? []
        guard let bestVideo = videos.max(by: { PlatformHelpers.jsonInt($0["id"]) < PlatformHelpers.jsonInt($1["id"]) }),
              let bestAudio = audios.max(by: { PlatformHelpers.jsonInt($0["id"]) < PlatformHelpers.jsonInt($1["id"]) }) else {
            return nil
        }
        let vUrl = VideoHttpHelper.optString(bestVideo, "baseUrl").isEmpty ? VideoHttpHelper.optString(bestVideo, "base_url") : VideoHttpHelper.optString(bestVideo, "baseUrl")
        let aUrl = VideoHttpHelper.optString(bestAudio, "baseUrl").isEmpty ? VideoHttpHelper.optString(bestAudio, "base_url") : VideoHttpHelper.optString(bestAudio, "baseUrl")
        guard !vUrl.isEmpty && !aUrl.isEmpty else { return nil }

        let qn = VideoHttpHelper.optInt(bestVideo["id"], default: PlatformHelpers.jsonInt(data["quality"]))
        let label = qualityName(qn)
        return VideoMedia(
            kind: .video,
            url: vUrl,
            fileName: "\(fileBase).mp4",
            quality: "DASH \(label)",
            partLabel: partLabel,
            headers: headers,
            audioUrl: aUrl,
            audioHeaders: headers
        )
    }

    private func fetchProgressive(bvid: String, cid: Int64, fileBase: String, partLabel: String, headers: [String: String]) async throws -> VideoMedia {
        guard let url = URL(string: "https://api.bilibili.com/x/player/playurl?bvid=\(bvid)&cid=\(cid)&qn=80&fnval=1&fnver=0&fourk=1&platform=html5&high_quality=1") else {
            throw VideoParseError(kind: .unknown, message: "B 站播放地址构造失败")
        }
        let json = try await VideoHttpHelper.getJson(url: url, headers: headers, what: "获取 B 站播放地址", httpClient: httpClient)
        guard VideoHttpHelper.optInt(json["code"], default: -1) == 0,
              let data = json["data"] as? [String: Any] else {
            let msg = VideoHttpHelper.optString(json, "message")
            throw VideoParseError(kind: .unknown, message: msg.isEmpty ? "获取 B 站播放流失败" : msg)
        }
        let durl = data["durl"] as? [[String: Any]] ?? []
        let playUrl = VideoHttpHelper.optString(durl.first, "url")
        guard !playUrl.isEmpty else {
            throw VideoParseError(kind: .unknown, message: "B 站未返回直链播放地址")
        }
        let size = PlatformHelpers.jsonInt64(durl.first?["size"])
        let qn = PlatformHelpers.jsonInt(data["quality"])
        return VideoMedia(
            kind: .video,
            url: playUrl,
            fileName: "\(fileBase).mp4",
            size: size,
            quality: qualityName(qn),
            partLabel: partLabel,
            headers: headers
        )
    }

    private func mediaHeaders(cookie: String) -> [String: String] {
        var h: [String: String] = [
            "User-Agent": PlatformHelpers.chromeDesktopUA,
            "Referer": Self.referer
        ]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    private func qualityName(_ qn: Int) -> String {
        switch qn {
        case 120: return "4K"
        case 116: return "1080P60"
        case 112: return "1080P+"
        case 80: return "1080P"
        case 74: return "720P60"
        case 64: return "720P"
        case 32: return "480P"
        case 16: return "360P"
        case 6, 7: return "240P"
        default: return qn > 0 ? "\(qn)" : "默认"
        }
    }
}
