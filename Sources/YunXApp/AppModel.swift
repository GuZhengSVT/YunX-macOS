// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import AppKit
import Combine
import Foundation
import YunXCore
import YunXEngine
import YunXPlatforms

public enum MainTab: String, CaseIterable, Identifiable, Sendable {
    case resolve
    case accounts
    case downloads
    case bookmarks
    case history

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .resolve: return "链接解析"
        case .accounts: return "网盘与账号"
        case .downloads: return "下载管理"
        case .bookmarks: return "收藏夹"
        case .history: return "解析历史"
        }
    }

    public var symbolName: String {
        switch self {
        case .resolve: return "sparkles.rectangle.stack"
        case .accounts: return "externaldrive.connected.to.line.below"
        case .downloads: return "arrow.down.circle"
        case .bookmarks: return "bookmark"
        case .history: return "clock.arrow.circlepath"
        }
    }
}

public enum SidebarSelection: Hashable, Sendable {
    case tab(MainTab)
    case personalDrive(CloudPlatform)
}

public struct ClipboardSuggestion: Equatable, Sendable {
    public let rawText: String
    public let label: String
    public let extractedPasscode: String
}

public struct PreviewMediaItem: Identifiable, Sendable {
    public let id = UUID()
    public let title: String
    public let kind: PreviewKind
    public let url: String
    public let headers: [String: String]
    public let isHls: Bool
    public let audioUrl: String
    public let audioHeaders: [String: String]

    public init(
        title: String,
        kind: PreviewKind,
        url: String,
        headers: [String: String] = [:],
        isHls: Bool = false,
        audioUrl: String = "",
        audioHeaders: [String: String] = [:]
    ) {
        self.title = title
        self.kind = kind
        self.url = url
        self.headers = headers
        self.isHls = isHls
        self.audioUrl = audioUrl
        self.audioHeaders = audioHeaders
    }
}

public struct PreviewSession: Identifiable, Sendable {
    public let id = UUID()
    public let items: [PreviewMediaItem]
    public let initialIndex: Int
    public let onDownloadAtIndex: (@MainActor (Int) -> Void)?

    public init(items: [PreviewMediaItem], initialIndex: Int = 0, onDownloadAtIndex: (@MainActor (Int) -> Void)? = nil) {
        self.items = items
        self.initialIndex = max(0, min(initialIndex, max(0, items.count - 1)))
        self.onDownloadAtIndex = onDownloadAtIndex
    }
}

public struct DownloadLinkPrompt: Identifiable, Sendable {
    public let id = UUID()
    public let platform: SharePlatform
    public let session: ShareSession
    public let file: ShareFile
    public let link: DownloadLink
    public let headers: [String: String]
    public let altSources: [DownloadSource]
    public let fallbackUrl: String
    public let onStart: @MainActor () -> Void
    public let onCancelCleanup: @MainActor () -> Void
}

public enum CloudLoginTarget: Identifiable, Sendable {
    case cloud(CloudPlatform)
    case github
    public var id: String {
        switch self {
        case .cloud(let p): return "cloud:\(p.rawValue)"
        case .github: return "github"
        }
    }
}

public struct TextPreviewResult: Sendable {
    public let content: String
    public let truncated: Bool
    public let encodingName: String
}

public enum PreviewTextLoader {
    public static let maxBytes: Int64 = 524_288 // 512 KB

    public static func load(url urlStr: String, headers: [String: String], httpClient: HTTPClient = .shared) async throws -> TextPreviewResult {
        guard let url = URL(string: urlStr) else {
            throw YunXError.invalidArgument("预览链接无效")
        }
        var reqHeaders = headers
        if reqHeaders["User-Agent"] == nil {
            reqHeaders["User-Agent"] = PlatformHelpers.chromeDesktopUA
        }
        reqHeaders["Range"] = "bytes=0-\(maxBytes - 1)"

        let resp = try await httpClient.get(url, headers: reqHeaders)
        guard resp.isSuccessful else {
            throw YunXError.server(code: "HTTP_\(resp.statusCode)", message: "加载文本预览失败 (HTTP \(resp.statusCode))")
        }
        let clipped = resp.data.count > Int(maxBytes) ? resp.data.prefix(Int(maxBytes)) : Data(resp.data)
        let cl = Int64(resp.header("Content-Length")) ?? 0
        let crTotal = resp.header("Content-Range").split(separator: "/").last.flatMap { Int64($0) } ?? 0
        let truncated = resp.statusCode == 206 || cl > maxBytes || crTotal > maxBytes || resp.data.count >= Int(maxBytes)

        var rawData = Data(clipped)
        if rawData.starts(with: [0xEF, 0xBB, 0xBF]) {
            rawData.removeFirst(3)
        }

        if let (utf8, enc) = decodeStrictUTF8TrimmingTail(rawData) {
            return TextPreviewResult(content: utf8, truncated: truncated, encodingName: enc)
        }
        if let (gbk, enc) = decodeStrictGBKTrimmingTail(rawData) {
            return TextPreviewResult(content: gbk, truncated: truncated, encodingName: enc)
        }
        let latin = String(data: rawData, encoding: .isoLatin1) ?? ""
        return TextPreviewResult(content: latin, truncated: truncated, encodingName: "ISO-8859-1")
    }

    private static func decodeStrictUTF8TrimmingTail(_ data: Data) -> (String, String)? {
        for drop in 0...min(3, data.count) {
            let slice = drop == 0 ? data : data.dropLast(drop)
            if let s = String(bytes: slice, encoding: .utf8) {
                return (s, "UTF-8")
            }
        }
        return nil
    }

    private static func decodeStrictGBKTrimmingTail(_ data: Data) -> (String, String)? {
        let cfEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let gbkEncoding = String.Encoding(rawValue: cfEnc)
        for drop in 0...min(3, data.count) {
            let slice = drop == 0 ? data : data.dropLast(drop)
            if let s = String(data: slice, encoding: gbkEncoding) {
                return (s, "GBK / GB18030")
            }
        }
        return nil
    }
}

@MainActor
public final class AppModel: ObservableObject {
    public let settings: SettingsStore
    public let database: YunXDatabase
    public let secretStore: any SecretStore
    let downloadNotifications = DownloadNotifications()
    @Published public private(set) var notificationsEnabled: Bool
    @Published public private(set) var requestingNotifications = false
    public let accountStore: AccountStore
    public let authBackupManager: AuthBackupManager
    public let tempCoordinator: TempTransferCoordinator
    public let downloadManager: DownloadManager
    public let resolveService: UnifiedResolveService
    public let updateChecker: UpdateChecker
    public let uploadRunner: UploadRunner

    @Published public var sidebarSelection: SidebarSelection? = .tab(.resolve)
    @Published public var appearanceMode: AppAppearanceMode = .system

    @Published public var videoImageInfiniteScroll: Bool {
        didSet { settings.videoImageInfiniteScroll = videoImageInfiniteScroll }
    }
    @Published public var fileNameMultiLine: Bool {
        didSet { settings.fileNameMultiLine = fileNameMultiLine }
    }
    var fileNameLines: Int { fileNameMultiLine ? 3 : 1 }

    @Published public var showMenuDownloadSpeed: Bool {
        didSet { settings.showMenuDownloadSpeed = showMenuDownloadSpeed }
    }
    var menuDownloadSpeed: String {
        guard showMenuDownloadSpeed else { return "" }
        let speed = tasks.lazy.filter { $0.status == .downloading }.reduce(Int64(0)) { total, task in
            total + max(0, statsById[task.id]?.speedBps ?? 0)
        }
        return FormattingHelpers.formatSpeed(speed)
    }

    @Published public var keepDownloadWhenLocked: Bool {
        didSet {
            settings.keepDownloadWhenLocked = keepDownloadWhenLocked
            updateSleepPrevention()
        }
    }
    private var downloadActivity: NSObjectProtocol?

    private func updateSleepPrevention() {
        let active = keepDownloadWhenLocked && tasks.contains { $0.status == .downloading }
        if active && downloadActivity == nil {
            downloadActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled], reason: "云析正在下载文件"
            )
        } else if !active, let downloadActivity {
            ProcessInfo.processInfo.endActivity(downloadActivity)
            self.downloadActivity = nil
        }
    }

    // Resolve
    private var resolveTask: Task<UnifiedResolveOutcome, Error>?
    @Published public var linkInput: String = ""
    @Published public var passcodeInput: String = ""
    @Published public var isResolving: Bool = false
    private(set) var resultRevision = 0
    @Published public var currentOutcome: UnifiedResolveOutcome?
    @Published public var resolveError: String?
    @Published public var clipboardSuggestion: ClipboardSuggestion?
    private var ignoredClipboard: String = ""
    private var lastAutoExtractedLink: String = ""

    // Data snapshots
    @Published public var tasks: [DownloadTaskSummary] = []
    @Published public var statsById: [Int64: DownloadStats] = [:]
    @Published public var tempItems: [RemoteTempItem] = []
    @Published public var bookmarks: [BookmarkRecord] = []
    @Published public private(set) var history: [ResolveHistoryRecord] = []
    @Published public private(set) var historyLoadFailed = false
    @Published public private(set) var bookmarkedResources = Set<String>()
    @Published public var cloudAccounts: [CloudPlatform: [CloudAccountRecord]] = [:]
    @Published public var videoAccounts: [VideoPlatform: [VideoAccountRecord]] = [:]
    @Published public var githubToken: String?
    @Published public var quotas: [CloudPlatform: QuotaInfo] = [:]
    @Published public var loadingQuotas: Bool = false

    // Overlays, sheets, notifications
    @Published public var activePreview: PreviewSession?
    @Published public var pendingDownloadLinkPrompt: DownloadLinkPrompt?
    @Published public var activeCloudLogin: CloudLoginTarget?
    @Published public var activeVideoLogin: VideoPlatform?
    @Published public var showAuthBackupSheet: Bool = false
    @Published public var pendingBackupFileText: String?
    @Published public var showAddManualDownloadSheet: Bool = false
    @Published public var manualDownloadInitialUrl: String = ""
    @Published public var uploadProgress: UploadProgress?
    @Published public var isUploading: Bool = false
    @Published public var recursiveProgressText: String?
    public var recursiveTask: Task<Void, Never>?

    @Published public var toastMessage: String?
    @Published public var alertTitle: String?
    @Published public var alertMessage: String?
    @Published public var availableUpdate: AppUpdateRelease?
    @Published public var isCheckingUpdate: Bool = false
    @Published public var resolveInputFocusTrigger: Int = 0

    private var statsTimer: Timer?
    private var didBootstrap = false

    public convenience init() {
        let dbURL = (try? YunXDatabase.defaultDatabaseURL())
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("yunx.sqlite")
        self.init(database: try! YunXDatabase(path: dbURL.path), settings: SettingsStore(), secretStore: KeychainSecretStore())
        downloadNotifications.install()
    }

    init(database: YunXDatabase, settings: SettingsStore, secretStore: any SecretStore) {
        notificationsEnabled = settings.downloadNotificationsEnabled
        videoImageInfiniteScroll = settings.videoImageInfiniteScroll
        fileNameMultiLine = settings.fileNameMultiLine
        showMenuDownloadSpeed = settings.showMenuDownloadSpeed
        keepDownloadWhenLocked = settings.keepDownloadWhenLocked
        let accountStore = AccountStore(database: database, secretStore: secretStore)
        let authBackupManager = AuthBackupManager(accountStore: accountStore)
        let tempCoordinator = TempTransferCoordinator(database: database, accountStore: accountStore)
        let resolveService = UnifiedResolveService(
            httpClient: .shared,
            accountStore: accountStore,
            settings: settings,
            tempCoordinator: tempCoordinator
        )
        let downloadManager = DownloadManager(
            database: database,
            settings: settings,
            httpClient: .shared,
            tempCoordinator: tempCoordinator
        )
        downloadManager.magnetBridge = GopeedHelperManager.shared
        downloadManager.tempCleaner = resolveService

        self.settings = settings
        self.database = database
        self.secretStore = secretStore
        self.accountStore = accountStore
        self.authBackupManager = authBackupManager
        self.tempCoordinator = tempCoordinator
        self.downloadManager = downloadManager
        self.resolveService = resolveService
        self.updateChecker = UpdateChecker(httpClient: .shared, settings: settings)
        self.uploadRunner = UploadRunner(httpClient: .shared)
        self.appearanceMode = settings.appearanceMode

        downloadManager.onTasksChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshTasks()
                self?.refreshTempItems()
            }
        }
    }

    public func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true

        HTTPClient.shared.configure(from: settings)
        DiagnosticLog.shared.isDiagnosticEnabled = settings.diagnosticMode
        refreshAllData()

        await downloadManager.performStartupRecovery()
        refreshTasks()
        refreshTempItems()

        startStatsPolling()
        checkClipboardOnActivate()
    }

    public func startStatsPolling() {
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollActiveStats()
            }
        }
    }

    private func pollActiveStats() {
        var next = [Int64: DownloadStats]()
        var hasActive = false
        for t in tasks {
            if t.status == .downloading || t.status == .pending {
                hasActive = true
            }
            let st = downloadManager.stats(for: t.id)
            if st.speedBps > 0 || st.mergePercent >= 0 || st.chunkCount > 0 {
                next[t.id] = st
            }
        }
        if statsById != next { statsById = next }
        if hasActive {
            refreshTasks()
        }
    }

    public func refreshAllData() {
        refreshTasks()
        refreshTempItems()
        refreshBookmarks()
        refreshHistory()
        refreshAccounts()
    }

    public func refreshTasks() {
        do {
            let updated = try database.fetchTaskSummaries()
            if notificationsEnabled && !tasks.isEmpty {
                let active = Set(tasks.filter { $0.status == .downloading || $0.status == .pending }.map(\.id))
                downloadNotifications.notify(updated.filter { active.contains($0.id) && ($0.status == .completed || $0.status == .failed) })
            }
            if tasks != updated {
                tasks = updated
                updateSleepPrevention()
            }
        } catch {
            DiagnosticLog.shared.warn(.download, "下载队列读取失败")
        }
    }

    public func setDownloadNotifications(_ enabled: Bool) async {
        guard !requestingNotifications else { return }
        requestingNotifications = true
        defer { requestingNotifications = false }
        do {
            let granted = enabled ? try await downloadNotifications.requestPermission() : false
            notificationsEnabled = granted
            settings.downloadNotificationsEnabled = granted
            if enabled && !granted {
                showError("请在「系统设置 → 通知 → 云析」中允许通知。", title: "未开启下载通知")
            }
        } catch {
            showError(error.localizedDescription, title: "设置通知失败")
        }
    }

    public func refreshTempItems() {
        tempItems = (try? tempCoordinator.allItems()) ?? []
    }

    public func refreshBookmarks() {
        bookmarks = (try? database.fetchBookmarks()) ?? []
        bookmarkedResources = Set(bookmarks.compactMap { ResolveHistoryRecord.resourceID(for: $0.link) })
    }

    public func refreshHistory() {
        do {
            history = try database.fetchHistory()
            historyLoadFailed = false
        } catch {
            historyLoadFailed = true
        }
    }

    public func bookmarkHistory(_ entry: ResolveHistoryRecord) {
        do {
            let added = try database.bookmarkHistory(entry)
            refreshBookmarks()
            showToast(added ? "已添加到收藏夹" : "已收藏过这个链接")
        } catch {
            showError(error.localizedDescription, title: "收藏失败")
        }
    }

    public func refreshAccounts() {
        var cMap = [CloudPlatform: [CloudAccountRecord]]()
        for p in CloudPlatform.allCases {
            cMap[p] = (try? accountStore.availableCloudAccounts(for: p)) ?? []
        }
        cloudAccounts = cMap

        var vMap = [VideoPlatform: [VideoAccountRecord]]()
        for p in VideoPlatform.allCases {
            vMap[p] = (try? accountStore.listVideoAccounts(for: p)) ?? []
        }
        videoAccounts = vMap
        githubToken = accountStore.githubToken()
    }

    public func showToast(_ msg: String) {
        toastMessage = msg
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if toastMessage == msg {
                toastMessage = nil
            }
        }
    }

    public func showError(_ message: String, title: String = "操作失败") {
        alertTitle = title
        alertMessage = message
    }

    // MARK: - Input Auto-Passcode & Clipboard Suggest

    public func onLinkInputChanged(_ newValue: String) {
        if newValue != lastAutoExtractedLink {
            lastAutoExtractedLink = newValue
            if passcodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let share = ShareLinkParser.parse(newValue), let pwd = share.pwd, !pwd.isEmpty {
                    passcodeInput = pwd
                } else if let c139 = C139KoulingParser.parse(newValue), !c139.password.isEmpty {
                    passcodeInput = c139.password
                }
            }
        }
    }

    public func checkClipboardOnActivate() {
        guard settings.clipboardSuggestEnabled else {
            clipboardSuggestion = nil
            return
        }
        guard !isResolving, currentOutcome == nil else { return }
        guard let raw = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            clipboardSuggestion = nil
            return
        }
        if raw == linkInput.trimmingCharacters(in: .whitespacesAndNewlines) || raw == ignoredClipboard {
            return
        }

        if MagnetLink.isMagnet(raw) || raw.lowercased().contains("magnet:?") {
            clipboardSuggestion = ClipboardSuggestion(rawText: raw, label: "检测到磁力链接", extractedPasscode: "")
            return
        }
        if let v = VideoLinkParser.parse(raw) {
            clipboardSuggestion = ClipboardSuggestion(rawText: raw, label: "检测到 \(v.platform.displayName) 链接", extractedPasscode: "")
            return
        }
        if let gh = GitHubLinkParser.parse(raw) {
            let desc: String
            switch gh {
            case .repository(let owner, let repo, _): desc = "检测到 GitHub 仓库 \(owner)/\(repo)"
            case .account(let owner): desc = "检测到 GitHub 用户 @\(owner)"
            case .directFile(_, let file): desc = "检测到 GitHub 文件 \(file)"
            }
            clipboardSuggestion = ClipboardSuggestion(rawText: raw, label: desc, extractedPasscode: "")
            return
        }
        if let share = ShareLinkParser.parse(raw) {
            clipboardSuggestion = ClipboardSuggestion(
                rawText: raw,
                label: "检测到 \(share.platform.displayName) 分享",
                extractedPasscode: share.pwd ?? ""
            )
            return
        }
        if let c139 = C139KoulingParser.parse(raw) {
            clipboardSuggestion = ClipboardSuggestion(rawText: raw, label: "检测到 139 网盘口令", extractedPasscode: c139.password)
            return
        }
        if XunleiKoulingDetector.looksLikeKouling(raw) {
            clipboardSuggestion = ClipboardSuggestion(rawText: raw, label: "检测到迅雷口令", extractedPasscode: "")
            return
        }
        if UnifiedResolveService.looksLikeStarSeaKouling(raw) {
            clipboardSuggestion = ClipboardSuggestion(rawText: raw, label: "检测到网盘口令", extractedPasscode: "")
            return
        }
        clipboardSuggestion = nil
    }

    public func ignoreClipboardSuggestion() {
        if let s = clipboardSuggestion {
            ignoredClipboard = s.rawText
        }
        clipboardSuggestion = nil
    }

    public func applyClipboardAndResolve() {
        guard let suggestion = clipboardSuggestion else { return }
        linkInput = suggestion.rawText
        passcodeInput = suggestion.extractedPasscode
        clipboardSuggestion = nil
        Task { await startResolve() }
    }

    // MARK: - Resolve Actions

    public func startResolve(overrideInput: String? = nil, overridePasscode: String? = nil) async {
        guard !isResolving else { return }
        if let overrideInput {
            clearResolveResult()
            linkInput = overrideInput
            passcodeInput = ""
            clipboardSuggestion = nil
        }
        if let overridePasscode { passcodeInput = overridePasscode }
        let input = linkInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else {
            resolveError = "请输入要解析的链接或口令"
            return
        }

        isResolving = true
        resolveError = nil
        let task = Task { [resolveService, passcodeInput] in
            try await resolveService.resolve(input: input, passcode: passcodeInput)
        }
        resolveTask = task
        defer {
            isResolving = false
            resolveTask = nil
        }
        do {
            let outcome = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard !task.isCancelled else { return }
            refreshHistory()
            presentOutcome(outcome)
        } catch {
            if !task.isCancelled { resolveError = error.localizedDescription }
        }
    }

    public func cancelResolve() {
        resolveTask?.cancel()
    }

    public func presentOutcome(_ outcome: UnifiedResolveOutcome) {
        resultRevision += 1
        switch outcome {
        case .magnet(let url, _):
            manualDownloadInitialUrl = url
            showAddManualDownloadSheet = true
        case .directHttp(let url, _, _):
            manualDownloadInitialUrl = url
            showAddManualDownloadSheet = true
        case .githubDirectFile(let link, let fallback):
            let file = ShareFile(fid: link.fid, fname: link.filename, fsize: link.size, isdir: false, fidToken: fallback)
            pendingDownloadLinkPrompt = DownloadLinkPrompt(
                platform: .github, session: ShareSession(platform: .github, shareId: link.fid),
                file: file, link: link, headers: link.headers, altSources: [], fallbackUrl: fallback,
                onStart: { [weak self] in
                    guard let self else { return }
                    Task {
                        if await self.enqueueDownloadLink(platform: DownloadPlatform.github, link: link,
                                                          headers: link.headers, fallbackUrl: fallback) {
                            self.showToast("已加入下载队列：\(link.filename)")
                            self.sidebarSelection = .tab(.downloads)
                        }
                    }
                },
                onCancelCleanup: {}
            )
        case .video(let result):
            currentOutcome = .video(result)
            if let notice = result.notice, !notice.isEmpty {
                showToast(notice)
            }
        case .cloudShare, .githubRepo, .githubAccount:
            currentOutcome = outcome
        }
    }

    public func enqueueMedia(_ media: VideoMedia, name: String? = nil, audioOnly: Bool = false) async throws {
        try await downloadManager.enqueue(
            url: media.url, fileName: name ?? media.fileName, headers: media.headers,
            platform: DownloadPlatform.video, expectedSize: audioOnly ? 0 : media.size,
            mergeAudioUrl: media.audioUrl, mergeAudioHeaders: media.audioHeaders,
            motionUrl: audioOnly ? "" : media.motionUrl, audioOnly: audioOnly
        )
    }

    public func clearResolveResult() {
        cancelResolve()
        currentOutcome = nil
        resolveError = nil
    }

    // MARK: - Incoming URLs (.yunx / magnet: / yunx:)

    public func handleIncomingURL(_ url: URL) {
        if url.isFileURL && url.pathExtension.lowercased() == "yunx" {
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                pendingBackupFileText = text
                showAuthBackupSheet = true
            } else {
                showError("无法读取 .yunx 备份文件")
            }
            return
        }

        let str = url.absoluteString
        if MagnetLink.isMagnet(str) {
            sidebarSelection = .tab(.resolve)
            manualDownloadInitialUrl = str
            showAddManualDownloadSheet = true
            return
        }
        if url.scheme?.lowercased() == "yunx" {
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            if let qUrl = comps?.queryItems?.first(where: { $0.name == "url" || $0.name == "link" })?.value, !qUrl.isEmpty {
                sidebarSelection = .tab(.resolve)
                Task { await startResolve(overrideInput: qUrl) }
            }
        }
    }

    // MARK: - Quotas & Temp Cleanup

    public func loadAllQuotas() async {
        loadingQuotas = true
        defer { loadingQuotas = false }
        var next = [CloudPlatform: QuotaInfo]()
        for platform in CloudPlatform.allCases {
            guard let acc = try? accountStore.activeCloudAccount(for: platform),
                  let adapter = resolveService.cloudAdapter(for: platform),
                  adapter.supportsQuota else {
                continue
            }
            if let refreshed = try? await resolveService.refreshAccountIfNeeded(acc, adapter: adapter),
               let quota = try? await adapter.getQuota(account: refreshed) {
                next[platform] = quota
            }
        }
        quotas = next
    }

    public func retryTempCleanup(_ item: RemoteTempItem) async {
        _ = try? await tempCoordinator.cleanupIfEligible(itemId: item.id, cleaner: resolveService)
        refreshTempItems()
    }

    public func dismissTempReview(_ item: RemoteTempItem) {
        try? tempCoordinator.dismissReview(id: item.id)
        refreshTempItems()
    }

    public func cleanupAllEligibleTempItems() async {
        do {
            try await tempCoordinator.reconcileOnStartup(cleaner: resolveService)
            refreshTempItems()
            let remaining = tempItems.filter { $0.cleanupState == .failedRetryable || $0.cleanupState == .needsReview }.count
            showToast(remaining == 0 ? "已检查可清理的云端临时文件" : "仍有 \(remaining) 个临时项需要重试或人工核查")
        } catch {
            showError(error.localizedDescription, title: "检查临时转存失败")
        }
    }

    // MARK: - Bookmarks

    public func addBookmark(link: String, title: String, platform: String, pwd: String, category: String = BookmarkRecord.defaultCategory, homePinned: Bool = false, homeLabel: String = "") {
        let record = BookmarkRecord(
            link: link,
            title: title,
            platform: platform,
            pwd: pwd,
            category: category,
            homePinned: homePinned,
            homeLabel: homeLabel
        )
        _ = try? database.insertBookmark(record)
        refreshBookmarks()
        showToast("已收藏到「\(record.category)」")
    }

    // MARK: - Enqueue Helpers

    @discardableResult
    public func enqueueDownloadLink(
        platform: String,
        link: DownloadLink,
        headers: [String: String],
        altSources: [DownloadSource] = [],
        fallbackUrl: String = "",
        relativeFileName: String? = nil
    ) async -> Bool {
        do {
            _ = try await downloadManager.enqueue(
                url: link.downloadUrl,
                fileName: relativeFileName ?? link.filename,
                headers: headers,
                platform: platform,
                expectedSize: link.size,
                fallbackUrl: fallbackUrl,
                altSources: altSources,
                cleanupId: link.cleanupDirFid ?? "",
                tempTransferId: link.tempTransferId,
                baiduPlan: link.baiduPlan
            )
            refreshTasks()
            refreshTempItems()
            return true
        } catch {
            showError(error.localizedDescription)
            return false
        }
    }

    public func checkUpdatesManually() async {
        isCheckingUpdate = true
        defer { isCheckingUpdate = false }
        do {
            if let rel = try await updateChecker.checkForUpdates() {
                availableUpdate = rel
            } else {
                showToast("当前已是最新版本 (\(UpdateChecker.currentVersion))")
            }
        } catch {
            showError(error.localizedDescription, title: "检查更新失败")
        }
    }
}
