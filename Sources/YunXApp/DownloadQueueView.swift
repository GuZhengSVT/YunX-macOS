// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import AppKit
import SwiftUI
import YunXCore

private enum DownloadEntry: Identifiable {
    case single(DownloadTaskSummary, sortTime: Int64)
    case folderGroup(key: String, tasks: [DownloadTaskSummary], sortTime: Int64)

    var id: String {
        switch self {
        case .single(let t, _): return "s:\(t.id)"
        case .folderGroup(let key, _, _): return "g:\(key)"
        }
    }

    var sortTime: Int64 {
        switch self {
        case .single(_, let t), .folderGroup(_, _, let t): return t
        }
    }
}

public struct DownloadQueueView: View {
    @ObservedObject public var model: AppModel

    @State private var expandedGroups: Set<String> = []
    @State private var deleteTarget: DownloadTaskSummary?
    @State private var deleteLocalFileOnSingle = false
    @State private var showDeleteAllConfirm = false
    @State private var deleteLocalFilesOnAll = false
    @State private var showTempPanel = false

    private var entries: [DownloadEntry] {
        var singles: [DownloadEntry] = []
        var grouped: [String: [DownloadTaskSummary]] = [:]
        for task in model.tasks {
            if let slash = task.fileName.firstIndex(of: "/") {
                let folder = String(task.fileName[..<slash])
                grouped[folder, default: []].append(task)
            } else {
                singles.append(.single(task, sortTime: task.createTime))
            }
        }
        for (key, list) in grouped {
            let maxTime = list.map(\.createTime).max() ?? 0
            singles.append(.folderGroup(key: key, tasks: list.sorted { $0.createTime > $1.createTime }, sortTime: maxTime))
        }
        return singles.sorted {
            if $0.sortTime != $1.sortTime { return $0.sortTime > $1.sortTime }
            return $0.id > $1.id
        }
    }

    private var hasAnyActive: Bool {
        model.tasks.contains { $0.status == .downloading || $0.status == .pending }
    }

    private var hasAnyPausedOrFailed: Bool {
        model.tasks.contains { $0.status == .paused || $0.status == .failed }
    }

    public var body: some View {
        VStack(spacing: 0) {
            batchBar
            Divider()

            if !model.tempItems.isEmpty {
                remoteTempDisclosureSection
                Divider()
            }

            if model.tasks.isEmpty {
                ContentUnavailableView(
                    "下载队列为空",
                    systemImage: "arrow.down.doc",
                    description: Text("解析链接或点击右上角「+ 新建」即可高速并发下载")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(entries) { entry in
                            switch entry {
                            case .single(let task, _):
                                taskCard(task, displayTitle: task.fileName)
                            case .folderGroup(let key, let list, _):
                                folderGroupCard(name: key, tasks: list)
                            }
                        }
                    }
                    .padding(16)
                }
            }
        }
        .alert(
            "删除下载任务",
            isPresented: .init(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } })
        ) {
            if deleteTarget?.status == .completed {
                Toggle("同时删除本地文件", isOn: $deleteLocalFileOnSingle)
            }
            Button("取消", role: .cancel) { deleteTarget = nil }
            Button("删除", role: .destructive) {
                if let t = deleteTarget {
                    let delFile = deleteLocalFileOnSingle
                    Task {
                        await model.downloadManager.remove(taskId: t.id, deleteLocalFile: delFile)
                        model.refreshTasks()
                        model.refreshTempItems()
                    }
                }
                deleteTarget = nil
            }
        } message: {
            Text(deleteTarget?.fileName ?? "")
        }
        .alert("确认清空全部任务？", isPresented: $showDeleteAllConfirm) {
            if model.tasks.contains(where: { $0.status == .completed }) {
                Toggle("同时删除已完成任务的本地文件", isOn: $deleteLocalFilesOnAll)
            }
            Button("取消", role: .cancel) {}
            Button("全部删除", role: .destructive) {
                let delLocal = deleteLocalFilesOnAll
                let allIds = model.tasks.map(\.id)
                Task {
                    for id in allIds {
                        await model.downloadManager.remove(taskId: id, deleteLocalFile: delLocal)
                    }
                    model.refreshTasks()
                    model.refreshTempItems()
                }
            }
        }
    }

    private var batchBar: some View {
        HStack(spacing: 10) {
            Text("下载队列 (\(model.tasks.count))")
                .font(.title2.weight(.semibold))
            Spacer()
            Button {
                model.downloadManager.resumeAll()
                model.refreshTasks()
            } label: {
                Label("全部继续", systemImage: "play.fill")
            }
            .disabled(!hasAnyPausedOrFailed)

            Button {
                Task {
                    await model.downloadManager.pauseAll()
                    model.refreshTasks()
                }
            } label: {
                Label("全部暂停", systemImage: "pause.fill")
            }
            .disabled(!hasAnyActive)

            Button(role: .destructive) {
                deleteLocalFilesOnAll = false
                showDeleteAllConfirm = true
            } label: {
                Label("清空全部", systemImage: "trash")
            }
            .disabled(model.tasks.isEmpty)

            Button {
                model.manualDownloadInitialUrl = ""
                model.showAddManualDownloadSheet = true
            } label: {
                Label("新建", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var remoteTempDisclosureSection: some View {
        let reviewCount = model.tempItems.filter { $0.cleanupState == .needsReview }.count
        let pendingCount = model.tempItems.filter { $0.cleanupState == .pending || $0.cleanupState == .failedRetryable }.count
        return DisclosureGroup(isExpanded: $showTempPanel) {
            VStack(spacing: 6) {
                ForEach(model.tempItems) { item in
                    HStack(spacing: 10) {
                        PlatformBadge.forCloud(item.platform)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.displayName.isEmpty ? item.remoteObjectId : item.displayName)
                                .font(.callout.weight(.medium))
                                .lineLimit(1)
                            HStack(spacing: 8) {
                                Text("清理状态：\(item.cleanupState.displayText)")
                                if !item.lastError.isEmpty {
                                    Text(item.lastError)
                                        .foregroundStyle(.orange)
                                        .lineLimit(1)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if item.cleanupState == .failedRetryable || item.cleanupState == .pending {
                            Button("重试清理") {
                                Task { await model.retryTempCleanup(item) }
                            }
                            .controlSize(.small)
                        }
                        if item.cleanupState == .needsReview {
                            Button("忽略并移除记录") {
                                model.dismissTempReview(item)
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .padding(.top, 6)
        } label: {
            HStack {
                Label("云端临时转存清理记录 (\(model.tempItems.count))", systemImage: "folder.badge.gearshape")
                    .font(.subheadline.weight(.medium))
                if reviewCount > 0 {
                    Text("\(reviewCount) 项需人工核查")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.15), in: Capsule())
                        .foregroundStyle(.orange)
                } else if pendingCount > 0 {
                    Text("\(pendingCount) 项待清理")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("立即回收") {
                    Task { await model.cleanupAllEligibleTempItems() }
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    private func folderGroupCard(name: String, tasks: [DownloadTaskSummary]) -> some View {
        let isExpanded = expandedGroups.contains(name)
        let doneCount = tasks.filter { $0.status == .completed }.count
        let anyMerging = tasks.contains { (model.statsById[$0.id]?.mergePercent ?? -1) >= 0 }
        let totalSum = tasks.reduce(Int64(0)) { $0 + max(0, $1.totalSize) }
        let dlSum = tasks.reduce(Int64(0)) { $0 + max(0, $1.downloadedSize) }

        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: isExpanded ? "folder.fill" : "folder")
                    .font(.title3)
                    .foregroundStyle(.yellow)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(name)
                            .font(.headline)
                            .lineLimit(model.fileNameLines)
                            .help(name)
                        Text("\(doneCount)/\(tasks.count)")
                            .font(.caption)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                        if anyMerging {
                            Text("合轨处理中")
                                .font(.caption2)
                                .foregroundStyle(.pink)
                        }
                    }
                    if totalSum > 0 {
                        ProgressView(value: Double(dlSum), total: Double(max(1, totalSum)))
                        Text("\(FormattingHelpers.formatBytes(dlSum)) / \(FormattingHelpers.formatBytes(totalSum))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .contentShape(Rectangle())
            .onTapGesture {
                if isExpanded { expandedGroups.remove(name) } else { expandedGroups.insert(name) }
            }

            if isExpanded {
                Divider()
                VStack(spacing: 8) {
                    ForEach(tasks) { t in
                        let shortName = t.fileName.dropFirst(name.count + 1)
                        taskCard(t, displayTitle: String(shortName))
                    }
                }
                .padding(10)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.15)))
    }

    private func taskCard(_ task: DownloadTaskSummary, displayTitle: String) -> some View {
        let stats = model.statsById[task.id]
        let isMagnet = task.platform == DownloadPlatform.magnet
        let mergePct = stats?.mergePercent ?? -1
        let isActive = task.status == .downloading || task.status == .pending

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                PlatformBadge.forDownloadPlatform(task.platform)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(displayTitle)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(model.fileNameLines)
                            .help(displayTitle)
                        statusPill(for: task, mergePercent: mergePct)
                    }

                    Text(subtitleText(task: task, stats: stats, isMagnet: isMagnet, mergePct: mergePct))
                        .font(.caption)
                        .foregroundStyle(task.status == .failed ? .red : .secondary)
                        .lineLimit(2)
                }

                Spacer()

                inlineButtons(for: task)
            }

            if task.status != .completed {
                if mergePct >= 0 {
                    ProgressView(value: Double(mergePct), total: 100.0)
                        .tint(.pink)
                } else if task.totalSize > 0 {
                    ProgressView(value: Double(task.downloadedSize), total: Double(task.totalSize))
                        .tint(task.status == .failed ? .red : .accentColor)
                } else if isActive {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
            }
        }
        .padding(12)
        .background(Color(nsColor: .textBackgroundColor).opacity(0.55), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.14)))
        .contextMenu {
            Button("复制下载链接") {
                guard let record = try? model.database.fetchTask(id: task.id) else {
                    model.showToast("读取下载链接失败")
                    return
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(record.url, forType: .string)
                model.showToast("已复制链接")
            }
            if task.status == .completed, !task.savePath.isEmpty {
                if let url = mediaURL(task) {
                    Button("打开媒体文件") { openMedia(url) }
                }
                Button("在 Finder 中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting(task.savedURLs)
                }
            }
            Button("重新下载") {
                Task {
                    let ok = await model.downloadManager.redownload(taskId: task.id)
                    model.refreshTasks()
                    if !ok {
                        model.showToast("无法直接重下该任务（链接可能已失效）")
                    }
                }
            }
            .disabled(isActive)
            Divider()
            Button("删除任务", role: .destructive) {
                deleteLocalFileOnSingle = false
                deleteTarget = task
            }
        }
    }

    @ViewBuilder
    private func statusPill(for task: DownloadTaskSummary, mergePercent: Int) -> some View {
        let label = mergePercent >= 0 ? "合轨 \(mergePercent)%" : task.status.displayText
        let color: Color = {
            if mergePercent >= 0 { return .pink }
            switch task.status {
            case .pending, .downloading: return .accentColor
            case .paused: return .orange
            case .completed: return .green
            case .failed: return .red
            }
        }()
        Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }

    private func subtitleText(task: DownloadTaskSummary, stats: DownloadStats?, isMagnet: Bool, mergePct: Int) -> String {
        if task.status == .failed {
            return task.errorMsg.isEmpty ? "下载失败" : task.errorMsg
        }
        if task.status == .completed {
            let sizeStr = task.totalSize > 0 ? FormattingHelpers.formatBytes(task.totalSize) : ""
            let spdStr = task.avgSpeed > 0 ? "均速 \(FormattingHelpers.formatSpeed(task.avgSpeed))" : ""
            return [spdStr, sizeStr, task.savePath].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        if mergePct >= 0 {
            return task.audioOnly ? "正在无损提取音频轨道… \(mergePct)%" : "正在无损封装 DASH 音视频 / 实况照片… \(mergePct)%"
        }
        if isMagnet && task.totalSize <= 0 {
            return "正在连接 DHT/Tracker 解析磁力元数据… 已下载 \(FormattingHelpers.formatBytes(task.downloadedSize))"
        }
        var parts: [String] = []
        if task.totalSize > 0 {
            parts.append("\(FormattingHelpers.formatBytes(task.downloadedSize)) / \(FormattingHelpers.formatBytes(task.totalSize))")
        } else {
            parts.append("已下载 \(FormattingHelpers.formatBytes(task.downloadedSize))")
        }
        if let stats, stats.speedBps > 0 {
            parts.append(FormattingHelpers.formatSpeed(stats.speedBps))
        }
        if let stats, stats.remainMillis > 0 {
            parts.append("剩余 \(FormattingHelpers.formatDuration(millis: stats.remainMillis))")
        }
        if let stats, stats.chunkCount > 1 {
            parts.append("\(stats.chunkCount) 线程")
        }
        return parts.joined(separator: " · ")
    }

    private func mediaURL(_ task: DownloadTaskSummary) -> URL? {
        guard let url = task.savedURLs.first, let kind = PreviewTypes.kind(of: url.lastPathComponent),
              kind != .text else { return nil }
        return url
    }

    private func openMedia(_ url: URL) {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true else {
            model.showError("找不到已下载的媒体文件，请检查保存位置。")
            return
        }
        if !NSWorkspace.shared.open(url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            model.showToast("没有可用的默认应用，已在 Finder 中显示文件")
        }
    }

    @ViewBuilder
    private func inlineButtons(for task: DownloadTaskSummary) -> some View {
        HStack(spacing: 6) {
            switch task.status {
            case .downloading, .pending:
                Button {
                    Task {
                        await model.downloadManager.pause(taskId: task.id)
                        model.refreshTasks()
                    }
                } label: { Image(systemName: "pause.circle") }
                .buttonStyle(.borderless)
                .help("暂停")

            case .paused, .failed:
                Button {
                    model.downloadManager.resume(taskId: task.id)
                    model.refreshTasks()
                } label: { Image(systemName: "play.circle") }
                .buttonStyle(.borderless)
                .help(task.status == .failed ? "重试" : "继续")

            case .completed:
                if !task.savePath.isEmpty {
                    if let url = mediaURL(task) {
                        Button("打开") { openMedia(url) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("用默认应用打开媒体文件")
                    }
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting(task.savedURLs)
                    } label: { Label("打开位置", systemImage: "folder") }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            Button {
                deleteLocalFileOnSingle = false
                deleteTarget = task
            } label: { Image(systemName: "trash") }
            .buttonStyle(.borderless)
            .help("删除任务")
        }
    }
}
