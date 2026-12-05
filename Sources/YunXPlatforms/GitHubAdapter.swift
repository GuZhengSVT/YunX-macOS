// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (GitHubApi.kt / GitHubResponseCache.kt / GitHubCommitDateCache.kt)

import Foundation
import YunXCore
import YunXEngine

public struct GitHubSessionContext: Sendable {
    public let owner: String
    public let repo: String
    public let defaultBranch: String
    public let isAccountRoot: Bool
    public let repoInfo: GitHubRepo?
    public let readmeMarkdown: String

    public init(
        owner: String,
        repo: String = "",
        defaultBranch: String = "main",
        isAccountRoot: Bool = false,
        repoInfo: GitHubRepo? = nil,
        readmeMarkdown: String = ""
    ) {
        self.owner = owner
        self.repo = repo
        self.defaultBranch = defaultBranch
        self.isAccountRoot = isAccountRoot
        self.repoInfo = repoInfo
        self.readmeMarkdown = readmeMarkdown
    }
}

public enum GitHubTokenValidation: Equatable, Sendable {
    case valid(login: String)
    case invalid
    case unknown(String)
}

/// GitHub 浏览与加速镜像下载适配器
public final class GitHubAdapter: @unchecked Sendable {
    private struct CacheEntry {
        let data: Data
        let fetchedAt: Date
        let isFailure: Bool
    }

    private let httpClient: HTTPClient
    private let accountStore: AccountStore
    private let settings: SettingsStore

    private let responseCache = LockedBox<[String: CacheEntry]>([:])
    private let commitDateCache = LockedBox<[String: (date: String, fetchedAt: Date, isFailure: Bool)]>([:])
    private let clearedUnauthorized = LockedBox(false)

    public init(httpClient: HTTPClient = .shared, accountStore: AccountStore, settings: SettingsStore) {
        self.httpClient = httpClient
        self.accountStore = accountStore
        self.settings = settings
    }

    public func invalidateCaches(prefix: String? = nil) {
        responseCache.withLock { map in
            if let prefix {
                for k in map.keys where k.hasPrefix(prefix) { map.removeValue(forKey: k) }
            } else {
                map.removeAll()
            }
        }
        commitDateCache.withLock { map in
            if let prefix {
                for k in map.keys where k.hasPrefix(prefix) { map.removeValue(forKey: k) }
            } else {
                map.removeAll()
            }
        }
    }

    public func validateToken(_ token: String) async -> GitHubTokenValidation {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .invalid }
        guard let url = URL(string: "https://api.github.com/user") else { return .invalid }
        do {
            let resp = try await httpClient.get(url, headers: [
                "User-Agent": "YunX",
                "Accept": "application/vnd.github+json",
                "Authorization": "Bearer \(trimmed)"
            ])
            if resp.statusCode == 401 { return .invalid }
            if resp.isSuccessful, let obj = try? resp.jsonObject(), let login = obj["login"] as? String {
                return .valid(login: login)
            }
            return .unknown("HTTP \(resp.statusCode)")
        } catch {
            return .unknown(error.localizedDescription)
        }
    }

    // MARK: - Share-style Navigation

    public func openRepository(owner: String, repo: String) async throws -> (ShareSession, GitHubSessionContext) {
        async let repoFetch = fetchRepo(owner: owner, repo: repo)
        async let readmeFetch = fetchReadme(owner: owner, repo: repo)
        let repoModel = try await repoFetch
        let rawReadme = (try? await readmeFetch) ?? ""
        let processedReadme = preprocessReadme(rawReadme, owner: repoModel.owner, repo: repoModel.name, branch: repoModel.defaultBranch)

        let ctx = GitHubSessionContext(
            owner: repoModel.owner,
            repo: repoModel.name,
            defaultBranch: repoModel.defaultBranch,
            isAccountRoot: false,
            repoInfo: repoModel,
            readmeMarkdown: processedReadme
        )
        let session = ShareSession(
            platform: .github,
            shareId: "\(repoModel.owner)/\(repoModel.name)",
            stoken: repoModel.defaultBranch,
            title: repoModel.fullName,
            isGuest: accountStore.githubToken() == nil,
            extras: [
                "owner": repoModel.owner,
                "repo": repoModel.name,
                "branch": repoModel.defaultBranch,
                "parent": repoModel.parentFullName ?? "",
                "readme": processedReadme
            ]
        )
        return (session, ctx)
    }

    public func openAccount(owner: String) async throws -> ShareSession {
        ShareSession(
            platform: .github,
            shareId: owner,
            stoken: "",
            title: "@\(owner)",
            isGuest: accountStore.githubToken() == nil,
            extras: ["owner": owner, "isAccount": "1"]
        )
    }

    public func listFiles(session: ShareSession, dirId: String) async throws -> [ShareFile] {
        let owner = session.extras["owner"] ?? ""
        let repo = session.extras["repo"] ?? ""
        let branch = session.extras["branch"] ?? session.stoken

        if dirId == "github:root" {
            if session.extras["isAccount"] == "1" {
                return try await listAccountRepos(owner: owner, page: 1)
            }
            return [
                ShareFile(fid: "github:code:\(branch)", fname: "Code (\(branch))", isdir: true, pdirFid: "github:root"),
                ShareFile(fid: "github:releases", fname: "Releases", isdir: true, pdirFid: "github:root")
            ]
        }

        if dirId == "github:account_root" {
            return try await listAccountRepos(owner: owner, page: 1)
        }

        if dirId.hasPrefix("github:more_acct:") {
            let page = Int(dirId.dropFirst("github:more_acct:".count)) ?? 2
            return try await listAccountRepos(owner: owner, page: page)
        }

        if dirId.hasPrefix("github:code:") {
            let sha = String(dirId.dropFirst("github:code:".count))
            let entries = try await fetchTree(owner: owner, repo: repo, sha: sha)
            var out = [ShareFile]()
            if sha == branch {
                let zipURL = "https://codeload.github.com/\(owner)/\(repo)/zip/refs/heads/\(branch)"
                out.append(ShareFile(
                    fid: "github:zip",
                    fname: "\(repo)-\(branch).zip",
                    fsize: 0,
                    isdir: false,
                    pdirFid: dirId,
                    fidToken: zipURL
                ))
            }
            let sorted = entries.sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            for e in sorted {
                if e.isDirectory {
                    out.append(ShareFile(fid: "github:code:\(e.sha)", fname: e.name, isdir: true, pdirFid: dirId, fidToken: e.path))
                } else {
                    let rawUrl = "https://raw.githubusercontent.com/\(owner)/\(repo)/\(branch)/\(encodePathSegments(e.path))"
                    out.append(ShareFile(fid: "github:file:\(e.path)", fname: e.name, fsize: e.size, isdir: false, pdirFid: dirId, fidToken: rawUrl))
                }
            }
            return out
        }

        if dirId == "github:releases" {
            return try await listReleases(owner: owner, repo: repo, page: 1)
        }

        if dirId.hasPrefix("github:more_rel:") {
            let page = Int(dirId.dropFirst("github:more_rel:".count)) ?? 2
            return try await listReleases(owner: owner, repo: repo, page: page)
        }

        if dirId.hasPrefix("github:release:") {
            let tag = String(dirId.dropFirst("github:release:".count))
            let releases = try await fetchReleasesRaw(owner: owner, repo: repo, page: 1)
            guard let rel = releases.first(where: { $0.tagName == tag }) else { return [] }
            return rel.assets.map { asset in
                ShareFile(
                    fid: "github:asset:\(asset.downloadUrl)",
                    fname: asset.name,
                    fsize: asset.size,
                    isdir: false,
                    pdirFid: dirId,
                    fidToken: asset.downloadUrl
                )
            }
        }

        return []
    }

    public func downloadLink(for file: ShareFile, useMirror: Bool = true) -> (primary: DownloadLink, fallbackUrl: String) {
        let rawUrl = file.fidToken.isEmpty ? file.fid.replacingOccurrences(of: "github:asset:", with: "") : file.fidToken
        let mirrorPrefix = settings.effectiveGitHubMirrorPrefix
        let primaryUrl = useMirror ? (mirrorPrefix + rawUrl) : rawUrl
        return (
            DownloadLink(
                fid: file.fid,
                filename: file.fname,
                downloadUrl: primaryUrl,
                size: file.fsize,
                headers: ["User-Agent": "YunX"]
            ),
            rawUrl
        )
    }

    // MARK: - API Fetching & Caching

    public func fetchRepo(owner: String, repo: String) async throws -> GitHubRepo {
        let urlStr = "https://api.github.com/repos/\(owner)/\(repo)"
        let data = try await apiGet(urlStr: urlStr)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw YunXError.server(code: "GITHUB", message: "仓库信息解析失败")
        }
        let ownerObj = obj["owner"] as? [String: Any]
        let parentObj = obj["parent"] as? [String: Any]
        return GitHubRepo(
            owner: (ownerObj?["login"] as? String) ?? owner,
            name: (obj["name"] as? String) ?? repo,
            fullName: (obj["full_name"] as? String) ?? "\(owner)/\(repo)",
            description: (obj["description"] as? String) ?? "",
            defaultBranch: (obj["default_branch"] as? String) ?? "main",
            stars: PlatformHelpers.jsonInt(obj["stargazers_count"]),
            forks: PlatformHelpers.jsonInt(obj["forks_count"]),
            isPrivate: PlatformHelpers.jsonBool(obj["private"]),
            language: (obj["language"] as? String) ?? "",
            isFork: PlatformHelpers.jsonBool(obj["fork"]),
            parentFullName: parentObj?["full_name"] as? String
        )
    }

    private func fetchTree(owner: String, repo: String, sha: String) async throws -> [GitHubTreeEntry] {
        let urlStr = "https://api.github.com/repos/\(owner)/\(repo)/git/trees/\(sha)"
        let data = try await apiGet(urlStr: urlStr)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = obj["tree"] as? [[String: Any]] else {
            return []
        }
        return arr.map { item in
            let path = item["path"] as? String ?? ""
            let name = (path as NSString).lastPathComponent
            return GitHubTreeEntry(
                path: path,
                name: name.isEmpty ? path : name,
                type: item["type"] as? String ?? "blob",
                sha: item["sha"] as? String ?? "",
                size: PlatformHelpers.jsonInt64(item["size"])
            )
        }
    }

    private func fetchReleasesRaw(owner: String, repo: String, page: Int) async throws -> [GitHubRelease] {
        let urlStr = "https://api.github.com/repos/\(owner)/\(repo)/releases?per_page=100&page=\(page)"
        let data = try await apiGet(urlStr: urlStr)
        guard let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return arr.compactMap { obj in
            let tag = obj["tag_name"] as? String ?? ""
            guard !tag.isEmpty else { return nil }
            let rawAssets = (obj["assets"] as? [[String: Any]]) ?? []
            let assets = rawAssets.map { a in
                GitHubAsset(
                    name: a["name"] as? String ?? "",
                    size: PlatformHelpers.jsonInt64(a["size"]),
                    downloadUrl: a["browser_download_url"] as? String ?? "",
                    digest: a["digest"] as? String ?? ""
                )
            }
            return GitHubRelease(
                tagName: tag,
                name: (obj["name"] as? String) ?? tag,
                publishedAt: (obj["published_at"] as? String) ?? "",
                isPrerelease: PlatformHelpers.jsonBool(obj["prerelease"]),
                isDraft: PlatformHelpers.jsonBool(obj["draft"]),
                body: (obj["body"] as? String) ?? "",
                htmlUrl: (obj["html_url"] as? String) ?? "",
                assets: assets
            )
        }
    }

    private func listReleases(owner: String, repo: String, page: Int) async throws -> [ShareFile] {
        let list = try await fetchReleasesRaw(owner: owner, repo: repo, page: page)
        var seen = Set<String>()
        var files = [ShareFile]()
        var foundLatest = false
        for rel in list where !rel.tagName.isEmpty && !seen.contains(rel.tagName) {
            seen.insert(rel.tagName)
            var badge = ""
            if rel.isDraft {
                badge = " [Draft]"
            } else if rel.isPrerelease {
                badge = " [Pre-release]"
            } else if !foundLatest {
                foundLatest = true
                badge = " [Latest]"
            }
            files.append(ShareFile(
                fid: "github:release:\(rel.tagName)",
                fname: "\(rel.tagName)\(badge)",
                isdir: true,
                pdirFid: "github:releases",
                modifyTime: rel.publishedAt
            ))
        }
        if list.count >= 100 {
            files.append(ShareFile(fid: "github:more_rel:\(page + 1)", fname: "加载更多…", isdir: true, pdirFid: "github:releases"))
        }
        return files
    }

    private func listAccountRepos(owner: String, page: Int) async throws -> [ShareFile] {
        let userData = try? await apiGet(urlStr: "https://api.github.com/users/\(owner)")
        let userType = (userData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["type"] as? String) ?? ""
        let endpoint = userType.caseInsensitiveCompare("Organization") == .orderedSame
            ? "https://api.github.com/orgs/\(owner)/repos?per_page=100&sort=updated&page=\(page)"
            : "https://api.github.com/users/\(owner)/repos?per_page=100&sort=updated&page=\(page)"
        let data = try await apiGet(urlStr: endpoint)
        guard let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var files = arr.compactMap { r -> ShareFile? in
            let full = r["full_name"] as? String ?? ""
            guard !full.isEmpty else { return nil }
            let lang = (r["language"] as? String) ?? ""
            let stars = PlatformHelpers.jsonInt(r["stargazers_count"])
            let desc = [lang, stars > 0 ? "★\(stars)" : ""].filter { !$0.isEmpty }.joined(separator: " · ")
            return ShareFile(
                fid: "github:open_repo:\(full)",
                fname: full,
                fsize: PlatformHelpers.jsonInt64(r["size"]) * 1024,
                isdir: true,
                pdirFid: "github:account_root",
                fidToken: full,
                modifyTime: desc
            )
        }
        if arr.count >= 100 {
            files.append(ShareFile(fid: "github:more_acct:\(page + 1)", fname: "加载更多…", isdir: true, pdirFid: "github:account_root"))
        }
        return files
    }

    private func fetchReadme(owner: String, repo: String) async throws -> String {
        let urlStr = "https://api.github.com/repos/\(owner)/\(repo)/readme"
        do {
            let data = try await apiGet(urlStr: urlStr, accept: "application/vnd.github.raw")
            let clipped = data.prefix(128 * 1024)
            return String(data: clipped, encoding: .utf8) ?? ""
        } catch {
            return ""
        }
    }

    private func apiGet(urlStr: String, accept: String = "application/vnd.github+json") async throws -> Data {
        let token = accountStore.githubToken()
        let cacheKey = "\(urlStr)|\(accept)|\(token.map { HashAndCipher.sha256Hex($0).prefix(8) } ?? "anon")"
        if let cached = responseCache.withLock({ map -> CacheEntry? in
            guard let e = map[cacheKey] else { return nil }
            let ttl: TimeInterval = e.isFailure ? 60 : 600
            if Date().timeIntervalSince(e.fetchedAt) < ttl { return e }
            return nil
        }) {
            if cached.isFailure {
                throw YunXError.server(code: "GITHUB_CACHED", message: "GitHub 请求失败（缓存）")
            }
            return cached.data
        }

        guard let url = URL(string: urlStr) else {
            throw YunXError.invalidArgument("无效 GitHub 地址")
        }
        var headers: [String: String] = [
            "User-Agent": "YunX",
            "Accept": accept
        ]
        if let token, !token.isEmpty {
            headers["Authorization"] = "Bearer \(token)"
        }
        let resp = try await httpClient.get(url, headers: headers)
        if resp.statusCode == 401 && token != nil {
            // 失效 Token 会导致公开仓库也 401：清除 Token 并清缓存恢复匿名访问
            let firstClear = clearedUnauthorized.withLock { c -> Bool in
                if c { return false }
                c = true
                return true
            }
            if firstClear {
                try? accountStore.setGitHubToken(nil)
                invalidateCaches()
            }
            headers.removeValue(forKey: "Authorization")
            let retry = try await httpClient.get(url, headers: headers)
            guard retry.isSuccessful else {
                throw YunXError.server(code: "HTTP \(retry.statusCode)", message: "GitHub 请求失败")
            }
            storeCache(key: cacheKey, data: retry.data, isFailure: false)
            return retry.data
        }
        guard resp.isSuccessful else {
            storeCache(key: cacheKey, data: Data(), isFailure: true)
            if resp.statusCode == 403 || resp.statusCode == 429 {
                throw YunXError.server(code: "HTTP \(resp.statusCode)", message: "GitHub 接口触发频率限制，可在设置中配置 Token")
            }
            throw YunXError.server(code: "HTTP \(resp.statusCode)", message: "GitHub 请求失败 (HTTP \(resp.statusCode))")
        }
        storeCache(key: cacheKey, data: resp.data, isFailure: false)
        return resp.data
    }

    private func storeCache(key: String, data: Data, isFailure: Bool) {
        responseCache.withLock { map in
            if map.count >= 256 {
                if let oldest = map.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key {
                    map.removeValue(forKey: oldest)
                }
            }
            map[key] = CacheEntry(data: data, fetchedAt: Date(), isFailure: isFailure)
        }
    }

    public func preprocessReadme(_ markdown: String, owner: String, repo: String, branch: String) -> String {
        guard !markdown.isEmpty else { return "" }
        var out = markdown
        // 重写相对图片 -> raw.githubusercontent.com
        let imgPattern = #"!\[([^\]]*)\]\((?!https?://|#|mailto:)([^)]+)\)"#
        if let regex = try? NSRegularExpression(pattern: imgPattern) {
            let matches = regex.matches(in: out, range: NSRange(out.startIndex..., in: out))
            for m in matches.reversed() {
                if let r = Range(m.range, in: out),
                   let r1 = Range(m.range(at: 1), in: out),
                   let r2 = Range(m.range(at: 2), in: out) {
                    let alt = String(out[r1])
                    let rel = String(out[r2]).trimmingCharacters(in: CharacterSet(charactersIn: "./"))
                    let abs = "https://raw.githubusercontent.com/\(owner)/\(repo)/\(branch)/\(encodePathSegments(rel))"
                    out.replaceSubrange(r, with: "![\(alt)](\(abs))")
                }
            }
        }
        // 重写相对链接 -> github.com/.../blob/...
        let linkPattern = #"(?<!\!)\[([^\]]+)\]\((?!https?://|#|mailto:)([^)]+)\)"#
        if let regex = try? NSRegularExpression(pattern: linkPattern) {
            let matches = regex.matches(in: out, range: NSRange(out.startIndex..., in: out))
            for m in matches.reversed() {
                if let r = Range(m.range, in: out),
                   let r1 = Range(m.range(at: 1), in: out),
                   let r2 = Range(m.range(at: 2), in: out) {
                    let text = String(out[r1])
                    let rel = String(out[r2]).trimmingCharacters(in: CharacterSet(charactersIn: "./"))
                    let abs = "https://github.com/\(owner)/\(repo)/blob/\(branch)/\(encodePathSegments(rel))"
                    out.replaceSubrange(r, with: "[\(text)](\(abs))")
                }
            }
        }
        return out
    }

    private func encodePathSegments(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: false)
            .map { UploadSigning.escapeRFC3986(String($0)) }
            .joined(separator: "/")
    }
}
