// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import YunXCore
import YunXEngine
import YunXPlatforms

public struct AccountHubView: View {
    @ObservedObject public var model: AppModel
    @State private var showSortSheet = false
    @State private var manageCloudPlatform: CloudPlatform?
    @State private var manageVideoPlatform: VideoPlatform?
    @State private var hideUnlogged: Bool = false
    @State private var orderedCloud: [CloudPlatform] = []

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerBar
                cloudSection
                videoSection
            }
            .padding(20)
            .frame(maxWidth: 1000, alignment: .leading)
        }
        .onAppear { syncPrefs() }
        .task {
            if model.quotas.isEmpty {
                await model.loadAllQuotas()
            }
        }
        .sheet(isPresented: $showSortSheet) {
            DriveSortSheet(model: model, onChanged: { syncPrefs() })
        }
        .sheet(item: $manageCloudPlatform) { plat in
            CloudAccountManageSheet(model: model, platform: plat)
        }
        .sheet(item: $manageVideoPlatform) { plat in
            VideoAccountManageSheet(model: model, platform: plat)
        }
    }

    private func syncPrefs() {
        hideUnlogged = model.settings.hideUnloggedDrives
        orderedCloud = model.settings.driveAccountOrder
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("网盘与视频账号")
                    .font(.title2.weight(.semibold))
                Text("支持每平台多账号切换、容量配额查看以及 .yunx 备份导入导出")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                model.pendingBackupFileText = nil
                model.showAuthBackupSheet = true
            } label: {
                Label("导入 / 导出 .yunx", systemImage: "key.horizontal")
            }
            .buttonStyle(.bordered)

            Button {
                showSortSheet = true
            } label: {
                Label("排序与隐藏", systemImage: "line.3.horizontal.decrease.circle")
            }
            .buttonStyle(.bordered)

            Button {
                Task { await model.loadAllQuotas() }
            } label: {
                Label(model.loadingQuotas ? "刷新中…" : "刷新配额", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.loadingQuotas)
        }
    }

    private var cloudSection: some View {
        let displayed = orderedCloud.filter { plat in
            guard hideUnlogged else { return true }
            return !(model.cloudAccounts[plat] ?? []).isEmpty
        }
        let hiddenCount = orderedCloud.count - displayed.count

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("网盘与 GitHub")
                    .font(.headline)
                if hiddenCount > 0 {
                    Text("已隐藏 \(hiddenCount) 个未登录平台")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 290), spacing: 12)], spacing: 12) {
                ForEach(displayed) { plat in
                    cloudCard(for: plat)
                }
                if !hideUnlogged || (model.githubToken != nil && !(model.githubToken?.isEmpty ?? true)) {
                    githubCard
                }
            }
        }
    }

    private func cloudCard(for platform: CloudPlatform) -> some View {
        let accounts = model.cloudAccounts[platform] ?? []
        let primary = accounts.first
        let isLogged = primary != nil
        let quota = model.quotas[platform]

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                PlatformBadge.forCloud(platform, dimmed: !isLogged)
                VStack(alignment: .leading, spacing: 2) {
                    Text(platform.displayName)
                        .font(.headline)
                    if let primary {
                        Text(primary.metadata.nickname.isEmpty ? "已登录 (\(accounts.count))" : primary.metadata.nickname)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("未登录")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isLogged {
                    Button {
                        manageCloudPlatform = platform
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("多账号管理")
                }
            }

            if isLogged, let quota, quota.total > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: Double(quota.used), total: Double(max(1, quota.total)))
                    HStack {
                        Text("\(FormattingHelpers.formatBytes(quota.used)) / \(FormattingHelpers.formatBytes(quota.total))")
                        Spacer()
                        Text(String(format: "%.0f%%", Double(quota.used) * 100.0 / Double(max(1, quota.total))))
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }

            HStack {
                if isLogged {
                    Button("打开个人网盘") {
                        model.sidebarSelection = .personalDrive(platform)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    Button("登录账号") {
                        model.activeCloudLogin = .cloud(platform)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Spacer()
                if accounts.count > 1 {
                    Text("\(accounts.count) 个账号")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.15)))
    }

    private var githubCard: some View {
        let token = model.githubToken ?? ""
        let isLogged = !token.isEmpty
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                PlatformBadge.forShare(.github, dimmed: !isLogged)
                VStack(alignment: .leading, spacing: 2) {
                    Text("GitHub")
                        .font(.headline)
                    Text(isLogged ? "已配置 Personal Access Token" : "未配置 Token（匿名每小时限 60 次 API）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            HStack {
                if isLogged {
                    Button("更换 / 清除 Token") {
                        model.activeCloudLogin = .github
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button("配置 Token") {
                        model.activeCloudLogin = .github
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.15)))
    }

    private var videoSection: some View {
        let sortedPlatforms = VideoPlatform.allCases.sorted { lhs, rhs in
            if lhs.needsLogin != rhs.needsLogin { return !lhs.needsLogin && rhs.needsLogin }
            return false
        }.filter { p in
            if !p.needsLogin { return true }
            if !hideUnlogged { return true }
            return !(model.videoAccounts[p] ?? []).isEmpty
        }

        return VStack(alignment: .leading, spacing: 10) {
            Text("视频与图集平台")
                .font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 12)], spacing: 12) {
                ForEach(sortedPlatforms) { plat in
                    let accounts = model.videoAccounts[plat] ?? []
                    let primary = accounts.first
                    HStack(spacing: 10) {
                        PlatformBadge.forVideo(plat, dimmed: plat.needsLogin && primary == nil)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(plat.displayName)
                                .font(.subheadline.weight(.semibold))
                            if !plat.needsLogin {
                                Text("免登录即可解析")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            } else if let primary {
                                Text(primary.nickname.isEmpty ? "已登录" : primary.nickname)
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            } else {
                                Text("需登录 / 填 Cookie 解锁完整画质")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if plat.needsLogin {
                            Button(primary == nil ? "登录" : "管理") {
                                if primary == nil {
                                    model.activeVideoLogin = plat
                                } else {
                                    manageVideoPlatform = plat
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(12)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.15)))
                }
            }
        }
    }
}

public struct PersonalDriveBrowserView: View {
    @ObservedObject public var model: AppModel
    public let platform: CloudPlatform

    @State private var crumbs: [CrumbItem] = []
    @State private var files: [ShareFile] = []
    @State private var searchText: String = ""
    @State private var loading: Bool = false
    @State private var isMultiSelect: Bool = false
    @State private var selectedFids: Set<String> = []
    @State private var quota: QuotaInfo?

    @State private var showCreateFolder = false
    @State private var newFolderName = ""
    @State private var renameTarget: ShareFile?
    @State private var renameText = ""
    @State private var moveTargets: [ShareFile] = []
    @State private var showMoveSheet = false
    @State private var deleteTargets: [ShareFile] = []
    @State private var showDeleteConfirm = false
    @State private var shareTargets: [ShareFile] = []
    @State private var showShareCreator = false
    @State private var createdShareInfo: ShareInfo?

    private var account: CloudAccountRecord? {
        model.cloudAccounts[platform]?.first
    }

    private var adapter: CloudDriveAdapter? {
        model.resolveService.cloudAdapter(for: platform)
    }

    private var filtered: [ShareFile] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return files }
        return files.filter { $0.fname.lowercased().contains(q) }
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            if account == nil {
                ContentUnavailableView(
                    "尚未登录 \(platform.displayName)",
                    systemImage: "person.crop.circle.badge.exclamationmark",
                    description: Text("请先登录账号以管理个人云盘文件")
                )
                .overlay(alignment: .bottom) {
                    Button("立即登录") { model.activeCloudLogin = .cloud(platform) }
                        .buttonStyle(.borderedProminent)
                        .padding(.bottom, 40)
                }
            } else {
                CrumbBar(crumbs: crumbs) { idx in
                    crumbs = Array(crumbs.prefix(idx + 1))
                    selectedFids.removeAll()
                    Task { await loadCurrentDir() }
                }
                Divider()
                if loading {
                    ProgressView("正在加载文件列表…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    fileList
                }
                if isMultiSelect {
                    multiSelectBar
                }
            }
        }
        .task(id: platform) {
            crumbs = [CrumbItem(id: platform.rootFolderId, title: "\(platform.displayName)根目录")]
            selectedFids.removeAll()
            await loadCurrentDir()
            await refreshQuota()
        }
        .alert("新建文件夹", isPresented: $showCreateFolder) {
            TextField("文件夹名称", text: $newFolderName)
            Button("取消", role: .cancel) {}
            Button("创建") {
                Task { await performCreateFolder(newFolderName) }
            }
        }
        .alert("重命名", isPresented: .init(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("新名称", text: $renameText)
            Button("取消", role: .cancel) { renameTarget = nil }
            Button("确定") {
                if let target = renameTarget {
                    Task { await performRename(target, to: renameText) }
                }
                renameTarget = nil
            }
        }
        .confirmationDialog("确认删除所选 \(deleteTargets.count) 项？", isPresented: $showDeleteConfirm) {
            Button("确认删除", role: .destructive) {
                let items = deleteTargets
                Task { await performDelete(items) }
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(isPresented: $showMoveSheet) {
            MoveTargetFolderSheet(model: model, platform: platform, movingItems: moveTargets) { targetDir in
                Task { await performMove(moveTargets, to: targetDir) }
            }
        }
        .sheet(isPresented: $showShareCreator) {
            if let adapter {
                let title = shareTargets.count == 1 ? shareTargets[0].fname : "\(shareTargets.first?.fname ?? "") 等 \(shareTargets.count) 项"
                CreateShareSheet(
                    title: title,
                    passcodeMode: adapter.passcodeMode,
                    expireOptions: adapter.expireOptions
                ) { pwd, expire in
                    Task { await performCreateShare(shareTargets, passcode: pwd, expire: expire) }
                }
            }
        }
        .sheet(isPresented: .init(get: { createdShareInfo != nil }, set: { if !$0 { createdShareInfo = nil } })) {
            if let info = createdShareInfo {
                ShareResultSheet(shareInfo: info) { text in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    model.showToast("分享链接已复制")
                }
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            PlatformBadge.forCloud(platform)
            VStack(alignment: .leading, spacing: 2) {
                Text(platform.displayName)
                    .font(.headline)
                if let quota, quota.total > 0 {
                    Text("已用 \(FormattingHelpers.formatBytes(quota.used)) / \(FormattingHelpers.formatBytes(quota.total))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(account?.metadata.nickname ?? "个人网盘")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()

            TextField("搜索当前目录…", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 190)

            Menu {
                Button("新建文件夹") {
                    newFolderName = ""
                    showCreateFolder = true
                }
                Button("上传文件…") {
                    pickAndUploadFiles()
                }
            } label: {
                Label("新建 / 上传", systemImage: "plus")
            }

            Toggle(isOn: $isMultiSelect) {
                Label("多选", systemImage: "checklist")
            }
            .toggleStyle(.button)

            Button {
                Task { await loadCurrentDir(); await refreshQuota() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("刷新目录")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var fileList: some View {
        List {
            if crumbs.count > 1 {
                Button {
                    crumbs = Array(crumbs.dropLast())
                    selectedFids.removeAll()
                    Task { await loadCurrentDir() }
                } label: {
                    Label("返回上一级目录", systemImage: "arrow.uturn.backward")
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }

            ForEach(filtered) { file in
                HStack(spacing: 10) {
                    if isMultiSelect {
                        Image(systemName: selectedFids.contains(file.fid) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selectedFids.contains(file.fid) ? Color.accentColor : .secondary)
                            .onTapGesture { toggle(file.fid) }
                    }
                    if model.settings.cloudThumbnails, let thumb = file.thumbnail, !file.isdir {
                        AsyncAuthImage(url: thumb.url, headers: thumb.headers, cornerRadius: 4, placeholderSymbol: "doc")
                            .frame(width: 28, height: 28)
                    } else {
                        Image(systemName: file.isdir ? "folder.fill" : "doc.fill")
                            .foregroundStyle(file.isdir ? .yellow : .accentColor)
                            .frame(width: 24)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.fname)
                            .lineLimit(model.fileNameLines)
                            .help(file.fname)
                        HStack(spacing: 8) {
                            if !file.isdir && file.fsize > 0 {
                                Text(FormattingHelpers.formatBytes(file.fsize))
                            }
                            if !file.modifyTime.isEmpty {
                                Text(file.modifyTime)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer()

                    if !file.isdir && PreviewTypes.kind(of: file.fname) != nil {
                        Button { Task { await openPreview(file) } } label: { Image(systemName: "eye") }
                            .buttonStyle(.borderless)
                            .help("在线预览")
                    }
                    Button {
                        if file.isdir {
                            Task { await downloadPersonalItems([file]) }
                        } else {
                            Task { await downloadSingleFile(file) }
                        }
                    } label: {
                        Image(systemName: "arrow.down.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("下载")
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    if isMultiSelect {
                        toggle(file.fid)
                    } else if file.isdir {
                        crumbs.append(CrumbItem(id: file.fid, title: file.fname))
                        selectedFids.removeAll()
                        Task { await loadCurrentDir() }
                    } else {
                        Task { await downloadSingleFile(file) }
                    }
                }
                .contextMenu {
                    Button(file.isdir ? "递归下载文件夹" : "下载文件") {
                        Task {
                            if file.isdir { await downloadPersonalItems([file]) }
                            else { await downloadSingleFile(file) }
                        }
                    }
                    if !file.isdir && PreviewTypes.kind(of: file.fname) != nil {
                        Button("在线预览") { Task { await openPreview(file) } }
                    }
                    if adapter?.supportsCreateShare == true {
                        Button("创建分享链接") {
                            shareTargets = [file]
                            showShareCreator = true
                        }
                    }
                    Button("重命名") {
                        renameTarget = file
                        renameText = file.fname
                    }
                    if !file.isdir || (adapter?.supportsMoveFolder == true) {
                        Button("移动到…") {
                            moveTargets = [file]
                            showMoveSheet = true
                        }
                    }
                    Divider()
                    Button("删除", role: .destructive) {
                        deleteTargets = [file]
                        showDeleteConfirm = true
                    }
                }
            }
        }
        .listStyle(.inset)
    }

    private var multiSelectBar: some View {
        let picked = filtered.filter { selectedFids.contains($0.fid) }
        let hasFolder = picked.contains(where: \.isdir)
        let canMove = !picked.isEmpty && (!hasFolder || (adapter?.supportsMoveFolder == true))
        let canShare = !picked.isEmpty
            && (adapter?.supportsCreateShare == true)
            && (picked.count == 1 || adapter?.batchShareSupportsMultiple == true)

        return HStack(spacing: 12) {
            Button(selectedFids.count == filtered.count ? "取消全选" : "全选") {
                if selectedFids.count == filtered.count {
                    selectedFids.removeAll()
                } else {
                    selectedFids = Set(filtered.map(\.fid))
                }
            }
            Text("已选 \(selectedFids.count) 项")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            if canShare {
                Button("分享") {
                    shareTargets = picked
                    showShareCreator = true
                }
            }
            if canMove {
                Button("移动") {
                    moveTargets = picked
                    showMoveSheet = true
                }
            }
            Button("删除", role: .destructive) {
                deleteTargets = picked
                showDeleteConfirm = true
            }
            .disabled(picked.isEmpty)
            Button("批量下载") {
                Task { await downloadPersonalItems(picked) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(picked.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func toggle(_ fid: String) {
        if selectedFids.contains(fid) { selectedFids.remove(fid) } else { selectedFids.insert(fid) }
    }

    private func loadCurrentDir() async {
        guard let dir = crumbs.last, let adapter, let acc = account else { return }
        loading = true
        defer { loading = false }
        do {
            let refreshed = try await model.resolveService.refreshAccountIfNeeded(acc, adapter: adapter)
            files = try await adapter.listPersonalFiles(dirId: dir.id, account: refreshed)
        } catch {
            model.showError(error.localizedDescription)
        }
    }

    private func refreshQuota() async {
        guard let adapter, adapter.supportsQuota, let acc = account else { return }
        if let refreshed = try? await model.resolveService.refreshAccountIfNeeded(acc, adapter: adapter),
           let q = try? await adapter.getQuota(account: refreshed) {
            quota = q
            model.quotas[platform] = q
        }
    }

    private func downloadSingleFile(_ file: ShareFile) async {
        guard let adapter, let acc = account else { return }
        do {
            let refreshed = try await model.resolveService.refreshAccountIfNeeded(acc, adapter: adapter)
            let link = try await adapter.getPersonalDownloadLink(file: file, account: refreshed)
            let headers = adapter.downloadHeaders(link: link, account: refreshed)
            guard await model.enqueueDownloadLink(platform: platform.downloadPlatform, link: link, headers: headers) else { return }
            model.showToast("已开始下载：\(link.filename)")
        } catch {
            model.showError(error.localizedDescription)
        }
    }

    private func openPreview(_ file: ShareFile) async {
        guard let adapter, let acc = account, let kind = PreviewTypes.kind(of: file.fname) else { return }
        do {
            let refreshed = try await model.resolveService.refreshAccountIfNeeded(acc, adapter: adapter)
            let link = try await adapter.getPersonalDownloadLink(file: file, account: refreshed)
            let headers = adapter.downloadHeaders(link: link, account: refreshed)
            model.activePreview = PreviewSession(
                items: [PreviewMediaItem(title: file.fname, kind: kind, url: link.downloadUrl, headers: headers, isHls: link.isHls)],
                initialIndex: 0
            )
        } catch {
            model.showError(error.localizedDescription)
        }
    }

    private func downloadPersonalItems(_ items: [ShareFile]) async {
        guard let adapter, let acc = account, !items.isEmpty else { return }
        model.recursiveProgressText = "正在扫描个人网盘目录…"
        let task = Task { @MainActor in
            defer {
                model.recursiveProgressText = nil
                model.recursiveTask = nil
            }
            do {
                let refreshed = try await model.resolveService.refreshAccountIfNeeded(acc, adapter: adapter)
                let collected = try await model.resolveService.collectPersonalFilesRecursively(
                    platform: platform,
                    account: refreshed,
                    items: items,
                    maxDepth: 12
                ) { dirs, count in
                    Task { @MainActor in
                        model.recursiveProgressText = "已扫描 \(dirs) 个目录，发现 \(count) 个文件…"
                    }
                }
                for (idx, item) in collected.enumerated() {
                    try Task.checkCancellation()
                    model.recursiveProgressText = "正在创建下载任务 (\(idx + 1)/\(collected.count))…"
                    let link = try await adapter.getPersonalDownloadLink(file: item.file, account: refreshed)
                    let headers = adapter.downloadHeaders(link: link, account: refreshed)
                    let relName = model.settings.batchDownloadFolderEnabled ? item.relativePath : item.file.fname
                    guard await model.enqueueDownloadLink(
                        platform: platform.downloadPlatform,
                        link: link,
                        headers: headers,
                        relativeFileName: relName
                    ) else { return }
                }
                model.showToast("已加入 \(collected.count) 个文件到下载队列")
                model.sidebarSelection = .tab(.downloads)
                isMultiSelect = false
                selectedFids.removeAll()
            } catch is CancellationError {
                model.showToast("已取消批量下载")
            } catch {
                model.showError(error.localizedDescription)
            }
        }
        model.recursiveTask = task
    }

    private func pickAndUploadFiles() {
        guard let adapter, let acc = account, let targetDir = crumbs.last?.id else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.prompt = "开始上传到当前目录"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }

        let sources: [UploadSource] = panel.urls.compactMap { try? UploadSource(url: $0) }
        guard !sources.isEmpty else {
            model.showError("未能读取所选文件")
            return
        }

        Task {
            model.isUploading = true
            let refreshed = (try? await model.resolveService.refreshAccountIfNeeded(acc, adapter: adapter)) ?? acc
            let outcome = await model.uploadRunner.run(
                files: sources,
                onProgress: { prog in
                    Task { @MainActor in
                        model.uploadProgress = prog
                    }
                },
                uploadSingle: { src, io in
                    try await adapter.upload(file: src, io: io, parentId: targetDir, account: refreshed)
                }
            )
            model.isUploading = false
            model.uploadProgress = nil
            if let err = outcome.errorMessage {
                model.showError(err, title: "上传中断 (\(outcome.uploaded)/\(outcome.total))")
            } else if outcome.cancelled {
                model.showToast("上传已取消（已完成 \(outcome.uploaded)/\(outcome.total)）")
            } else {
                model.showToast("已上传 \(outcome.uploaded) 个文件")
            }
            await loadCurrentDir()
        }
    }

    private func performCreateFolder(_ rawName: String) async {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let err = DownloadPathPolicy.cloudNameError(name) {
            model.showError(err)
            return
        }
        guard let adapter, let acc = account, let parent = crumbs.last?.id else { return }
        do {
            let refreshed = try await model.resolveService.refreshAccountIfNeeded(acc, adapter: adapter)
            _ = try await adapter.createFolder(name: name, parentId: parent, account: refreshed)
            model.showToast("已创建文件夹「\(name)」")
            await loadCurrentDir()
        } catch {
            model.showError(error.localizedDescription)
        }
    }

    private func performRename(_ file: ShareFile, to rawName: String) async {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let err = DownloadPathPolicy.cloudNameError(name) {
            model.showError(err)
            return
        }
        guard let adapter, let acc = account else { return }
        do {
            let refreshed = try await model.resolveService.refreshAccountIfNeeded(acc, adapter: adapter)
            try await adapter.rename(file: file, newName: name, account: refreshed)
            model.showToast("已重命名为「\(name)」")
            await loadCurrentDir()
        } catch {
            model.showError(error.localizedDescription)
        }
    }

    private func performMove(_ items: [ShareFile], to targetDir: String) async {
        guard let adapter, let acc = account else { return }
        do {
            let refreshed = try await model.resolveService.refreshAccountIfNeeded(acc, adapter: adapter)
            try await adapter.move(files: items, targetDirId: targetDir, account: refreshed)
            model.showToast("已移动 \(items.count) 项")
            isMultiSelect = false
            selectedFids.removeAll()
            await loadCurrentDir()
        } catch {
            model.showError(error.localizedDescription)
        }
    }

    private func performDelete(_ items: [ShareFile]) async {
        guard let adapter, let acc = account else { return }
        do {
            let refreshed = try await model.resolveService.refreshAccountIfNeeded(acc, adapter: adapter)
            try await adapter.delete(files: items, account: refreshed)
            model.showToast("已删除 \(items.count) 项")
            isMultiSelect = false
            selectedFids.removeAll()
            await loadCurrentDir()
        } catch {
            model.showError(error.localizedDescription)
        }
    }

    private func performCreateShare(_ items: [ShareFile], passcode: String, expire: Int) async {
        guard let adapter, let acc = account else { return }
        do {
            let refreshed = try await model.resolveService.refreshAccountIfNeeded(acc, adapter: adapter)
            let req = CloudShareCreateRequest(
                files: items,
                title: items.first?.fname ?? "",
                passcode: passcode,
                expiredType: expire
            )
            createdShareInfo = try await adapter.createShare(request: req, account: refreshed)
        } catch {
            model.showError(error.localizedDescription)
        }
    }
}

private struct MoveTargetFolderSheet: View {
    @ObservedObject var model: AppModel
    let platform: CloudPlatform
    let movingItems: [ShareFile]
    let onConfirm: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var crumbs: [CrumbItem] = []
    @State private var folders: [ShareFile] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("选择移动目标目录（\(movingItems.count) 项）")
                .font(.headline)
            CrumbBar(crumbs: crumbs) { idx in
                crumbs = Array(crumbs.prefix(idx + 1))
                Task { await load() }
            }
            List(folders.filter { f in !movingItems.contains(where: { $0.fid == f.fid }) }) { f in
                HStack {
                    Image(systemName: "folder.fill").foregroundStyle(.yellow)
                    Text(f.fname)
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    crumbs.append(CrumbItem(id: f.fid, title: f.fname))
                    Task { await load() }
                }
            }
            .frame(height: 220)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("移动到此处") {
                    if let target = crumbs.last?.id {
                        onConfirm(target)
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 460)
        .task {
            crumbs = [CrumbItem(id: platform.rootFolderId, title: "根目录")]
            await load()
        }
    }

    private func load() async {
        guard let dir = crumbs.last?.id,
              let adapter = model.resolveService.cloudAdapter(for: platform),
              let acc = try? model.accountStore.activeCloudAccount(for: platform) else { return }
        if let list = try? await adapter.listPersonalFiles(dirId: dir, account: acc) {
            folders = list.filter(\.isdir)
        }
    }
}

private struct DriveSortSheet: View {
    @ObservedObject var model: AppModel
    let onChanged: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var order: [CloudPlatform] = []
    @State private var hideUnlogged: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("网盘显示顺序与过滤")
                .font(.headline)
            Toggle("隐藏未登录平台（免登录视频平台始终显示）", isOn: $hideUnlogged)
            List {
                ForEach(Array(order.enumerated()), id: \.element.id) { idx, plat in
                    HStack {
                        PlatformBadge.forCloud(plat)
                        Text(plat.displayName)
                        Spacer()
                        Button { move(idx, -1) } label: { Image(systemName: "arrow.up") }.disabled(idx == 0)
                        Button { move(idx, 1) } label: { Image(systemName: "arrow.down") }.disabled(idx == order.count - 1)
                    }
                }
            }
            .frame(height: 300)
            HStack {
                Button("恢复默认顺序") {
                    order = CloudPlatform.allCases
                }
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("保存") {
                    model.settings.driveAccountOrder = order
                    model.settings.hideUnloggedDrives = hideUnlogged
                    onChanged()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            order = model.settings.driveAccountOrder
            hideUnlogged = model.settings.hideUnloggedDrives
        }
    }

    private func move(_ index: Int, _ delta: Int) {
        let dest = index + delta
        guard order.indices.contains(dest) else { return }
        order.swapAt(index, dest)
    }
}

private struct CloudAccountManageSheet: View {
    @ObservedObject var model: AppModel
    let platform: CloudPlatform
    @Environment(\.dismiss) private var dismiss

    @State private var remarkTarget: CloudAccountRecord?
    @State private var remarkText = ""

    var body: some View {
        let list = model.cloudAccounts[platform] ?? []
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                PlatformBadge.forCloud(platform)
                Text("\(platform.displayName) 多账号管理")
                    .font(.headline)
                Spacer()
                Button("添加新账号") {
                    dismiss()
                    model.activeCloudLogin = .cloud(platform)
                }
                .buttonStyle(.borderedProminent)
            }
            List(list) { acct in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(acct.metadata.nickname.isEmpty ? "已登录账号" : acct.metadata.nickname)
                                .font(.body.weight(.medium))
                            if acct.metadata.isPrimary {
                                Text("主账号")
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                            }
                        }
                        if !acct.metadata.remark.isEmpty {
                            Text("备注：\(acct.metadata.remark)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if !acct.metadata.isPrimary {
                        Button("设为主账号") {
                            try? model.accountStore.setPrimaryCloudAccount(platform: platform, id: acct.id)
                            model.refreshAccounts()
                        }
                    }
                    Button("备注") {
                        remarkTarget = acct
                        remarkText = acct.metadata.remark
                    }
                    Button("退出", role: .destructive) {
                        try? model.accountStore.deleteCloudAccount(platform: platform, id: acct.id)
                        model.refreshAccounts()
                    }
                }
            }
            .frame(height: 240)
            HStack {
                Spacer()
                Button("关闭") { dismiss() }
            }
        }
        .padding(20)
        .frame(width: 520)
        .alert("修改备注", isPresented: .init(get: { remarkTarget != nil }, set: { if !$0 { remarkTarget = nil } })) {
            TextField("备注说明", text: $remarkText)
            Button("取消", role: .cancel) { remarkTarget = nil }
            Button("保存") {
                if let t = remarkTarget {
                    try? model.accountStore.updateCloudRemark(platform: platform, id: t.id, remark: remarkText)
                    model.refreshAccounts()
                }
                remarkTarget = nil
            }
        }
    }
}

private struct VideoAccountManageSheet: View {
    @ObservedObject var model: AppModel
    let platform: VideoPlatform
    @Environment(\.dismiss) private var dismiss

    @State private var remarkTarget: VideoAccountRecord?
    @State private var remarkText = ""

    var body: some View {
        let list = model.videoAccounts[platform] ?? []
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                PlatformBadge.forVideo(platform)
                Text("\(platform.displayName) 账号管理")
                    .font(.headline)
                Spacer()
                Button("添加 / 更新登录") {
                    dismiss()
                    model.activeVideoLogin = platform
                }
                .buttonStyle(.borderedProminent)
            }
            List(list) { acct in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(acct.nickname.isEmpty ? "已保存 Cookie" : acct.nickname)
                            if acct.isPrimary {
                                Text("主账号")
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                            }
                        }
                        if !acct.remark.isEmpty {
                            Text("备注：\(acct.remark)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if !acct.isPrimary {
                        Button("设为主账号") {
                            try? model.accountStore.setPrimaryVideoAccount(platform: platform, id: acct.id)
                            model.refreshAccounts()
                        }
                    }
                    Button("备注") {
                        remarkTarget = acct
                        remarkText = acct.remark
                    }
                    Button("移除", role: .destructive) {
                        try? model.accountStore.deleteVideoAccount(platform: platform, id: acct.id)
                        model.refreshAccounts()
                    }
                }
            }
            .frame(height: 220)
            HStack {
                Spacer()
                Button("关闭") { dismiss() }
            }
        }
        .padding(20)
        .frame(width: 500)
        .alert("修改备注", isPresented: .init(get: { remarkTarget != nil }, set: { if !$0 { remarkTarget = nil } })) {
            TextField("备注", text: $remarkText)
            Button("取消", role: .cancel) { remarkTarget = nil }
            Button("保存") {
                if let t = remarkTarget {
                    try? model.accountStore.updateVideoRemark(platform: platform, id: t.id, remark: remarkText)
                    model.refreshAccounts()
                }
                remarkTarget = nil
            }
        }
    }
}
