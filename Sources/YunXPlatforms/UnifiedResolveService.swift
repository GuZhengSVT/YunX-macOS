// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (UnifiedResolve / VideoParseRepository / ShareRepository)

import Foundation
import YunXCore
import YunXEngine

public enum UnifiedResolveOutcome: Sendable {
    case magnet(url: String, displayName: String)
    case video(VideoParseResult)
    case cloudShare(session: ShareSession, files: [ShareFile], isGuest: Bool)
    case githubRepo(session: ShareSession, context: GitHubSessionContext, files: [ShareFile])
    case githubAccount(session: ShareSession, repos: [ShareFile])
    case githubDirectFile(link: DownloadLink, fallbackUrl: String)
    case directHttp(url: String, fileName: String, isHls: Bool)
}

public struct CollectedDownloadItem: Sendable {
    public let file: ShareFile
    public let relativePath: String

    public init(file: ShareFile, relativePath: String) {
        self.file = file
        self.relativePath = relativePath
    }
}

/// 统一链接解析与跨模块平台协调器
public final class UnifiedResolveService: RemoteTempCleaner, @unchecked Sendable {
    public let httpClient: HTTPClient
    public let accountStore: AccountStore
    public let settings: SettingsStore
    public let tempCoordinator: TempTransferCoordinator
    public let cloudRegistry: CloudAdapterRegistry
    public let videoAdapters: [VideoPlatform: VideoPlatformAdapter]
    public let githubAdapter: GitHubAdapter

    public let quarkAdapter: QuarkAdapter
    public let ucAdapter: UCAdapter
    public let xunleiAdapter: XunleiAdapter
    public let baiduAdapter: BaiduAdapter
    public let c139Adapter: C139Adapter
    public let pan123Adapter: Pan123Adapter
    public let pan115Adapter: Pan115Adapter
    public let guangYaAdapter: GuangYaAdapter
    public let lanzouAdapter: LanzouAdapter
    public let ilanzouAdapter: ILanzouAdapter

    public init(
        httpClient: HTTPClient = .shared,
        accountStore: AccountStore,
        settings: SettingsStore,
        tempCoordinator: TempTransferCoordinator,
        douyinHeadlessLoader: DouyinAdapter.HeadlessLoader? = nil
    ) {
        self.httpClient = httpClient
        self.accountStore = accountStore
        self.settings = settings
        self.tempCoordinator = tempCoordinator

        self.quarkAdapter = QuarkAdapter(httpClient: httpClient, accountStore: accountStore, tempCoordinator: tempCoordinator)
        self.ucAdapter = UCAdapter(httpClient: httpClient, accountStore: accountStore)
        self.xunleiAdapter = XunleiAdapter(httpClient: httpClient, accountStore: accountStore, tempCoordinator: tempCoordinator)
        self.baiduAdapter = BaiduAdapter(httpClient: httpClient, accountStore: accountStore, tempCoordinator: tempCoordinator, settings: settings)
        self.c139Adapter = C139Adapter(httpClient: httpClient, accountStore: accountStore)
        self.pan123Adapter = Pan123Adapter(httpClient: httpClient, accountStore: accountStore)
        self.pan115Adapter = Pan115Adapter(httpClient: httpClient, accountStore: accountStore, tempCoordinator: tempCoordinator)
        self.guangYaAdapter = GuangYaAdapter(httpClient: httpClient, accountStore: accountStore, tempCoordinator: tempCoordinator)
        self.lanzouAdapter = LanzouAdapter(httpClient: httpClient, accountStore: accountStore)
        self.ilanzouAdapter = ILanzouAdapter(httpClient: httpClient, accountStore: accountStore)

        self.cloudRegistry = CloudAdapterRegistry(adapters: [
            quarkAdapter,
            ucAdapter,
            xunleiAdapter,
            baiduAdapter,
            c139Adapter,
            pan123Adapter,
            pan115Adapter,
            guangYaAdapter,
            ilanzouAdapter,
            lanzouAdapter
        ])

        let videos: [VideoPlatformAdapter] = [
            DouyinAdapter(httpClient: httpClient, headlessLoader: douyinHeadlessLoader),
            KuaishouAdapter(httpClient: httpClient),
            WeiboAdapter(httpClient: httpClient),
            AcFunAdapter(httpClient: httpClient),
            BilibiliAdapter(httpClient: httpClient),
            XiaohongshuAdapter(httpClient: httpClient),
            PixivAdapter(httpClient: httpClient),
            WeChatMPAdapter(httpClient: httpClient)
        ]
        var vMap = [VideoPlatform: VideoPlatformAdapter]()
        for adapter in videos { vMap[adapter.platform] = adapter }
        self.videoAdapters = vMap

        self.githubAdapter = GitHubAdapter(httpClient: httpClient, accountStore: accountStore, settings: settings)
    }

    public func cloudAdapter(for platform: CloudPlatform) -> CloudDriveAdapter? {
        cloudRegistry.adapter(for: platform)
    }

    public func videoAdapter(for platform: VideoPlatform) -> VideoPlatformAdapter? {
        videoAdapters[platform]
    }

    // MARK: - RemoteTempCleaner

    public func cleanup(item: RemoteTempItem) async -> RemoteCleanupOutcome {
        guard let adapter = cloudRegistry.adapter(for: item.platform) else {
            return .authOrOwnershipMismatch("未找到平台适配器")
        }
        guard let account = try? accountStore.cloudAccount(platform: item.platform, id: item.accountId) else {
            return .authOrOwnershipMismatch("关联账号不存在或已被退出登录")
        }
        if !item.accountFingerprint.isEmpty,
           let currentFp = try? accountStore.accountFingerprint(platform: item.platform, id: account.id),
           currentFp != item.accountFingerprint {
            return .authOrOwnershipMismatch("账号指纹不匹配，已取消删除以防误删")
        }
        let refreshed = (try? await refreshAccountIfNeeded(account, adapter: adapter)) ?? account
        return await adapter.cleanupTempObject(remoteObjectId: item.remoteObjectId, account: refreshed)
    }

    // MARK: - Unified Resolution Routing

    private func recordHistory(_ entry: @autoclosure () -> ResolveHistoryRecord?) {
        guard settings.resolveHistoryEnabled, !Task.isCancelled, let entry = entry() else { return }
        do {
            try accountStore.database.recordHistory(entry)
        } catch {
            DiagnosticLog.shared.warn(.operation, "保存解析历史失败")
        }
    }

    public func resolve(input rawInput: String, passcode rawPasscode: String = "") async throws -> UnifiedResolveOutcome {
        let input = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let passcode = rawPasscode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else {
            throw YunXError.invalidArgument("请输入网盘分享链接、口令、视频地址、GitHub 链接或磁力链接")
        }

        // 1. 磁力链接
        if let magnetUrl = extractMagnet(from: input) {
            return .magnet(url: magnetUrl, displayName: MagnetLink.displayName(magnetUrl))
        }

        // 2. 视频 / 图集平台（优先于 HTTP 兜底）
        if let detected = VideoLinkParser.parse(input) {
            let expanded = await expandShortVideoLinkIfNeeded(detected)
            guard let adapter = videoAdapters[expanded.platform] else {
                throw YunXError.unsupported("暂不支持该视频平台")
            }
            let cookie = (try? accountStore.activeVideoAccount(for: expanded.platform)?.cookie) ?? ""
            var result = try await adapter.parse(link: expanded, cookie: cookie)
            result = VideoHttpHelper.secureMediaUrls(result)
            if settings.mediaNamingDetailed {
                result = MediaNaming.detailed(result: result)
            }
            recordHistory(.video(result, fallback: expanded))
            return .video(result)
        }

        // 3. GitHub 仓库 / Release / 目录 / 账号 / 直链文件
        if let ghLink = GitHubLinkParser.parse(input) {
            return try await resolveGitHub(ghLink)
        }

        // 4. 网盘标准链接或口令解析
        var effectiveLink = input
        var parsedShare = ShareLinkParser.parse(input)
        var inferredPasscode = passcode

        if parsedShare == nil {
            if let c139Cmd = C139KoulingParser.parse(input) {
                let acct = try? accountStore.activeCloudAccount(for: .c139)
                let resolved = try await c139Adapter.resolveKouling(c139Cmd, account: acct)
                effectiveLink = resolved.shareUrl
                if inferredPasscode.isEmpty && !resolved.password.isEmpty {
                    inferredPasscode = resolved.password
                }
            } else if XunleiKoulingDetector.looksLikeKouling(input) {
                effectiveLink = try await xunleiAdapter.resolveKouling(input)
            } else if StarSeaDetector.looksLikeCommand(input) || Self.looksLikeStarSeaKouling(input) {
                effectiveLink = try await StarSeaResolver.resolveToShareLink(
                    command: input,
                    passcode: passcode.isEmpty ? nil : passcode,
                    httpClient: httpClient
                )
            }
            parsedShare = ShareLinkParser.parse(effectiveLink)
        }

        if let parsed = parsedShare, let cloudPlatform = parsed.platform.cloudPlatform {
            guard let adapter = cloudRegistry.adapter(for: cloudPlatform) else {
                throw YunXError.unsupported("暂不支持网盘平台：\(cloudPlatform.displayName)")
            }
            if inferredPasscode.isEmpty, let extractedPwd = parsed.pwd, !extractedPwd.isEmpty {
                inferredPasscode = extractedPwd
            }
            var account = try? accountStore.activeCloudAccount(for: cloudPlatform)
            if let acc = account {
                account = try await refreshAccountIfNeeded(acc, adapter: adapter)
            }
            let session = try await adapter.createShareSession(
                shareId: parsed.shareId,
                passcode: inferredPasscode,
                account: account
            )
            let files = try await adapter.listShareFiles(session: session, dirId: "", account: account)
            recordHistory(.make(
                link: effectiveLink, pwd: inferredPasscode,
                title: session.title.isEmpty && files.count == 1 ? files[0].fname : session.title,
                detail: files.isEmpty ? "分享链接" : "\(files.count) 项文件"
            ))
            return .cloudShare(session: session, files: files, isGuest: session.isGuest)
        }

        // 5. 通用 HTTP(S) / HLS(.m3u8/.m3u) 直链
        if let directUrl = RegexHelp.extractFirstURL(from: input, trailing: CharacterSet(charactersIn: "。，,；;)]}\"'")) {
            let lower = directUrl.lowercased()
            if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
                let tail = URL(string: directUrl)?.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let fileName = tail.isEmpty ? "download" : tail
                let isHls = lower.contains(".m3u8") || lower.contains(".m3u")
                return .directHttp(url: directUrl, fileName: fileName, isHls: isHls)
            }
        }

        throw YunXError.invalidArgument("无法识别输入的链接或口令，请检查格式是否正确")
    }

    // MARK: - Helpers for Share / Download / Multi-Source / Recursion

    public func listShareFiles(session: ShareSession, dirId: String) async throws -> [ShareFile] {
        if session.platform == .github {
            return try await githubAdapter.listFiles(session: session, dirId: dirId)
        }
        guard let cloud = session.platform.cloudPlatform,
              let adapter = cloudRegistry.adapter(for: cloud) else {
            throw YunXError.unsupported("不支持的分享平台")
        }
        var account = try? accountStore.activeCloudAccount(for: cloud)
        if let acc = account {
            account = try await refreshAccountIfNeeded(acc, adapter: adapter)
        }
        return try await adapter.listShareFiles(session: session, dirId: dirId, account: account)
    }

    public func resolveCloudDownload(
        session: ShareSession,
        file: ShareFile
    ) async throws -> (link: DownloadLink, headers: [String: String], altSources: [DownloadSource], fallbackUrl: String) {
        if session.platform == .github {
            let pair = githubAdapter.downloadLink(for: file, useMirror: true)
            return (pair.primary, pair.primary.headers, [], pair.fallbackUrl)
        }
        guard let cloud = session.platform.cloudPlatform,
              let adapter = cloudRegistry.adapter(for: cloud) else {
            throw YunXError.unsupported("不支持的下载平台")
        }

        var primaryAccount = try? accountStore.activeCloudAccount(for: cloud)
        if let acc = primaryAccount {
            primaryAccount = try await refreshAccountIfNeeded(acc, adapter: adapter)
        }

        let preferNoSave = (cloud == .quark) ? settings.quarkNoSaveDownload : false
        let link: DownloadLink
        do {
            link = try await adapter.getShareDownloadLink(
                session: session,
                file: file,
                account: primaryAccount,
                preferNoSave: preferNoSave
            )
        } catch let err as YunXError {
            if preferNoSave && cloud == .quark, case .server = err {
                link = try await adapter.getShareDownloadLink(
                    session: session,
                    file: file,
                    account: primaryAccount,
                    preferNoSave: false
                )
            } else {
                throw err
            }
        }
        let primaryHeaders = adapter.downloadHeaders(link: link, account: primaryAccount)

        var altSources: [DownloadSource] = []
        if settings.multiSourceDownload && adapter.supportsMultiSourceDownload,
           let allAccounts = try? accountStore.listCloudAccounts(for: cloud) {
            let primaryId = primaryAccount?.id
            let alternates = allAccounts.filter { $0.id != primaryId }
            if !alternates.isEmpty {
                altSources = await withTaskGroup(of: DownloadSource?.self) { group in
                    for altAcc in alternates {
                        group.addTask { [self] in
                            guard let refreshed = try? await self.refreshAccountIfNeeded(altAcc, adapter: adapter),
                                  let altLink = try? await adapter.getShareDownloadLink(
                                      session: session,
                                      file: file,
                                      account: refreshed,
                                      preferNoSave: preferNoSave
                                  ),
                                  !altLink.downloadUrl.isEmpty else {
                                return nil
                            }
                            let altHeaders = adapter.downloadHeaders(link: altLink, account: refreshed)
                            return DownloadSource(url: altLink.downloadUrl, headers: altHeaders)
                        }
                    }
                    var found: [DownloadSource] = []
                    for await src in group {
                        if let src { found.append(src) }
                    }
                    return found
                }
            }
        }

        return (link, primaryHeaders, altSources, "")
    }

    public func collectShareFilesRecursively(
        session: ShareSession,
        folders: [ShareFile],
        maxDepth: Int = 12,
        progress: (@Sendable (_ visitedDirs: Int, _ foundFiles: Int) -> Void)? = nil
    ) async throws -> [CollectedDownloadItem] {
        var collected: [CollectedDownloadItem] = []
        var visitedDirs = 0

        func walk(_ item: ShareFile, prefix: String, depth: Int) async throws {
            try Task.checkCancellation()
            if !item.isdir {
                let rel = prefix.isEmpty ? item.fname : "\(prefix)/\(item.fname)"
                collected.append(CollectedDownloadItem(file: item, relativePath: rel))
                progress?(visitedDirs, collected.count)
                return
            }
            guard depth < maxDepth else { return }
            visitedDirs += 1
            let subPrefix = prefix.isEmpty ? item.fname : "\(prefix)/\(item.fname)"
            let children = try await listShareFiles(session: session, dirId: item.fid)
            for child in children {
                if child.fid.hasPrefix("github:more_") { continue }
                try await walk(child, prefix: subPrefix, depth: depth + 1)
            }
        }

        for rootItem in folders {
            try await walk(rootItem, prefix: "", depth: 0)
        }
        return collected
    }

    public func collectPersonalFilesRecursively(
        platform: CloudPlatform,
        account: CloudAccountRecord,
        items: [ShareFile],
        maxDepth: Int = 12,
        progress: (@Sendable (_ visitedDirs: Int, _ foundFiles: Int) -> Void)? = nil
    ) async throws -> [CollectedDownloadItem] {
        guard let adapter = cloudRegistry.adapter(for: platform) else {
            throw YunXError.unsupported("不支持的网盘平台")
        }
        let refreshed = try await refreshAccountIfNeeded(account, adapter: adapter)
        var collected: [CollectedDownloadItem] = []
        var visitedDirs = 0

        func walk(_ item: ShareFile, prefix: String, depth: Int) async throws {
            try Task.checkCancellation()
            if !item.isdir {
                let rel = prefix.isEmpty ? item.fname : "\(prefix)/\(item.fname)"
                collected.append(CollectedDownloadItem(file: item, relativePath: rel))
                progress?(visitedDirs, collected.count)
                return
            }
            guard depth < maxDepth else { return }
            visitedDirs += 1
            let subPrefix = prefix.isEmpty ? item.fname : "\(prefix)/\(item.fname)"
            let children = try await adapter.listPersonalFiles(dirId: item.fid, account: refreshed)
            for child in children {
                try await walk(child, prefix: subPrefix, depth: depth + 1)
            }
        }

        for item in items {
            try await walk(item, prefix: "", depth: 0)
        }
        return collected
    }

    // MARK: - Internal Routing Helpers

    private func resolveGitHub(_ link: GitHubLink) async throws -> UnifiedResolveOutcome {
        switch link {
        case .repository(let owner, let repo, let subPath):
            let (session, context) = try await githubAdapter.openRepository(owner: owner, repo: repo)
            let dirId: String
            if let subPath, let tagRange = subPath.range(of: "releases/tag/") {
                let tag = String(subPath[tagRange.upperBound...]).split(separator: "/").first.map(String.init) ?? ""
                dirId = tag.isEmpty ? "github:releases" : "github:release:\(tag)"
            } else if let subPath, subPath.hasPrefix("releases") {
                dirId = "github:releases"
            } else {
                dirId = "github:root"
            }
            let files = try await githubAdapter.listFiles(session: session, dirId: dirId)
            let suffix = subPath.map { "/\($0)" } ?? ""
            recordHistory(.make(link: "https://github.com/\(session.shareId)\(suffix)", title: session.title, detail: "仓库"))
            return .githubRepo(session: session, context: context, files: files)

        case .account(let owner):
            let session = try await githubAdapter.openAccount(owner: owner)
            let repos = try await githubAdapter.listFiles(session: session, dirId: "github:account_root")
            recordHistory(.make(link: "https://github.com/\(owner)", title: session.title, detail: "账号"))
            return .githubAccount(session: session, repos: repos)

        case .directFile(let url, let fileName):
            let file = ShareFile(
                fid: "github:asset:\(url)",
                fname: fileName,
                fsize: 0,
                isdir: false,
                pdirFid: "",
                fidToken: url
            )
            let pair = githubAdapter.downloadLink(for: file, useMirror: true)
            recordHistory(.make(link: url, title: fileName, detail: "文件"))
            return .githubDirectFile(link: pair.primary, fallbackUrl: pair.fallbackUrl)
        }
    }

    private func expandShortVideoLinkIfNeeded(_ initial: DetectedVideoLink) async -> DetectedVideoLink {
        var current = initial
        for _ in 0..<5 {
            guard current.isShortLink else { break }
            let ua = (current.platform == .douyin || current.platform == .kuaishou)
                ? PlatformHelpers.iphoneUA
                : PlatformHelpers.chromeDesktopUA
            guard let nextUrl = await VideoHttpHelper.expandRedirect(
                url: current.url,
                headers: ["User-Agent": ua],
                httpClient: httpClient
            ) else {
                break
            }
            if let reparsed = VideoLinkParser.parse(nextUrl) {
                current = reparsed
            } else {
                break
            }
        }
        return current
    }

    public func refreshAccountIfNeeded(_ account: CloudAccountRecord, adapter: CloudDriveAdapter) async throws -> CloudAccountRecord {
        let updated = try await adapter.refreshIfNeeded(account)
        if updated.credentials != account.credentials || updated.metadata.nickname != account.metadata.nickname {
            _ = try? accountStore.saveCloudAccount(
                platform: updated.metadata.platform,
                credentials: updated.credentials,
                nickname: updated.metadata.nickname,
                accountLabel: updated.metadata.accountLabel,
                explicitId: updated.id,
                forcePrimary: updated.metadata.isPrimary,
                remark: updated.metadata.remark
            )
        }
        return updated
    }

    private func extractMagnet(from text: String) -> String? {
        if MagnetLink.isMagnet(text) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let ws = trimmed.firstIndex(where: { $0.isWhitespace }) {
                return String(trimmed[..<ws])
            }
            return trimmed
        }
        let regex = RegexHelp.compile(#"(magnet:\?[^\s]+)"#, caseInsensitive: true)
        if let m = RegexHelp.firstMatch(regex, in: text), m.count > 1, MagnetLink.isMagnet(m[1]) {
            return m[1]
        }
        return nil
    }

    public static func looksLikeStarSeaKouling(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        if t.contains("/~") && t.contains("~:/") { return true }
        let markers = ["夸克", "UC网盘", "UC浏览器", "复制这段内容", "打开「夸克", "打开「UC"]
        return markers.contains { t.contains($0) } && !t.lowercased().hasPrefix("http")
    }
}
