// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (HistoryEntity.kt / HistoryBookmark.kt)

import Foundation

public struct ResolveHistoryRecord: Identifiable, Equatable, Sendable {
    public enum Source: String, CaseIterable, Sendable {
        case drive = "DRIVE", video = "VIDEO", github = "GITHUB"

        public var title: String {
            switch self {
            case .drive: "网盘"
            case .video: "视频与图集"
            case .github: "GitHub"
            }
        }
    }

    public static let limit = 200
    public let id: String
    public let source: Source
    public let platform: String
    public let link: String
    public let pwd: String
    public let title: String
    public let author: String
    public let detail: String
    public let lastResolvedAt: Int64

    public var date: Date { Date(timeIntervalSince1970: Double(lastResolvedAt) / 1000) }
    public var platformName: String {
        SharePlatform(rawValue: platform)?.displayName ?? VideoPlatform.from(name: platform)?.displayName ?? platform
    }

    public func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty || [title, author, platform, platformName, link].contains { $0.localizedCaseInsensitiveContains(q) }
    }

    // 同一资源在历史和收藏之间共用标识。旧收藏可能没有平台字段，直接从链接判断。
    public static func resourceID(for link: String) -> String? {
        resource(for: link)?.id
    }

    private static func resource(for link: String) -> (id: String, source: Source, platform: String)? {
        let source: Source, platform: String, key: String
        if let video = VideoLinkParser.parse(link) {
            // 微信媒体直链包含短期签名，不能作为可重开的作品页保存。
            if video.platform == .wechatMP && video.kind != "article" { return nil }
            source = .video
            platform = video.platform.rawValue
            key = video.id.isEmpty ? video.url : "\(video.kind):\(video.id)"
        } else if let github = GitHubLinkParser.parse(link) {
            source = .github
            platform = SharePlatform.github.rawValue
            switch github {
            case .repository(let owner, let repo, _):
                key = "repo:\(owner.lowercased())/\(repo.lowercased())"
            case .account(let owner):
                key = "account:\(owner.lowercased())"
            case .directFile(let url, _):
                guard let components = URLComponents(string: url) else { return nil }
                let parts = components.percentEncodedPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count >= 4 else { return nil }
                let repo = "\(parts[0].lowercased())/\(parts[1].lowercased())"
                let rawHost = components.host?.lowercased() == "raw.githubusercontent.com"
                let raw = rawHost || parts[2].lowercased() == "raw"
                let path = parts.dropFirst(rawHost ? 2 : (raw ? 3 : 4)).joined(separator: "/")
                key = "\(raw ? "raw" : "release"):\(repo)/\(path)"
            }
        } else if let drive = ShareLinkParser.parse(link) {
            source = .drive
            platform = drive.platform.rawValue
            key = drive.shareId
        } else {
            return nil
        }
        return (HashAndCipher.sha256Hex("\(source.rawValue)\0\(platform)\0\(key)"), source, platform)
    }

    /// 仅保留可重开的分享页、作品页或 GitHub 资源，不保存原始文案、媒体直链、请求头或会话。
    public static func make(
        link: String, pwd: String = "", title: String = "", author: String = "", detail: String = "",
        at time: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> Self? {
        guard let url = RegexHelp.extractFirstURL(from: link, trailing: CharacterSet(charactersIn: "。，,；;)]}\"'、！？…")),
              var parts = URLComponents(string: url), parts.host != nil else { return nil }
        parts.user = nil
        parts.password = nil
        // 微信转发链接可能附带阅读者参数、临时凭据与追踪字段，只存重开文章所需的参数。
        if parts.host?.lowercased() == "mp.weixin.qq.com", let video = VideoLinkParser.parse(url) {
            guard video.kind == "article" else { return nil }
            let keys = ["__biz", "mid", "idx", "sn", "chksm"]
            let articleQuery = parts.queryItems?.filter { keys.contains($0.name.lowercased()) } ?? []
            parts.queryItems = parts.path == "/s" && !articleQuery.isEmpty ? articleQuery : nil
            parts.fragment = nil
        }
        let privateKeys = ["token", "access_token", "authorization", "cookie", "stoken", "bduss", "sign", "signature"]
        if let query = parts.queryItems, query.contains(where: { privateKeys.contains($0.name.lowercased()) }) {
            let filtered = query.filter { !privateKeys.contains($0.name.lowercased()) }
            parts.queryItems = filtered.isEmpty ? nil : filtered
        }
        guard let clean = parts.string, let resource = resource(for: clean) else { return nil }
        return Self(id: resource.id, source: resource.source, platform: resource.platform, link: clean,
                    pwd: resource.source == .drive ? pwd : "", title: String(title.prefix(500)),
                    author: String(author.prefix(200)), detail: detail, lastResolvedAt: time)
    }

    public static func video(_ result: VideoParseResult, fallback: DetectedVideoLink) -> Self? {
        let original = VideoLinkParser.parse(result.originalUrl)
        let link = original?.platform == result.platform ? (original?.url ?? fallback.url) : fallback.url
        let name = result.author.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "@")))
        let uid = result.authorId.trimmingCharacters(in: .whitespacesAndNewlines)
        let author = [name, uid.isEmpty ? "" : "@\(uid)"].filter { !$0.isEmpty }.joined(separator: " ")
        let kinds: [(VideoMediaKind, String)] = [(.video, "个视频"), (.image, "张图片"), (.audio, "个音频")]
        let detail = result.hasQualityOptions ? "1 个视频 · \(result.medias.count) 种画质" : kinds.compactMap { kind, label -> String? in
            let count = result.medias.filter { $0.kind == kind }.count
            return count > 0 ? "\(count) \(label)" : nil
        }.joined(separator: " · ")
        return make(link: link, title: result.title, author: author, detail: detail.isEmpty ? "解析完成" : detail)
    }
}
