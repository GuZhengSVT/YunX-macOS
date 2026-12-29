// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (DownloadManager.kt)

import Foundation
import YunXCore

public protocol MagnetEngineBridge: Sendable {
    var isAvailable: Bool { get }
    func startIfNeeded(downloadDir: URL, maxRunning: Int) async throws
    func createTask(url: String, saveDir: URL, name: String) async throws -> String
    func taskStatus(engineTaskId: String) async throws -> MagnetEngineTaskStatus
    func taskDetail(engineTaskId: String) async throws -> MagnetEngineTaskDetail
    func pauseTask(engineTaskId: String) async throws
    func continueTask(engineTaskId: String) async throws
    func deleteTask(engineTaskId: String) async throws
    func updateMaxRunning(_ maxRunning: Int) async
}

public protocol HTTPDownloadEngineBridge: MagnetEngineBridge {
    func createTask(url: String, saveDir: URL, name: String, headers: [String: String], connections: Int) async throws -> String
}

public struct MagnetEngineTaskStatus: Sendable {
    public let status: String
    public let downloaded: Int64
    public let total: Int64
    public let speed: Int64
    public let errorMessage: String

    public init(status: String, downloaded: Int64, total: Int64, speed: Int64, errorMessage: String = "") {
        self.status = status
        self.downloaded = downloaded
        self.total = total
        self.speed = speed
        self.errorMessage = errorMessage
    }
}

public struct MagnetEngineTaskDetail: Sendable {
    public let name: String
    public let fileCount: Int
    public let isFolder: Bool

    public init(name: String, fileCount: Int, isFolder: Bool) {
        self.name = name
        self.fileCount = fileCount
        self.isFolder = isFolder
    }
}

/// 统一下载队列管理器（HTTP Range 分片并发 + 弹性区 + 慢连接抢占 + HLS + DASH 合轨 + 动图封装 + 磁力委托）
public final class DownloadManager: @unchecked Sendable {
    public static let rangeWorkersCapXunlei = 8
    public static let rangeIgnoredTolerance = 3
    public static let staggerCap = 8
    public static let staggerMs: UInt64 = 25
    public static let preemptTickMs: UInt64 = 5_000
    public static let preemptMinBps: Int64 = 12 * 1024
    public static let preemptMinAgeMs: Int64 = 15_000
    public static let preemptEndgameInflight = 3
    public static let preemptEndgameMinAgeMs: Int64 = 3_000
    public static let preemptMinRemain: Int64 = 128 * 1024
    public static let progressPersistIntervalMs: Int64 = 500
    public static let mergeProgressIntervalMs: Int64 = 300

    public let database: YunXDatabase
    public let settings: SettingsStore
    public let httpClient: HTTPClient
    public let tempCoordinator: TempTransferCoordinator?
    public let cacheBaseURL: URL

    private let speedLimiter: SpeedLimiter
    private let chunkDownloader: ChunkDownloader
    private let hlsDownloader: HlsDownloader
    private let inflightBudget = GlobalInflightBudget(capacity: 64)

    private struct ManagerState {
        var activeJobs: [Int64: Task<Void, Never>] = [:]
        var liveStats: [Int64: DownloadStats] = [:]
        var lastPersistAtMs: [Int64: Int64] = [:]
        var knownTaskSizes: [Int64: Int64] = [:]
    }
    private let state = LockedBox(ManagerState())

    public var magnetBridge: MagnetEngineBridge?
    public var tempCleaner: RemoteTempCleaner?
    public var onTasksChanged: (@Sendable () -> Void)?

    public init(
        database: YunXDatabase,
        settings: SettingsStore,
        httpClient: HTTPClient = .shared,
        tempCoordinator: TempTransferCoordinator? = nil,
        cacheBaseURL: URL? = nil
    ) {
        self.database = database
        self.settings = settings
        self.httpClient = httpClient
        self.tempCoordinator = tempCoordinator
        if let cacheBaseURL {
            self.cacheBaseURL = cacheBaseURL
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.cacheBaseURL = caches.appendingPathComponent("YunXDownloads", isDirectory: true)
        }
        let limiter = SpeedLimiter { settings.downloadSpeedLimitBps }
        self.speedLimiter = limiter
        self.chunkDownloader = ChunkDownloader(httpClient: httpClient, speedLimiter: limiter)
        self.hlsDownloader = HlsDownloader(httpClient: httpClient, speedLimiter: limiter)
    }

    public func performStartupRecovery() async {
        try? database.markInterruptedBuiltInTasksAsPaused()
        for directory in settings.activeDownloadDirectories {
            DownloadSaver.purgeStalePendingFiles(in: directory)
        }
        if let cleaner = tempCleaner, let tempCoordinator {
            _ = try? await tempCoordinator.reconcileOnStartup(cleaner: cleaner)
        }
        await resumeEngineSyncTasks()
        notifyChanged()
    }

    public func listTasks() throws -> [DownloadTaskRecord] {
        try database.fetchAllTasks()
    }

    public func stats(for taskId: Int64) -> DownloadStats {
        state.withLock { $0.liveStats[taskId] ?? DownloadStats() }
    }

    @discardableResult
    public func enqueue(
        url: String,
        fileName rawName: String = "",
        headers: [String: String] = [:],
        platform: String = "",
        expectedSize: Int64 = 0,
        fallbackUrl: String = "",
        altSources: [DownloadSource] = [],
        mergeAudioUrl: String = "",
        mergeAudioHeaders: [String: String] = [:],
        motionUrl: String = "",
        audioOnly: Bool = false,
        cleanupId: String = "",
        tempTransferId: Int64? = nil,
        baiduPlan: BaiduP2PPlan? = nil,
        startImmediately: Bool = true
    ) async throws -> Int64 {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let isMagnet = MagnetLink.isMagnet(trimmedURL)
        let actualPlatform = isMagnet ? DownloadPlatform.magnet : platform

        let initialName: String
        if !rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            initialName = rawName
        } else if isMagnet {
            initialName = MagnetLink.displayName(trimmedURL)
        } else {
            let tail = URL(string: trimmedURL)?.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            initialName = tail.isEmpty ? "download_\(Int64(Date().timeIntervalSince1970 * 1000))" : tail
        }
        let normalizedName = isMagnet ? initialName : DownloadFileNames.normalize(initialName)
        guard isMagnet || DownloadPathPolicy.sanitize(normalizedName) != nil else {
            throw YunXError.invalidArgument("下载路径包含无效的目录名")
        }

        var record = DownloadTaskRecord(
            url: trimmedURL,
            fallbackUrl: fallbackUrl,
            fileName: normalizedName,
            totalSize: max(0, expectedSize),
            status: .pending,
            requestHeadersJson: DownloadTaskRecord.encodeHeaders(headers),
            cleanupId: cleanupId,
            platform: actualPlatform,
            altSourcesJson: DownloadTaskRecord.encodeAltSources(altSources),
            mergeAudioUrl: mergeAudioUrl,
            mergeAudioHeadersJson: DownloadTaskRecord.encodeHeaders(mergeAudioHeaders),
            motionUrl: motionUrl,
            audioOnly: audioOnly,
            createTime: Int64(Date().timeIntervalSince1970 * 1000),
            tempTransferId: tempTransferId
        )

        if isMagnet && magnetBridge == nil {
            record.status = .failed
            record.errorMsg = "磁力引擎不可用（未检测到 YunXGopeedHelper）"
        }

        let id = try database.insertTask(record, baiduPlan: baiduPlan)
        if expectedSize > 0 {
            state.withLock { $0.knownTaskSizes[id] = expectedSize }
        }
        if let tempTransferId, let tempCoordinator {
            try? tempCoordinator.attachTaskId(itemId: tempTransferId, taskId: id)
        }
        notifyChanged()

        if startImmediately && record.status != .failed {
            start(taskId: id)
        }
        return id
    }

    public func start(taskId: Int64) {
        state.withLock { st in
            guard st.activeJobs[taskId] == nil else { return }
            st.activeJobs[taskId] = Task { [weak self] in
                guard let self else { return }
                await self.runTaskLifecycle(taskId: taskId)
            }
        }
    }

    public func pause(taskId: Int64) async {
        let job = state.withLock { $0.activeJobs[taskId] }
        job?.cancel()
        chunkDownloader.cancelCalls(taskId: taskId)
        if let job { _ = await job.value }

        if let task = try? database.fetchTask(id: taskId) {
            guard task.status != .completed && task.status != .failed else { return }
            if !task.engineTaskId.isEmpty, let bridge = magnetBridge {
                try? await bridge.pauseTask(engineTaskId: task.engineTaskId)
            }
            try? database.updateTaskStatus(id: taskId, status: .paused)
            if task.engineTaskId.isEmpty {
                let diskBytes = computeDiskResumedBytes(taskId: taskId)
                if diskBytes > task.downloadedSize {
                    try? database.updateTaskProgress(id: taskId, downloaded: diskBytes, total: task.totalSize)
                }
            }
            try? tempCoordinator?.markTaskUsage(taskId: taskId, usage: .pausedOrRetryable)
        }
        clearLiveStats(taskId: taskId)
        notifyChanged()
    }

    public func resume(taskId: Int64) {
        if let task = try? database.fetchTask(id: taskId), task.status == .paused || task.status == .failed {
            try? database.updateTaskStatus(id: taskId, status: .pending, errorMsg: "")
            if let tempCoordinator {
                try? tempCoordinator.markTaskUsage(taskId: taskId, usage: .activeDownload)
            }
            notifyChanged()
            start(taskId: taskId)
        }
    }

    public func pauseAll() async {
        guard let tasks = try? database.fetchTaskSummaries() else { return }
        for t in tasks where t.status == .downloading || t.status == .pending {
            await pause(taskId: t.id)
        }
    }

    public func resumeAll() {
        guard let tasks = try? database.fetchTaskSummaries() else { return }
        for t in tasks.reversed() where t.status == .paused || t.status == .failed {
            resume(taskId: t.id)
        }
    }

    public func remove(taskId: Int64, deleteLocalFile: Bool = false) async {
        chunkDownloader.cancelCalls(taskId: taskId)
        let job = state.withLock { $0.activeJobs[taskId] }
        job?.cancel()
        if let job { _ = await job.value }

        let task = try? database.fetchTask(id: taskId)
        if let task {
            if !task.engineTaskId.isEmpty, let bridge = magnetBridge {
                if !MagnetLink.isMagnet(task.url) {
                    try? await bridge.startIfNeeded(downloadDir: settings.downloadDirectoryURL, maxRunning: settings.maxConcurrentDownloads)
                }
                try? await bridge.deleteTask(engineTaskId: task.engineTaskId)
            }
            if deleteLocalFile && !task.savePath.isEmpty {
                DownloadSaver.deleteSavedItem(atPath: task.savePath)
                if !task.companionPath.isEmpty {
                    DownloadSaver.deleteSavedItem(atPath: task.companionPath)
                }
            }
        }
        try? FileManager.default.removeItem(at: chunkDir(taskId: taskId))

        if let tempCoordinator {
            try? tempCoordinator.markTaskUsage(taskId: taskId, usage: .deletedByUser)
            if let itemId = task?.tempTransferId, let cleaner = tempCleaner {
                _ = try? await tempCoordinator.cleanupIfEligible(itemId: itemId, cleaner: cleaner)
            }
        }

        try? database.deleteTask(id: taskId)
        state.withLock { st in
            st.liveStats.removeValue(forKey: taskId)
            st.lastPersistAtMs.removeValue(forKey: taskId)
            st.knownTaskSizes.removeValue(forKey: taskId)
        }
        notifyChanged()
    }

    public func redownload(taskId: Int64) async -> Bool {
        guard var task = try? database.fetchTask(id: taskId),
              task.status != .pending, task.status != .downloading else { return false }
        if !MagnetLink.isMagnet(task.url) && !task.url.lowercased().contains(".m3u") {
            let probe = await chunkDownloader.getTotalSize(urlString: task.url, headers: task.parsedHeaders)
            if probe == nil {
                return false
            }
        }
        if !task.engineTaskId.isEmpty && !MagnetLink.isMagnet(task.url) {
            guard let bridge = magnetBridge else { return false }
            do {
                try await bridge.startIfNeeded(downloadDir: settings.downloadDirectoryURL, maxRunning: settings.maxConcurrentDownloads)
                try await bridge.deleteTask(engineTaskId: task.engineTaskId)
            } catch { return false }
            task.engineTaskId = ""
        }
        try? FileManager.default.removeItem(at: chunkDir(taskId: taskId))
        task.status = .pending
        task.downloadedSize = 0
        task.errorMsg = ""
        task.savePath = ""
        task.companionPath = ""
        task.chunkCount = 0
        task.plannedTotalSize = 0
        try? database.updateTask(task)
        notifyChanged()
        start(taskId: taskId)
        return true
    }

    // MARK: - Task Execution Lifecycle

    private func runTaskLifecycle(taskId: Int64) async {
        defer {
            state.withLock { st in
                st.activeJobs.removeValue(forKey: taskId)
                st.liveStats.removeValue(forKey: taskId)
            }
            notifyChanged()
        }

        guard let initialTask = try? database.fetchTask(id: taskId) else { return }
        if initialTask.status == .completed { return }

        if MagnetLink.isMagnet(initialTask.url) {
            await runMagnetViaBridge(taskId: taskId)
            return
        }

        let maxRetries = settings.downloadRetryCount
        var attempt = 0
        while true {
            if Task.isCancelled { return }
            do {
                // 已在运行的引擎任务恢复轮询时占有原来的槽位。
                if initialTask.engineTaskId.isEmpty || initialTask.status != .downloading {
                    try await awaitConcurrencySlot(excluding: taskId)
                }
                try await runFileTask(taskId: taskId, retry: attempt)
                return
            } catch is CancellationError {
                return
            } catch let failure as SavedFileError {
                // 文件已落盘，禁止再自动重下。尽可能给出已保存的位置。
                try? database.updateTaskStatus(id: taskId, status: .failed, errorMsg: "文件已保存，记录完成状态失败。请检查 \(failure.path)")
                return
            } catch {
                if Task.isCancelled { return }
                attempt += 1
                if attempt > maxRetries {
                    try? database.updateTaskStatus(id: taskId, status: .failed, errorMsg: error.localizedDescription)
                    if let tempCoordinator {
                        try? tempCoordinator.markTaskUsage(taskId: taskId, usage: .pausedOrRetryable)
                    }
                    notifyChanged()
                    return
                }
                let delayNs = UInt64(1200 * attempt) * 1_000_000
                try? await Task.sleep(nanoseconds: delayNs)
            }
        }
    }

    private func awaitConcurrencySlot(excluding taskId: Int64) async throws {
        while true {
            try Task.checkCancellation()
            if try database.claimDownloadSlot(id: taskId, limit: settings.maxConcurrentDownloads) {
                return
            }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    private func runFileTask(taskId: Int64, retry: Int) async throws {
        guard var task = try database.fetchTask(id: taskId), task.status == .downloading else { return }
        if let tempCoordinator {
            try? tempCoordinator.markTaskUsage(taskId: taskId, usage: .activeDownload)
        }
        notifyChanged()

        let startWall = Date().timeIntervalSinceReferenceDate
        let headers = task.parsedHeaders

        if task.platform == DownloadPlatform.baidu, let plan = try database.baiduPlan(for: taskId) {
            let downloader = BaiduPeerDownloader(
                plan: plan, settings: settings.baiduP2P, cookie: headers["Cookie"] ?? "",
                client: httpClient, budget: inflightBudget, limiter: speedLimiter
            )
            let files = try await downloader.download(
                directory: chunkDir(taskId: taskId), workers: settings.downloadThreads(for: task.platform),
                cdnOnly: retry > 0
            ) { [weak self] done, bps, count in
                guard let self else { return }
                let eta = bps > 0 ? Int64(min(1e18, Double(plan.fileSize - done) / Double(bps) * 1000)) : -1
                self.updateLiveStats(taskId: taskId, stats: DownloadStats(speedBps: bps, remainMillis: eta, chunkCount: count))
                self.throttledPersistProgress(taskId: taskId, downloaded: done, total: plan.fileSize)
                self.notifyChanged()
            }
            task.chunkCount = files.count
            task.plannedTotalSize = plan.fileSize
            try finishMergingParts(task: &task, parts: files, expectedDigests: [:], expectedTotal: plan.fileSize, startWall: startWall)
            return
        }

        if task.audioOnly {
            try await runAudioOnlyTask(task: &task, headers: headers, startWall: startWall)
            return
        }
        if !task.mergeAudioUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try await runDashMergeTask(task: &task, headers: headers, startWall: startWall)
            return
        }
        if !task.motionUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try await runMotionPhotoTask(task: &task, headers: headers, startWall: startWall)
            return
        }
        if task.url.lowercased().contains(".m3u8") || task.url.lowercased().contains(".m3u") {
            try await runHlsTask(task: &task, headers: headers, startWall: startWall)
            return
        }

        if !task.engineTaskId.isEmpty || shouldUseGopeedHTTP(task) {
            guard let bridge = magnetBridge as? HTTPDownloadEngineBridge else {
                throw YunXError.unsupported("Gopeed 下载引擎不可用")
            }
            try await runGopeedHTTP(task: &task, bridge: bridge, startWall: startWall)
            return
        }

        var activeURL = task.url
        var probedSize = await chunkDownloader.getTotalSize(urlString: activeURL, headers: headers)
        if probedSize == nil && !task.fallbackUrl.isEmpty {
            activeURL = task.fallbackUrl
            probedSize = await chunkDownloader.getTotalSize(urlString: activeURL, headers: headers)
            if probedSize != nil {
                task.url = activeURL
                try? database.updateTask(task)
            }
        }
        if probedSize == nil {
            let cached = state.withLock { $0.knownTaskSizes[taskId] }
            if let cached, cached > 0 { probedSize = cached }
        }

        guard let total = probedSize, total > 0 else {
            try await runUnknownSizeStream(task: &task, url: activeURL, headers: headers, startWall: startWall)
            return
        }

        try await runChunkedDownload(task: &task, url: activeURL, headers: headers, total: total, startWall: startWall)
    }

    // MARK: - Range Chunked + Elastic + Slow Preemption

    private struct ChunkRunBox {
        var nextMainIndex = 0
        var inflightStates: [String: ChunkLiveState] = [:]
        var partDigests: [String: String] = [:]
        var rangeIgnoredCount = 0
        var fallbackToSingle = false
        var failedChunks: [(url: URL, start: Int64, end: Int64)] = []
        var elasticParts: [(start: Int64, url: URL)]
    }

    private func runChunkedDownload(
        task: inout DownloadTaskRecord,
        url: String,
        headers: [String: String],
        total: Int64,
        startWall: TimeInterval
    ) async throws {
        let taskId = task.id
        var threads = settings.downloadThreads(for: task.platform)
        let isXunlei = task.platform == DownloadPlatform.xunlei
            || (headers["User-Agent"]?.lowercased().contains("xunlei") ?? false)
            || url.lowercased().contains("xunlei")
        if isXunlei {
            threads = min(threads, Self.rangeWorkersCapXunlei)
        }
        let workers = min(threads, inflightBudget.capacity)
        let plan = ChunkPlan.plan(totalSize: total, threads: threads)

        let dir = chunkDir(taskId: taskId)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let planURL = dir.appendingPathComponent("plan.txt")
        let existingPlan = try? String(contentsOf: planURL, encoding: .utf8)
        if existingPlan != plan.signature {
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try plan.signature.write(to: planURL, atomically: true, encoding: .utf8)
        }
        task.chunkCount = plan.chunkCount
        task.plannedTotalSize = total
        task.totalSize = total
        try database.updateTaskPlan(id: taskId, chunkCount: plan.chunkCount, plannedTotal: total)

        let existingNames = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        var completedElastic: [(start: Int64, end: Int64, url: URL)] = []
        for name in existingNames {
            guard let (s, e) = ElasticAllocator.parseSegmentName(name) else { continue }
            let segURL = dir.appendingPathComponent(name)
            let expected = e - s + 1
            if chunkDownloader.fileSize(segURL) == expected {
                completedElastic.append((s, e, segURL))
            } else {
                try? FileManager.default.removeItem(at: segURL)
            }
        }
        completedElastic.sort { $0.start < $1.start }

        var resumeElasticNext = plan.elasticStart
        for seg in completedElastic where seg.start == resumeElasticNext {
            resumeElasticNext = seg.end + 1
        }

        let initDiskBytes = min(computeDiskResumedBytes(taskId: taskId), total)
        task.downloadedSize = initDiskBytes
        try? database.updateTaskProgress(id: taskId, downloaded: initDiskBytes, total: total)

        let speedRecorder = SpeedRecorder(initialBytes: initDiskBytes)
        let allocator = ElasticAllocator(
            elasticStart: plan.elasticStart,
            totalSize: total,
            defaultChunkSize: plan.chunkSize,
            workers: workers,
            speedProvider: { speedRecorder.currentSpeedBps() }
        )
        allocator.skipTo(resumeElasticNext)

        let sources = [DownloadSource(url: url, headers: headers)] + task.parsedAltSources
        let chunkSizeForRouting = max(1, plan.chunkSize)
        let sourceOf: @Sendable (Int64) -> DownloadSource = { offset in
            let idx = Int((offset / chunkSizeForRouting) % Int64(sources.count))
            return sources[idx]
        }

        let runState = LockedBox(ChunkRunBox(elasticParts: completedElastic.map { ($0.start, $0.url) }))

        let reportBytes: @Sendable (Int64) -> Void = { [weak self] delta in
            guard let self else { return }
            let (cumBytes, shouldEmit, bps) = speedRecorder.record(delta: delta)
            if shouldEmit {
                let remain = (bps > 0 && total > cumBytes) ? ((total - cumBytes) * 1000) / bps : -1
                self.updateLiveStats(taskId: taskId, stats: DownloadStats(speedBps: bps, remainMillis: remain, chunkCount: workers, mergePercent: -1))
                self.throttledPersistProgress(taskId: taskId, downloaded: min(cumBytes, total), total: total)
                self.notifyChanged()
            }
        }

        let preemptTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.preemptTickMs * 1_000_000)
                if Task.isCancelled { break }
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
                let snapshot = runState.withLock { Array($0.inflightStates) }
                guard !snapshot.isEmpty else { continue }

                let sampled = snapshot.map { (key, st) -> (key: String, state: ChunkLiveState, bytes: Int64, bps: Int64, ageMs: Int64) in
                    let s = st.sampleSpeed(nowMs: nowMs)
                    return (key, st, s.bytes, s.lastBps, s.elapsedMs)
                }
                let avgPerConn = speedRecorder.currentSpeedBps() / Int64(max(1, snapshot.count))
                let floorBps = max(Self.preemptMinBps, avgPerConn / 2)
                let endgame = snapshot.count <= Self.preemptEndgameInflight

                var preempted = 0
                for item in sampled.sorted(by: { $0.bps < $1.bps }) {
                    if preempted >= 2 { break }
                    if endgame {
                        guard item.ageMs >= Self.preemptEndgameMinAgeMs else { continue }
                    } else {
                        guard item.ageMs >= Self.preemptMinAgeMs else { continue }
                        if item.state.totalExpected > 0, (item.state.totalExpected - item.bytes) < Self.preemptMinRemain {
                            continue
                        }
                    }
                    guard item.bps < floorBps else { continue }
                    if item.state.markPreempted(nowMs: nowMs) {
                        self.chunkDownloader.cancelChunkCall(taskId: taskId, chunkKey: item.key)
                        preempted += 1
                    }
                }
            }
        }
        defer { preemptTask.cancel() }

        await withTaskGroup(of: Void.self) { group in
            for workerIdx in 0..<workers {
                group.addTask {
                    if workerIdx > 0 {
                        let delayMs = UInt64(min(workerIdx, Self.staggerCap)) * Self.staggerMs
                        try? await Task.sleep(nanoseconds: delayMs * 1_000_000)
                    }
                    while !Task.isCancelled {
                        let claimed: (idx: Int, stop: Bool) = runState.withLock { rs in
                            let stop = rs.fallbackToSingle
                            let idx = rs.nextMainIndex
                            if !stop && idx < plan.mainPoolCount {
                                rs.nextMainIndex += 1
                            }
                            return (idx, stop)
                        }
                        if claimed.stop { break }

                        let range: (start: Int64, end: Int64)
                        let partURL: URL
                        let isElastic: Bool
                        if claimed.idx < plan.mainPoolCount, let r = plan.mainPoolRange(index: claimed.idx) {
                            range = r
                            partURL = dir.appendingPathComponent("part_\(claimed.idx)")
                            isElastic = false
                        } else if let er = allocator.nextSegment() {
                            range = er
                            partURL = dir.appendingPathComponent("seg_\(er.start)_\(er.end).part")
                            isElastic = true
                            runState.withLock { $0.elasticParts.append((er.start, partURL)) }
                        } else {
                            break
                        }

                        let src = sourceOf(range.start)
                        let live = ChunkLiveState(start: range.start, end: range.end, initialBytes: self.chunkDownloader.fileSize(partURL))
                        let chunkKey = String(range.start)
                        runState.withLock { $0.inflightStates[chunkKey] = live }

                        let res: (result: ChunkResult, sha256Hex: String?) = (try? await self.inflightBudget.withPermit {
                            await self.chunkDownloader.downloadChunk(
                                taskId: taskId,
                                urlString: src.url,
                                start: range.start,
                                end: range.end,
                                partURL: partURL,
                                headers: src.headers,
                                liveState: live,
                                onBytes: reportBytes
                            )
                        }) ?? (.failed, nil)

                        runState.withLock { rs in
                            rs.inflightStates.removeValue(forKey: chunkKey)
                            switch res.result {
                            case .ok:
                                if let hex = res.sha256Hex {
                                    rs.partDigests[partURL.lastPathComponent] = hex
                                }
                            case .rangeIgnored:
                                rs.rangeIgnoredCount += 1
                                if rs.rangeIgnoredCount >= Self.rangeIgnoredTolerance {
                                    rs.fallbackToSingle = true
                                }
                                if !isElastic || self.chunkDownloader.fileSize(partURL) > 0 {
                                    rs.failedChunks.append((partURL, range.start, range.end))
                                }
                            case .failed:
                                rs.failedChunks.append((partURL, range.start, range.end))
                            }
                        }
                    }
                }
            }
        }
        try Task.checkCancellation()

        let retryList = runState.withLock { rs -> [(url: URL, start: Int64, end: Int64)] in
            guard !rs.fallbackToSingle && !rs.failedChunks.isEmpty else { return [] }
            let list = rs.failedChunks
            rs.failedChunks.removeAll()
            return list
        }
        if !retryList.isEmpty {
            await withTaskGroup(of: Void.self) { group in
                for item in retryList {
                    group.addTask {
                        let src = sourceOf(item.start)
                        let live = ChunkLiveState(start: item.start, end: item.end, initialBytes: self.chunkDownloader.fileSize(item.url))
                        let res: (result: ChunkResult, sha256Hex: String?) = (try? await self.inflightBudget.withPermit {
                            await self.chunkDownloader.downloadChunk(
                                taskId: taskId,
                                urlString: src.url,
                                start: item.start,
                                end: item.end,
                                partURL: item.url,
                                headers: src.headers,
                                liveState: live,
                                onBytes: reportBytes
                            )
                        }) ?? (.failed, nil)
                        runState.withLock { rs in
                            if res.result == .ok, let hex = res.sha256Hex {
                                rs.partDigests[item.url.lastPathComponent] = hex
                            } else {
                                if res.result == .rangeIgnored { rs.fallbackToSingle = true }
                                rs.failedChunks.append(item)
                            }
                        }
                    }
                }
            }
        }
        try Task.checkCancellation()

        let finalSnapshot = runState.get()
        if finalSnapshot.fallbackToSingle || !finalSnapshot.failedChunks.isEmpty {
            let singleURL = dir.appendingPathComponent("full_single.bin")
            let ok = try await chunkDownloader.downloadFull(
                taskId: taskId,
                urlString: url,
                targetURL: singleURL,
                headers: headers,
                expectedTotal: total,
                onBytes: reportBytes
            )
            guard ok else {
                throw YunXError.network("单流回退下载失败")
            }
            try finishMergingParts(
                task: &task,
                parts: [singleURL],
                expectedDigests: [:],
                expectedTotal: total,
                startWall: startWall
            )
            return
        }

        var orderedParts = [URL]()
        for i in 0..<plan.mainPoolCount {
            let p = dir.appendingPathComponent("part_\(i)")
            guard FileManager.default.fileExists(atPath: p.path), chunkDownloader.fileSize(p) > 0 else {
                throw YunXError.network("缺失分片 part_\(i)")
            }
            orderedParts.append(p)
        }
        let sortedElastic = finalSnapshot.elasticParts
            .filter { FileManager.default.fileExists(atPath: $0.url.path) && chunkDownloader.fileSize($0.url) > 0 }
            .sorted { $0.start < $1.start }
        orderedParts.append(contentsOf: sortedElastic.map(\.url))

        try finishMergingParts(
            task: &task,
            parts: orderedParts,
            expectedDigests: finalSnapshot.partDigests,
            expectedTotal: total,
            startWall: startWall
        )
    }

    private func destination(for name: String, paired: Bool = false) throws -> DownloadDestination {
        let base = settings.downloadDirectory(for: name, paired: paired)
        do {
            return try DownloadSaver.prepareDestination(baseDir: base, relativeFileName: name)
        } catch let error as CocoaError where base != settings.downloadDirectoryURL && error.code == .fileWriteNoPermission {
            DiagnosticLog.shared.warn(.download, "无法写入媒体目录，已改用下载目录")
            return try DownloadSaver.prepareDestination(baseDir: settings.downloadDirectoryURL, relativeFileName: name)
        }
    }

    private func finishMergingParts(
        task: inout DownloadTaskRecord,
        parts: [URL],
        expectedDigests: [String: String],
        expectedTotal: Int64,
        startWall: TimeInterval
    ) throws {
        guard let first = parts.first else {
            throw YunXError.network("无可合并的数据分片")
        }
        let correctedName = MediaTypeSniffer.correctImageName(firstPartURL: first, fileName: task.fileName)
        let dest = try destination(for: correctedName)
        let taskId = task.id
        let lastEmitAt = LockedBox<Int64>(0)

        updateLiveStats(taskId: taskId, stats: DownloadStats(speedBps: 0, remainMillis: 0, chunkCount: 0, mergePercent: 0))
        notifyChanged()

        do {
            let logDigest: ((String) -> Void)? = settings.diagnosticMode && settings.fullFileSha256 ? { digest in
                DiagnosticLog.shared.info(.download, "任务 \(taskId) SHA-256=\(digest)")
            } : nil
            let written = try chunkDownloader.mergeChunksToDestination(
                parts: parts,
                expectedDigests: expectedDigests,
                destinationURL: dest.stagingURL,
                onFullDigest: logDigest
            ) { [weak self] doneBytes in
                guard let self, expectedTotal > 0 else { return }
                let now = Int64(Date().timeIntervalSince1970 * 1000)
                let shouldEmit = lastEmitAt.withLock { last -> Bool in
                    if (now - last) >= Self.mergeProgressIntervalMs || doneBytes >= expectedTotal {
                        last = now
                        return true
                    }
                    return false
                }
                if shouldEmit {
                    let pct = min(100, max(0, Int((doneBytes * 100) / expectedTotal)))
                    self.updateLiveStats(taskId: taskId, stats: DownloadStats(speedBps: 0, remainMillis: 0, chunkCount: 0, mergePercent: pct))
                    self.notifyChanged()
                }
            }
            if expectedTotal > 0 && written != expectedTotal {
                throw YunXError.server(code: "SIZE_MISMATCH", message: "合并大小不匹配: 期望 \(expectedTotal)，实际 \(written)")
            }
            let savedURL = try dest.commit()
            task.fileName = correctedName
            try completeSavedTask(&task, url: savedURL, bytes: written, startWall: startWall)
        } catch {
            dest.abort()
            throw error
        }
    }

    private func runUnknownSizeStream(
        task: inout DownloadTaskRecord,
        url: String,
        headers: [String: String],
        startWall: TimeInterval
    ) async throws {
        let dir = chunkDir(taskId: task.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tempFile = dir.appendingPathComponent("single_unknown.bin")
        let speedRecorder = SpeedRecorder(initialBytes: 0)
        let taskId = task.id

        let ok = try await chunkDownloader.downloadFull(
            taskId: taskId,
            urlString: url,
            targetURL: tempFile,
            headers: headers,
            expectedTotal: -1
        ) { [weak self] delta in
            guard let self else { return }
            let (cum, emit, bps) = speedRecorder.record(delta: delta)
            if emit {
                self.updateLiveStats(taskId: taskId, stats: DownloadStats(speedBps: bps, remainMillis: -1, chunkCount: 1, mergePercent: -1))
                self.throttledPersistProgress(taskId: taskId, downloaded: cum, total: 0)
                self.notifyChanged()
            }
        }
        guard ok else { throw YunXError.network("下载失败") }
        let actualSize = chunkDownloader.fileSize(tempFile)
        try finishMergingParts(task: &task, parts: [tempFile], expectedDigests: [:], expectedTotal: actualSize, startWall: startWall)
    }

    private func runHlsTask(task: inout DownloadTaskRecord, headers: [String: String], startWall: TimeInterval) async throws {
        let dest = try destination(for: task.fileName)
        let taskId = task.id
        do {
            let written = try await hlsDownloader.download(
                urlString: task.url,
                headers: headers,
                destinationURL: dest.stagingURL
            ) { [weak self] doneSeg, totalSeg in
                self?.throttledPersistProgress(taskId: taskId, downloaded: doneSeg, total: totalSeg)
                self?.notifyChanged()
            }
            let savedURL = try dest.commit()
            try completeSavedTask(&task, url: savedURL, bytes: written, startWall: startWall)
        } catch {
            dest.abort()
            throw error
        }
    }

    private func runDashMergeTask(task: inout DownloadTaskRecord, headers: [String: String], startWall: TimeInterval) async throws {
        let taskId = task.id
        let workDir = chunkDir(taskId: taskId).appendingPathComponent("dash", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let videoTemp = workDir.appendingPathComponent("video.mp4")
        let audioTemp = workDir.appendingPathComponent("audio.m4a")

        try await streamUrlToFile(taskId: taskId, url: task.url, headers: headers, destURL: videoTemp)
        try await streamUrlToFile(taskId: taskId, url: task.mergeAudioUrl, headers: task.parsedAudioHeaders.isEmpty ? headers : task.parsedAudioHeaders, destURL: audioTemp)

        let dest = try destination(for: task.fileName)
        updateLiveStats(taskId: taskId, stats: DownloadStats(mergePercent: 0))
        notifyChanged()

        do {
            let ok = try await DashMuxer.mux(videoURL: videoTemp, audioURL: audioTemp, outputURL: dest.stagingURL) { [weak self] pct in
                self?.updateLiveStats(taskId: taskId, stats: DownloadStats(mergePercent: pct))
                self?.notifyChanged()
            }
            guard ok else { throw YunXError.server(code: "DASH", message: "音视频合轨失败") }
            let savedURL = try dest.commit()
            let written = chunkDownloader.fileSize(savedURL)
            try completeSavedTask(&task, url: savedURL, bytes: written, startWall: startWall)
        } catch {
            dest.abort()
            throw error
        }
    }

    private func runMotionPhotoTask(task: inout DownloadTaskRecord, headers: [String: String], startWall: TimeInterval) async throws {
        let taskId = task.id
        let workDir = chunkDir(taskId: taskId).appendingPathComponent("motion", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let stillTemp = workDir.appendingPathComponent("still.img")
        let rawMotionTemp = workDir.appendingPathComponent("motion.mov")
        let mp4MotionTemp = workDir.appendingPathComponent("motion.mp4")

        try await streamUrlToFile(taskId: taskId, url: task.url, headers: headers, destURL: stillTemp)
        try await streamUrlToFile(taskId: taskId, url: task.motionUrl, headers: headers, destURL: rawMotionTemp)

        let remuxed = (try? await DashMuxer.remuxToMp4(inputURL: rawMotionTemp, outputURL: mp4MotionTemp)) ?? false
        let finalMotion = remuxed ? mp4MotionTemp : rawMotionTemp

        try Task.checkCancellation()
        task.fileName = (task.fileName as NSString).deletingPathExtension + ".jpg"
        let paired = settings.vivoMotionPair
        let dest = try destination(for: task.fileName, paired: paired)
        defer { dest.abort() }
        let savedURL: URL
        var written: Int64 = 0
        if paired {
            let video = dest.stagingURL.deletingPathExtension().appendingPathExtension("mp4")
            defer { try? FileManager.default.removeItem(at: video) }
            try MotionPhotoWriter.writeVivoPair(stillURL: stillTemp, motionURL: finalMotion,
                                                imageOutput: dest.stagingURL, videoOutput: video)
            let pair = try dest.commitPair(video: video)
            savedURL = pair.image
            task.companionPath = pair.video.path
            written = chunkDownloader.fileSize(pair.video)
        } else {
            guard MotionPhotoWriter.write(stillURL: stillTemp, motionURL: finalMotion, outputURL: dest.stagingURL) else {
                throw YunXError.server(code: "MOTION", message: "动态照片合成失败")
            }
            savedURL = try dest.commit()
        }
        written += chunkDownloader.fileSize(savedURL)
        try completeSavedTask(&task, url: savedURL, bytes: written, startWall: startWall)
    }

    private func runAudioOnlyTask(task: inout DownloadTaskRecord, headers: [String: String], startWall: TimeInterval) async throws {
        let taskId = task.id
        let workDir = chunkDir(taskId: taskId).appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let dest = try destination(for: task.fileName)
        do {
            if !task.mergeAudioUrl.isEmpty {
                try await streamUrlToFile(
                    taskId: taskId,
                    url: task.mergeAudioUrl,
                    headers: task.parsedAudioHeaders.isEmpty ? headers : task.parsedAudioHeaders,
                    destURL: dest.stagingURL
                )
            } else {
                let rawVideo = workDir.appendingPathComponent("source.mp4")
                if task.url.lowercased().contains(".m3u8") || task.url.lowercased().contains(".m3u") {
                    _ = try await hlsDownloader.download(urlString: task.url, headers: headers, destinationURL: rawVideo) { _, _ in }
                } else {
                    try await streamUrlToFile(taskId: taskId, url: task.url, headers: headers, destURL: rawVideo)
                }
                let ok = try await AudioExtractor.extract(inputURL: rawVideo, outputURL: dest.stagingURL) { [weak self] pct in
                    self?.updateLiveStats(taskId: taskId, stats: DownloadStats(mergePercent: pct))
                    self?.notifyChanged()
                }
                guard ok else { throw YunXError.server(code: "AUDIO", message: "未找到可提取的音频轨道") }
            }
            let savedURL = try dest.commit()
            let written = chunkDownloader.fileSize(savedURL)
            try completeSavedTask(&task, url: savedURL, bytes: written, startWall: startWall)
        } catch {
            dest.abort()
            throw error
        }
    }

    private func streamUrlToFile(taskId: Int64, url: String, headers: [String: String], destURL: URL) async throws {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let existing = chunkDownloader.fileSize(destURL)
            if existing > 0 {
                let res = await chunkDownloader.downloadChunk(
                    taskId: taskId,
                    urlString: url,
                    start: existing,
                    end: Int64.max,
                    partURL: destURL,
                    headers: headers,
                    liveState: nil,
                    onBytes: { _ in }
                )
                if res.result == .ok { return }
                try? FileManager.default.removeItem(at: destURL)
            }
            let ok = try await chunkDownloader.downloadFull(
                taskId: taskId,
                urlString: url,
                targetURL: destURL,
                headers: headers,
                expectedTotal: -1,
                onBytes: { _ in }
            )
            if ok { return }
            attempt += 1
            if attempt >= 3 {
                throw YunXError.network("流式下载失败: \(LogRedactor.url(url))")
            }
            try await Task.sleep(nanoseconds: UInt64(1200 * attempt) * 1_000_000)
        }
    }

    // 保留现有分片计划和带账号凭据的请求，避免把登录信息另外写入引擎数据库。
    func shouldUseGopeedHTTP(_ task: DownloadTaskRecord) -> Bool {
        guard settings.gopeedHTTPEnabled, !settings.proxyEnabled, settings.downloadSpeedLimitBps == 0,
              let bridge = magnetBridge as? HTTPDownloadEngineBridge, bridge.isAvailable,
              task.chunkCount == 0, task.plannedTotalSize == 0, task.downloadedSize == 0,
              !task.audioOnly, task.motionUrl.isEmpty, task.mergeAudioUrl.isEmpty,
              task.fallbackUrl.isEmpty, task.parsedAltSources.isEmpty,
              task.platform != DownloadPlatform.github,
              !(task.platform == DownloadPlatform.baidu && settings.baiduP2P.enabled),
              let url = URL(string: task.url), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host != nil, url.user == nil, url.password == nil,
              !task.url.lowercased().contains(".m3u") else { return false }
        let allowed = ["user-agent", "referer", "accept", "accept-language", "origin"]
        return task.parsedHeaders.keys.allSatisfy { allowed.contains($0.lowercased()) }
    }

    private func runGopeedHTTP(
        task: inout DownloadTaskRecord, bridge: HTTPDownloadEngineBridge, startWall: TimeInterval
    ) async throws {
        let taskId = task.id
        try await bridge.startIfNeeded(downloadDir: settings.downloadDirectoryURL, maxRunning: settings.maxConcurrentDownloads)
        try Task.checkCancellation()
        // 引擎只写独立暂存目录。最终文件沿用内置下载器的格式识别、重名避让、统计与清理。
        let folder = chunkDir(taskId: taskId).appendingPathComponent("gopeed", isDirectory: true)
        let file = folder.appendingPathComponent("payload.bin")
        if task.engineTaskId.isEmpty {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let connections = settings.downloadThreads(for: task.platform)
            // 暂停和删除需等创建请求返回并写回 ID，才能找到新建的引擎任务。
            let id = try await Task { [url = task.url, headers = task.parsedHeaders] in
                try await bridge.createTask(url: url, saveDir: folder, name: file.lastPathComponent,
                                            headers: headers, connections: connections)
            }.value
            do {
                try database.updateTaskEngineId(id: taskId, engineTaskId: id)
            } catch {
                try? await bridge.deleteTask(engineTaskId: id)
                throw error
            }
            task.engineTaskId = id
        } else {
            let status = try await bridge.taskStatus(engineTaskId: task.engineTaskId)
            if status.status == "pause" || status.status == "error" {
                try await bridge.continueTask(engineTaskId: task.engineTaskId)
            }
        }

        let engineID = task.engineTaskId
        while true {
            try Task.checkCancellation()
            let progress = try await bridge.taskStatus(engineTaskId: engineID)
            try Task.checkCancellation()
            switch progress.status {
            case "done":
                let bytes = chunkDownloader.fileSize(file)
                let expected = progress.total > 0 ? progress.total : task.totalSize
                guard bytes > 0, expected <= 0 || expected == bytes else {
                    throw YunXError.network("Gopeed 暂存文件缺失或大小不符，请重新下载")
                }
                task.engineTaskId = ""
                try finishMergingParts(task: &task, parts: [file], expectedDigests: [:],
                                       expectedTotal: bytes, startWall: startWall)
                try? await bridge.deleteTask(engineTaskId: engineID)
                return
            case "error":
                throw YunXError.network(progress.errorMessage.isEmpty ? "Gopeed 下载失败" : LogRedactor.line(progress.errorMessage))
            case "pause":
                try database.updateTaskStatus(id: taskId, status: .paused)
                try? tempCoordinator?.markTaskUsage(taskId: taskId, usage: .pausedOrRetryable)
                return
            default:
                let total = progress.total > 0 ? progress.total : task.totalSize
                updateLiveStats(taskId: taskId, stats: DownloadStats(speedBps: progress.speed, remainMillis: -1, chunkCount: 1))
                throttledPersistProgress(taskId: taskId, downloaded: progress.downloaded, total: total)
                notifyChanged()
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func runMagnetViaBridge(taskId: Int64) async {
        guard let bridge = magnetBridge else {
            try? database.updateTaskStatus(id: taskId, status: .failed, errorMsg: "磁力引擎不可用")
            notifyChanged()
            return
        }
        do {
            guard var task = try database.fetchTask(id: taskId) else { return }
            try await bridge.startIfNeeded(downloadDir: settings.downloadDirectoryURL, maxRunning: settings.maxConcurrentDownloads)
            if task.engineTaskId.isEmpty {
                let saveDir = settings.downloadDirectoryURL
                try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
                let engineId = try await bridge.createTask(url: task.url, saveDir: saveDir, name: "")
                task.engineTaskId = engineId
                task.status = .pending
                try database.updateTask(task)
                notifyChanged()
            } else {
                try? await bridge.continueTask(engineTaskId: task.engineTaskId)
            }

            while !Task.isCancelled {
                guard let latest = try database.fetchTask(id: taskId) else { return }
                let st = try await bridge.taskStatus(engineTaskId: latest.engineTaskId)
                let mappedStatus: DownloadStatus
                switch st.status {
                case "wait": mappedStatus = .pending
                case "running": mappedStatus = .downloading
                case "pause": mappedStatus = .paused
                case "done": mappedStatus = .completed
                case "error": mappedStatus = .failed
                default: mappedStatus = .downloading
                }

                updateLiveStats(taskId: taskId, stats: DownloadStats(speedBps: st.speed, remainMillis: -1, chunkCount: 1))
                if mappedStatus == .completed {
                    let detail = try? await bridge.taskDetail(engineTaskId: latest.engineTaskId)
                    var finished = latest
                    finished.status = .completed
                    finished.downloadedSize = st.downloaded > 0 ? st.downloaded : st.total
                    finished.totalSize = st.total > 0 ? st.total : finished.downloadedSize
                    if let detail, !detail.name.isEmpty, DownloadPathPolicy.sanitize(detail.name) != nil,
                       DownloadPathPolicy.isContained(base: settings.downloadDirectoryURL,
                            candidate: settings.downloadDirectoryURL.appendingPathComponent(detail.name)) {
                        finished.fileName = detail.name
                        finished.savePath = settings.downloadDirectoryURL.appendingPathComponent(detail.name).path
                    }
                    try database.updateTask(finished)
                    notifyChanged()
                    return
                } else if mappedStatus == .failed {
                    try database.updateTaskStatus(id: taskId, status: .failed, errorMsg: st.errorMessage.isEmpty ? "磁力任务失败" : st.errorMessage)
                    notifyChanged()
                    return
                } else if mappedStatus == .paused {
                    try database.updateTaskStatus(id: taskId, status: .paused, errorMsg: "")
                    try database.updateTaskProgress(id: taskId, downloaded: st.downloaded, total: st.total)
                    notifyChanged()
                    return
                } else {
                    try database.updateTaskStatus(id: taskId, status: mappedStatus, errorMsg: "")
                    try database.updateTaskProgress(id: taskId, downloaded: st.downloaded, total: st.total)
                    notifyChanged()
                }
                try await Task.sleep(nanoseconds: 700_000_000)
            }
        } catch is CancellationError {
            return
        } catch {
            try? database.updateTaskStatus(id: taskId, status: .failed, errorMsg: error.localizedDescription)
            notifyChanged()
        }
    }

    private func resumeEngineSyncTasks() async {
        guard magnetBridge != nil,
              let tasks = try? database.fetchSyncableEngineTasks(),
              !tasks.isEmpty else { return }
        for t in tasks where t.status == .downloading || t.status == .pending {
            start(taskId: t.id)
        }
    }

    private func chunkDir(taskId: Int64) -> URL {
        cacheBaseURL.appendingPathComponent("download_tmp/\(taskId)", isDirectory: true)
    }

    private func computeDiskResumedBytes(taskId: Int64) -> Int64 {
        let dir = chunkDir(taskId: taskId)
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return 0 }
        var sum: Int64 = 0
        for item in items {
            if item.hasPrefix("part_") || (item.hasPrefix("seg_") && item.hasSuffix(".part")) {
                sum += chunkDownloader.fileSize(dir.appendingPathComponent(item))
            }
        }
        return sum
    }

    private func updateLiveStats(taskId: Int64, stats: DownloadStats) {
        state.withLock { $0.liveStats[taskId] = stats }
    }

    private func clearLiveStats(taskId: Int64) {
        state.withLock { $0.liveStats.removeValue(forKey: taskId) }
    }

    private func throttledPersistProgress(taskId: Int64, downloaded: Int64, total: Int64) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let shouldWrite = state.withLock { st -> Bool in
            let last = st.lastPersistAtMs[taskId] ?? 0
            if (now - last) >= Self.progressPersistIntervalMs || (total > 0 && downloaded >= total) {
                st.lastPersistAtMs[taskId] = now
                return true
            }
            return false
        }
        if shouldWrite {
            try? database.updateTaskProgress(id: taskId, downloaded: downloaded, total: total)
        }
    }

    private struct SavedFileError: Error { let path: String }

    // commit 成功后同步写回终态。中途没有可被暂停打断的异步操作。
    private func completeSavedTask(_ task: inout DownloadTaskRecord, url: URL, bytes: Int64, startWall: TimeInterval) throws {
        let elapsed = max(0.05, Date().timeIntervalSinceReferenceDate - startWall)
        task.totalSize = bytes
        task.downloadedSize = bytes
        task.status = .completed
        task.savePath = url.path
        task.avgSpeed = Int64(Double(bytes) / elapsed)
        task.errorMsg = ""
        do {
            try database.updateTask(task)
        } catch {
            throw SavedFileError(path: url.path)
        }
        try? FileManager.default.removeItem(at: chunkDir(taskId: task.id))
        if task.platform == DownloadPlatform.baidu { try? database.clearBaiduPlan(for: task.id) }
        if let tempCoordinator {
            try? tempCoordinator.markTaskUsage(taskId: task.id, usage: .completed)
            if let itemId = task.tempTransferId, let cleaner = tempCleaner {
                Task {
                    _ = try? await tempCoordinator.cleanupIfEligible(itemId: itemId, cleaner: cleaner)
                }
            }
        }
        notifyChanged()
    }

    private func notifyChanged() {
        onTasksChanged?()
    }
}
