// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import SwiftUI
import YunXCore
import YunXEngine
import YunXPlatforms

public struct ShareBrowserView: View {
    @ObservedObject public var model: AppModel
    public let session: ShareSession
    public let initialFiles: [ShareFile]
    public let isGuest: Bool
    public let githubContext: GitHubSessionContext?

    @State private var crumbs: [CrumbItem] = []
    @State private var currentFiles: [ShareFile] = []
    @State private var isLoading: Bool = false
    @State private var searchText: String = ""
    @State private var isMultiSelect: Bool = false
    @State private var selectedFids: Set<String> = []
    @State private var showBookmarkSheet: Bool = false
    @State private var showSavePickerSheet: Bool = false
    @State private var filesToSave: [ShareFile] = []
    @State private var activeReadmeMarkdown: String = ""

    public init(
        model: AppModel,
        session: ShareSession,
        initialFiles: [ShareFile],
        isGuest: Bool,
        githubContext: GitHubSessionContext?
    ) {
        self.model = model
        self.session = session
        self.initialFiles = initialFiles
        self.isGuest = isGuest
        self.githubContext = githubContext
        let rootId = session.platform == .github ? (githubContext?.isAccountRoot == true ? "github:account_root" : "github:root") : ""
        self._crumbs = State(initialValue: [CrumbItem(id: rootId, title: session.title.isEmpty ? session.platform.displayName : session.title)])
        self._currentFiles = State(initialValue: initialFiles)
        self._activeReadmeMarkdown = State(initialValue: githubContext?.readmeMarkdown ?? "")
    }

    private var canSaveToCloud: Bool {
        guard let cloud = session.platform.cloudPlatform,
              let adapter = model.resolveService.cloudAdapter(for: cloud) else {
            return false
        }
        return adapter.supportsSaveToCloud
    }

    private var filteredFiles: [ShareFile] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return currentFiles }
        return currentFiles.filter { $0.fname.lowercased().contains(q) }
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            CrumbBar(crumbs: crumbs) { idx in
                navigateToCrumb(index: idx)
            }
            Divider()

            if isGuest && session.platform != .github {
                guestNoticeBanner
            }

            if let repoInfo = githubContext?.repoInfo, crumbs.count == 1 {
                githubRepoBanner(repoInfo)
            }

            contentList
        }
        .sheet(isPresented: $showBookmarkSheet) {
            AddShareBookmarkSheet(model: model, link: model.linkInput, title: session.title, platform: session.platform.rawValue, pwd: session.passcode)
        }
        .sheet(isPresented: $showSavePickerSheet) {
            if let cloud = session.platform.cloudPlatform {
                SaveToCloudFolderSheet(model: model, platform: cloud, session: session, files: filesToSave)
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Button {
                model.clearResolveResult()
            } label: {
                Label("返回解析", systemImage: "chevron.left")
            }
            .buttonStyle(.bordered)

            PlatformBadge.forShare(session.platform)

            VStack(alignment: .leading, spacing: 2) {
                Text(session.title.isEmpty ? session.platform.displayName : session.title)
                    .font(.headline)
                    .lineLimit(1)
                Text("共 \(filteredFiles.count) 项")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            TextField("搜索当前目录…", text: $searchText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 200)

            Button {
                showBookmarkSheet = true
            } label: {
                Label("收藏", systemImage: "bookmark")
            }

            Toggle(isOn: $isMultiSelect) {
                Label("多选", systemImage: "checklist")
            }
            .toggleStyle(.button)

            if session.platform == .github {
                Button {
                    model.resolveService.githubAdapter.invalidateCaches()
                    Task { await reloadCurrentDir() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help("刷新（清除缓存）")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var guestNoticeBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.crop.circle.badge.questionmark")
                .foregroundStyle(.orange)
            Text("当前处于免登录浏览模式（夸克免登录支持 50MB 内直链、UC/光鸭/蓝奏/优享支持免登录下载，如需转存或下载大文件请先登录对应网盘）。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if let cloud = session.platform.cloudPlatform {
                Button("立即登录") {
                    model.activeCloudLogin = .cloud(cloud)
                }
                .font(.caption)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.08))
    }

    private func githubRepoBanner(_ repo: GitHubRepo) -> some View {
        HStack(spacing: 12) {
            Label("\(repo.stars)", systemImage: "star.fill")
                .font(.caption)
            Label("\(repo.forks)", systemImage: "tuningfork")
                .font(.caption)
            if !repo.language.isEmpty {
                Text(repo.language)
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
            }
            if repo.isFork, let parent = repo.parentFullName, !parent.isEmpty {
                Button("Forked from \(parent)") {
                    Task { await model.startResolve(overrideInput: "https://github.com/\(parent)") }
                }
                .buttonStyle(.link)
                .font(.caption)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
    }

    private var contentList: some View {
        VStack(spacing: 0) {
            if isLoading {
                ProgressView("正在加载目录…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    if crumbs.count > 1 {
                        Button {
                            navigateToCrumb(index: crumbs.count - 2)
                        } label: {
                            Label("返回上一级目录", systemImage: "arrow.uturn.backward")
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                    }

                    ForEach(filteredFiles) { file in
                        shareRow(file)
                    }

                    if !activeReadmeMarkdown.isEmpty && crumbs.count == 1 && session.platform == .github {
                        Section("README") {
                            MarkdownTextView(markdown: activeReadmeMarkdown)
                                .padding(.vertical, 6)
                        }
                    }
                }
                .listStyle(.inset)
            }

            if isMultiSelect {
                multiSelectBar
            }
        }
    }

    private func shareRow(_ file: ShareFile) -> some View {
        let isLoadMore = file.fid.hasPrefix("github:more_")
        return HStack(spacing: 10) {
            if isMultiSelect && !isLoadMore {
                Image(systemName: selectedFids.contains(file.fid) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selectedFids.contains(file.fid) ? Color.accentColor : .secondary)
                    .onTapGesture {
                        toggleSelection(file.fid)
                    }
            }

            if model.settings.cloudThumbnails, let thumb = file.thumbnail, !file.isdir {
                AsyncAuthImage(url: thumb.url, headers: thumb.headers, cornerRadius: 4, placeholderSymbol: "doc")
                    .frame(width: 28, height: 28)
            } else {
                Image(systemName: isLoadMore ? "ellipsis.circle" : (file.isdir ? "folder.fill" : "doc.fill"))
                    .foregroundStyle(file.isdir ? .yellow : .accentColor)
                    .frame(width: 24)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(file.fname)
                    .font(.body)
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

            if !isLoadMore && !file.isdir {
                if session.platform != .github, PreviewTypes.kind(of: file.fname) != nil {
                    Button {
                        Task { await openPreview(for: file) }
                    } label: {
                        Image(systemName: "eye")
                    }
                    .buttonStyle(.borderless)
                    .help("在线预览")
                }

                if canSaveToCloud {
                    Button {
                        triggerSaveToCloud([file])
                    } label: {
                        Image(systemName: "tray.and.arrow.down")
                    }
                    .buttonStyle(.borderless)
                    .help("转存到我的网盘")
                }

                Button {
                    Task { await requestDownloadFile(file) }
                } label: {
                    Image(systemName: "arrow.down.circle")
                }
                .buttonStyle(.borderless)
                .help("下载")
            } else if file.isdir && !isLoadMore {
                Button {
                    Task { await downloadFoldersOrSelection([file]) }
                } label: {
                    Image(systemName: "arrow.down.circle")
                }
                .buttonStyle(.borderless)
                .help("递归下载整个文件夹")
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if isMultiSelect && !isLoadMore {
                toggleSelection(file.fid)
            } else if isLoadMore {
                Task { await loadMore(file) }
            } else if file.isdir {
                if session.platform == .github && session.extras["isAccount"] == "1" {
                    Task { await model.startResolve(overrideInput: "https://github.com/\(file.fidToken)") }
                } else {
                    enterDirectory(file)
                }
            } else {
                Task { await requestDownloadFile(file) }
            }
        }
    }

    private var multiSelectBar: some View {
        HStack(spacing: 12) {
            Button(selectedFids.count == filteredFiles.count ? "取消全选" : "全选") {
                if selectedFids.count == filteredFiles.count {
                    selectedFids.removeAll()
                } else {
                    selectedFids = Set(filteredFiles.filter { !$0.fid.hasPrefix("github:more_") }.map(\.fid))
                }
            }
            Text("已选 \(selectedFids.count) 项")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            if canSaveToCloud {
                Button("转存到网盘根目录") {
                    let picked = filteredFiles.filter { selectedFids.contains($0.fid) }
                    triggerSaveToCloud(picked)
                }
                .disabled(selectedFids.isEmpty)
            }
            Button("批量下载") {
                let picked = filteredFiles.filter { selectedFids.contains($0.fid) }
                Task { await downloadFoldersOrSelection(picked) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(selectedFids.isEmpty)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func toggleSelection(_ fid: String) {
        if selectedFids.contains(fid) {
            selectedFids.remove(fid)
        } else {
            selectedFids.insert(fid)
        }
    }

    private func enterDirectory(_ dir: ShareFile) {
        crumbs.append(CrumbItem(id: dir.fid, title: dir.fname))
        selectedFids.removeAll()
        Task { await reloadCurrentDir() }
    }

    private func navigateToCrumb(index: Int) {
        guard index >= 0 && index < crumbs.count else { return }
        crumbs = Array(crumbs.prefix(index + 1))
        selectedFids.removeAll()
        if index == 0 {
            currentFiles = initialFiles
        } else {
            Task { await reloadCurrentDir() }
        }
    }

    private func reloadCurrentDir() async {
        guard let dir = crumbs.last else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            currentFiles = try await model.resolveService.listShareFiles(session: session, dirId: dir.id)
        } catch {
            model.showError(error.localizedDescription)
        }
    }

    private func loadMore(_ marker: ShareFile) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let nextItems = try await model.resolveService.listShareFiles(session: session, dirId: marker.fid)
            currentFiles.removeAll { $0.fid == marker.fid }
            currentFiles.append(contentsOf: nextItems)
        } catch {
            model.showError(error.localizedDescription)
        }
    }

    private func requestDownloadFile(_ file: ShareFile) async {
        do {
            let resolved = try await model.resolveService.resolveCloudDownload(session: session, file: file)
            model.pendingDownloadLinkPrompt = DownloadLinkPrompt(
                platform: session.platform,
                session: session,
                file: file,
                link: resolved.link,
                headers: resolved.headers,
                altSources: resolved.altSources,
                fallbackUrl: resolved.fallbackUrl,
                onStart: {
                    Task {
                        guard await model.enqueueDownloadLink(
                            platform: session.platform.downloadPlatform,
                            link: resolved.link,
                            headers: resolved.headers,
                            altSources: resolved.altSources,
                            fallbackUrl: resolved.fallbackUrl
                        ) else { return }
                        model.showToast("已加入下载队列：\(resolved.link.filename)")
                        model.sidebarSelection = .tab(.downloads)
                    }
                },
                onCancelCleanup: {
                    if let tempId = resolved.link.tempTransferId {
                        Task { await model.retryTempCleanupById(tempId) }
                    }
                }
            )
        } catch {
            model.showError(error.localizedDescription)
        }
    }

    private func openPreview(for file: ShareFile) async {
        guard let kind = PreviewTypes.kind(of: file.fname) else { return }
        do {
            let resolved = try await model.resolveService.resolveCloudDownload(session: session, file: file)
            let item = PreviewMediaItem(
                title: file.fname,
                kind: kind,
                url: resolved.link.downloadUrl,
                headers: resolved.headers,
                isHls: resolved.link.isHls
            )
            model.activePreview = PreviewSession(items: [item], initialIndex: 0)
        } catch {
            model.showError(error.localizedDescription)
        }
    }

    private func downloadFoldersOrSelection(_ selection: [ShareFile]) async {
        guard !selection.isEmpty else { return }
        model.recursiveProgressText = "正在扫描文件列表…"
        let task = Task { @MainActor in
            defer {
                model.recursiveProgressText = nil
                model.recursiveTask = nil
            }
            do {
                let items = try await model.resolveService.collectShareFilesRecursively(
                    session: session,
                    folders: selection,
                    maxDepth: 12
                ) { dirs, files in
                    Task { @MainActor in
                        model.recursiveProgressText = "已扫描 \(dirs) 个目录，发现 \(files) 个文件…"
                    }
                }
                guard !items.isEmpty else {
                    model.showToast("所选目录为空")
                    return
                }
                var queued = 0
                for item in items {
                    try Task.checkCancellation()
                    model.recursiveProgressText = "正在获取下载链接 (\(queued + 1)/\(items.count))…"
                    let resolved = try await model.resolveService.resolveCloudDownload(session: session, file: item.file)
                    let relName = model.settings.batchDownloadFolderEnabled ? item.relativePath : item.file.fname
                    guard await model.enqueueDownloadLink(
                        platform: session.platform.downloadPlatform,
                        link: resolved.link,
                        headers: resolved.headers,
                        altSources: resolved.altSources,
                        fallbackUrl: resolved.fallbackUrl,
                        relativeFileName: relName
                    ) else { return }
                    queued += 1
                }
                model.showToast("已批量添加 \(queued) 个文件到下载队列")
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

    private func triggerSaveToCloud(_ files: [ShareFile]) {
        guard let cloud = session.platform.cloudPlatform else { return }
        if (try? model.accountStore.activeCloudAccount(for: cloud)) == nil {
            model.showToast("转存需要登录 \(cloud.displayName) 账号")
            model.activeCloudLogin = .cloud(cloud)
            return
        }
        filesToSave = files
        showSavePickerSheet = true
    }
}

extension AppModel {
    func retryTempCleanupById(_ id: Int64) async {
        _ = try? await tempCoordinator.cleanupIfEligible(itemId: id, cleaner: resolveService)
        refreshTempItems()
    }
}

private struct MarkdownTextView: View {
    let markdown: String
    var body: some View {
        if let attr = try? AttributedString(markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            Text(attr)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(markdown)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct AddShareBookmarkSheet: View {
    @ObservedObject var model: AppModel
    let link: String
    let title: String
    let platform: String
    let pwd: String

    @Environment(\.dismiss) private var dismiss
    @State private var editedTitle: String
    @State private var selectedCategory: String = BookmarkRecord.defaultCategory
    @State private var homePinned: Bool = false
    @State private var homeLabel: String = ""

    init(model: AppModel, link: String, title: String, platform: String, pwd: String) {
        self.model = model
        self.link = link
        self.title = title
        self.platform = platform
        self.pwd = pwd
        self._editedTitle = State(initialValue: title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("添加到收藏夹")
                .font(.headline)
            TextField("标题", text: $editedTitle)
                .textFieldStyle(.roundedBorder)
            Picker("分类", selection: $selectedCategory) {
                ForEach(BookmarkRecord.presetCategories, id: \.self) { cat in
                    Text(cat).tag(cat)
                }
            }
            Toggle("固定为主页快捷方式", isOn: $homePinned)
            if homePinned {
                TextField("快捷图标文字（最多 4 字，可留空）", text: $homeLabel)
                    .textFieldStyle(.roundedBorder)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("保存") {
                    model.addBookmark(
                        link: link,
                        title: editedTitle,
                        platform: platform,
                        pwd: pwd,
                        category: selectedCategory,
                        homePinned: homePinned,
                        homeLabel: homeLabel
                    )
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

private struct SaveToCloudFolderSheet: View {
    @ObservedObject var model: AppModel
    let platform: CloudPlatform
    let session: ShareSession
    let files: [ShareFile]

    @Environment(\.dismiss) private var dismiss
    @State private var crumbs: [CrumbItem] = []
    @State private var folders: [ShareFile] = []
    @State private var loading = false
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("选择转存目标目录（\(platform.displayName)）")
                .font(.headline)

            CrumbBar(crumbs: crumbs) { idx in
                crumbs = Array(crumbs.prefix(idx + 1))
                Task { await loadFolders() }
            }

            if loading {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 220)
            } else {
                List(folders) { folder in
                    HStack {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(.yellow)
                        Text(folder.fname)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        crumbs.append(CrumbItem(id: folder.fid, title: folder.fname))
                        Task { await loadFolders() }
                    }
                }
                .frame(minHeight: 220)
            }

            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button(saving ? "转存中…" : "转存到当前目录") {
                    Task { await performSave() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(saving || crumbs.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480, height: 420)
        .task {
            crumbs = [CrumbItem(id: platform.rootFolderId, title: "根目录")]
            await loadFolders()
        }
    }

    private func loadFolders() async {
        guard let dir = crumbs.last,
              let adapter = model.resolveService.cloudAdapter(for: platform),
              let account = try? model.accountStore.activeCloudAccount(for: platform) else {
            return
        }
        loading = true
        defer { loading = false }
        if let list = try? await adapter.listPersonalFiles(dirId: dir.id, account: account) {
            folders = list.filter(\.isdir)
        }
    }

    private func performSave() async {
        guard let dir = crumbs.last,
              let adapter = model.resolveService.cloudAdapter(for: platform),
              let account = try? model.accountStore.activeCloudAccount(for: platform) else {
            return
        }
        saving = true
        defer { saving = false }
        do {
            let refreshed = try await model.resolveService.refreshAccountIfNeeded(account, adapter: adapter)
            try await adapter.saveFromShare(session: session, files: files, targetDirId: dir.id, account: refreshed)
            model.showToast("已成功转存到「\(dir.title)」")
            dismiss()
        } catch {
            model.showError(error.localizedDescription)
        }
    }
}
