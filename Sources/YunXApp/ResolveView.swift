// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import SwiftUI
import YunXCore
import YunXPlatforms

public struct ResolveView: View {
    @ObservedObject public var model: AppModel
    @FocusState private var isLinkFocused: Bool

    public var body: some View {
        VStack(spacing: 0) {
            if let outcome = model.currentOutcome {
                resultContent(for: outcome).id(model.resultRevision)
            } else {
                landingView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: model.linkInput) { _, newValue in
            model.onLinkInputChanged(newValue)
        }
        .onChange(of: model.resolveInputFocusTrigger) { _, _ in
            isLinkFocused = true
        }
    }

    private var landingView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("全能解析与下载")
                            .font(.largeTitle.weight(.bold))
                        Spacer()
                        Button {
                            model.sidebarSelection = .tab(.history)
                        } label: {
                            Label("解析历史", systemImage: "clock.arrow.circlepath")
                        }
                    }
                    Text("支持 \(CloudPlatform.allCases.count) 家网盘分享与口令、\(VideoPlatform.allCases.count) 家视频与图集平台（含微信公众号、B 站多 P）、GitHub 仓库与发行版、HTTP(S)/HLS 及磁力链接")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                if let suggestion = model.clipboardSuggestion {
                    ClipboardSuggestionBanner(
                        suggestion: suggestion,
                        onResolve: { model.applyClipboardAndResolve() },
                        onIgnore: { model.ignoreClipboardSuggestion() }
                    )
                }

                VStack(alignment: .leading, spacing: 12) {
                    Text("链接、分享文案或口令")
                        .font(.headline)

                    TextEditor(text: $model.linkInput)
                        .font(.body)
                        .frame(minHeight: 96, maxHeight: 150)
                        .padding(6)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                        )
                        .focused($isLinkFocused)
                        .accessibilityLabel("链接或分享口令输入框")

                    HStack(spacing: 12) {
                        TextField("提取码 / 密码（可选，可自动识别）", text: $model.passcodeInput)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 260)
                            .onSubmit {
                                Task { await model.startResolve() }
                            }

                        Spacer()

                        if model.isResolving {
                            Button("取消解析") { model.cancelResolve() }
                                .keyboardShortcut(.cancelAction)
                        } else if !model.linkInput.isEmpty {
                            Button("清空") {
                                model.linkInput = ""
                                model.passcodeInput = ""
                                model.resolveError = nil
                            }
                            .buttonStyle(.bordered)
                        }

                        Button {
                            model.manualDownloadInitialUrl = ""
                            model.showAddManualDownloadSheet = true
                        } label: {
                            Label("直接新建下载", systemImage: "plus.circle")
                        }
                        .buttonStyle(.bordered)

                        Button {
                            Task { await model.startResolve() }
                        } label: {
                            HStack(spacing: 6) {
                                if model.isResolving {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "magnifyingglass")
                                }
                                Text(model.isResolving ? "正在解析…" : "立即解析")
                            }
                            .frame(minWidth: 100)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.isResolving || model.linkInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .keyboardShortcut(.return, modifiers: .command)
                    }

                    if let error = model.resolveError, !error.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.octagon.fill")
                                .foregroundStyle(.red)
                            Text(error)
                                .font(.callout)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(16)
                .background(.background, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.15)))

                let pinned = model.bookmarks.filter(\.homePinned)
                if !pinned.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("主页快捷方式")
                                .font(.headline)
                            Spacer()
                            Button("管理收藏夹") {
                                model.sidebarSelection = .tab(.bookmarks)
                            }
                            .buttonStyle(.link)
                        }

                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                            ForEach(pinned) { item in
                                Button {
                                    Task {
                                        await model.startResolve(overrideInput: item.link, overridePasscode: item.pwd)
                                    }
                                } label: {
                                    VStack(spacing: 8) {
                                        badgeForBookmark(item)
                                        Text(shortcutLabel(for: item))
                                            .font(.callout.weight(.medium))
                                            .lineLimit(1)
                                            .foregroundStyle(.primary)
                                        if !item.title.isEmpty {
                                            Text(item.title)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .padding(.horizontal, 8)
                                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.15)))
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("立即解析") {
                                        Task { await model.startResolve(overrideInput: item.link, overridePasscode: item.pwd) }
                                    }
                                    Button("取消固定到主页") {
                                        var updated = item
                                        updated.homePinned = false
                                        try? model.database.updateBookmark(updated)
                                        model.refreshBookmarks()
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 960, alignment: .leading)
        }
    }

    @ViewBuilder
    private func resultContent(for outcome: UnifiedResolveOutcome) -> some View {
        switch outcome {
        case .cloudShare(let session, let files, let isGuest):
            ShareBrowserView(
                model: model,
                session: session,
                initialFiles: files,
                isGuest: isGuest,
                githubContext: nil
            )
        case .githubRepo(let session, let context, let files):
            ShareBrowserView(
                model: model,
                session: session,
                initialFiles: files,
                isGuest: session.isGuest,
                githubContext: context
            )
        case .githubAccount(let session, let repos):
            ShareBrowserView(
                model: model,
                session: session,
                initialFiles: repos,
                isGuest: session.isGuest,
                githubContext: GitHubSessionContext(owner: session.shareId, isAccountRoot: true)
            )
        case .video(let result):
            VideoResultView(model: model, result: result)
        case .magnet, .githubDirectFile, .directHttp:
            EmptyView()
        }
    }

    private func shortcutLabel(for bookmark: BookmarkRecord) -> String {
        let custom = bookmark.homeLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return String(custom.prefix(4)) }
        let title = bookmark.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return String(title.prefix(4)) }
        if let sp = SharePlatform(rawValue: bookmark.platform) { return sp.shortName }
        return "链接"
    }

    @ViewBuilder
    private func badgeForBookmark(_ bookmark: BookmarkRecord) -> some View {
        if let sp = SharePlatform(rawValue: bookmark.platform) {
            PlatformBadge.forShare(sp)
        } else if let vp = VideoPlatform.from(name: bookmark.platform) {
            PlatformBadge.forVideo(vp)
        } else {
            PlatformBadge(title: "收藏", color: .indigo, symbolName: "bookmark.fill")
        }
    }
}

private struct ClipboardSuggestionBanner: View {
    let suggestion: ClipboardSuggestion
    let onResolve: () -> Void
    let onIgnore: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "doc.on.clipboard.fill")
                .font(.title3)
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(suggestion.label)
                    .font(.subheadline.weight(.semibold))
                Text(suggestion.rawText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button("忽略", action: onIgnore)
                .buttonStyle(.bordered)
            Button("粘贴并解析", action: onResolve)
                .buttonStyle(.borderedProminent)
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor.opacity(0.25)))
    }
}

public struct AddManualDownloadSheet: View {
    @ObservedObject public var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var urlText: String
    @State private var fileNameText: String = ""
    @State private var headersText: String = ""

    public init(model: AppModel, initialUrl: String) {
        self.model = model
        self._urlText = State(initialValue: initialUrl)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("新建下载任务")
                .font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Text("下载链接（支持 HTTP / HTTPS / m3u8 / magnet:?）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("https://... 或 magnet:?xt=urn:btih:...", text: $urlText)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: urlText) { _, val in
                        if fileNameText.isEmpty {
                            let trim = val.trimmingCharacters(in: .whitespacesAndNewlines)
                            if MagnetLink.isMagnet(trim) {
                                fileNameText = MagnetLink.displayName(trim, fallbackLabel: "")
                            } else if let u = URL(string: trim), !u.lastPathComponent.isEmpty {
                                fileNameText = u.lastPathComponent
                            }
                        }
                    }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("保存文件名（磁力任务可留空自动识别）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("example.zip", text: $fileNameText)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("自定义请求头（可选，每行 Header: Value）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $headersText)
                    .font(.system(.caption, design: .monospaced))
                    .frame(height: 64)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
            }

            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("添加到队列") {
                    Task {
                        let cleanUrl = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
                        let parsedHeaders = parseHeaders(headersText)
                        let plat = MagnetLink.isMagnet(cleanUrl) ? DownloadPlatform.magnet : DownloadPlatform.generic
                        do {
                            _ = try await model.downloadManager.enqueue(
                                url: cleanUrl,
                                fileName: fileNameText.trimmingCharacters(in: .whitespacesAndNewlines),
                                headers: parsedHeaders,
                                platform: plat
                            )
                            model.refreshTasks()
                            model.showToast("已加入下载队列")
                            model.sidebarSelection = .tab(.downloads)
                            dismiss()
                        } catch {
                            model.showError(error.localizedDescription)
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func parseHeaders(_ text: String) -> [String: String] {
        var out = [String: String]()
        for line in text.split(separator: "\n") {
            let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = s.firstIndex(of: ":") else { continue }
            let k = String(s[..<colon]).trimmingCharacters(in: .whitespaces)
            let v = String(s[s.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !k.isEmpty && !v.isEmpty { out[k] = v }
        }
        return out
    }
}
