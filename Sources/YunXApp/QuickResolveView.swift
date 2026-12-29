// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (FloatResolveActivity.kt / DownloadTileService.kt)

import AppKit
import SwiftUI
import YunXCore
import YunXPlatforms

/// 独立输入和解析结果，只有显式打开主窗口时才替换工作区。
struct QuickResolveView: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var input = ""
    @State private var pwd = ""
    @State private var outcome: UnifiedResolveOutcome?
    @State private var message = ""
    @State private var busy = false
    @State private var resolution: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("云析快捷解析", systemImage: "icloud.and.arrow.down").font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                if let resolution {
                    Button("取消") { resolution.cancel() }
                }
                Button("下载管理") { open(.downloads) }
                Button("主窗口") { open(.resolve) }
            }
            if let outcome {
                result(outcome)
                HStack {
                    Button("返回输入") { self.outcome = nil; message = "" }
                    Spacer()
                    Button("在主窗口继续") { handOff(outcome) }
                        .disabled(model.isResolving)
                }
                .disabled(busy)
            } else {
                TextField("粘贴分享链接、视频或口令", text: $input, axis: .vertical)
                    .lineLimit(2...5)
                    .onChange(of: input) { _, text in
                        pwd = ShareLinkParser.parse(text)?.pwd ?? C139KoulingParser.parse(text)?.password ?? ""
                        message = ""
                    }
                    .disabled(busy)
                HStack {
                    TextField("提取码（可选）", text: $pwd)
                    Button("粘贴") {
                        input = NSPasteboard.general.string(forType: .string) ?? ""
                    }
                    Button("解析") { resolution = run { try await resolve() } }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(model.isResolving || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .disabled(busy)
            }
            if !message.isEmpty {
                Text(message).font(.callout).foregroundStyle(.secondary).lineLimit(3)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(16).frame(width: 390)
    }

    @ViewBuilder
    private func result(_ value: UnifiedResolveOutcome) -> some View {
        switch value {
        case .video(let video):
            Text(video.title.isEmpty ? video.platform.displayName : video.title).lineLimit(2).bold()
            if let notice = video.notice {
                Text(notice).font(.caption).foregroundStyle(.orange).lineLimit(2)
            }
            resultList {
                ForEach(video.medias.indices, id: \.self) { idx in
                    let item = video.medias[idx]
                    let name = item.partLabel.isEmpty ? item.fileName : item.partLabel
                    downloadRow(item.quality.isEmpty ? name : "\(item.quality) · \(name)") { try await model.enqueueMedia(item) }
                }
            }
        case .cloudShare(let session, let files, _), .githubRepo(let session, _, let files), .githubAccount(let session, let files):
            Text(session.title).lineLimit(1).bold()
            resultList {
                ForEach(files) { file in
                    if file.isdir {
                        Button { handOff(value) } label: {
                            Label(file.fname, systemImage: "folder").lineLimit(1)
                        }.buttonStyle(.link).disabled(model.isResolving).help("在主窗口浏览目录")
                    } else {
                        downloadRow(file.fname) {
                            let item = try await model.resolveService.resolveCloudDownload(session: session, file: file)
                            try await model.downloadManager.enqueue(
                                url: item.link.downloadUrl, fileName: item.link.filename, headers: item.headers,
                                platform: session.platform.downloadPlatform, expectedSize: item.link.size,
                                fallbackUrl: item.fallbackUrl, altSources: item.altSources,
                                cleanupId: item.link.cleanupDirFid ?? "", tempTransferId: item.link.tempTransferId,
                                baiduPlan: item.link.baiduPlan
                            )
                        }
                    }
                }
            }
        case .githubDirectFile(let link, let fallback):
            downloadRow(link.filename) {
                try await model.downloadManager.enqueue(
                    url: link.downloadUrl, fileName: link.filename, headers: link.headers,
                    platform: DownloadPlatform.github, expectedSize: link.size, fallbackUrl: fallback
                )
            }
        case .magnet, .directHttp:
            EmptyView()
        }
    }

    private func resultList<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) { content() }
        }
        .frame(maxHeight: 210).disabled(busy)
    }

    private func downloadRow(_ title: String, action: @escaping @MainActor () async throws -> Void) -> some View {
        HStack {
            Text(title).lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("下载") {
                run {
                    try await action()
                    message = "已加入下载队列 · \(title)"
                }
            }.disabled(busy)
        }
    }

    @discardableResult
    private func run(_ action: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        busy = true
        message = ""
        return Task {
            defer {
                busy = false
                resolution = nil
            }
            do { try await action() }
            catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    private func resolve() async throws {
        let result = try await model.resolveService.resolve(input: input, passcode: pwd)
        try Task.checkCancellation()
        model.refreshHistory()
        switch result {
        case .magnet, .directHttp: handOff(result)
        default: outcome = result
        }
    }

    private func handOff(_ result: UnifiedResolveOutcome) {
        guard !model.isResolving else { return }
        model.clearResolveResult()
        model.linkInput = input
        model.passcodeInput = pwd
        open(.resolve)
        model.presentOutcome(result)
    }

    private func open(_ tab: MainTab) {
        model.sidebarSelection = .tab(tab)
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }
}
