// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import AppKit
import SwiftUI
import YunXCore
import YunXEngine
import YunXPlatforms

public struct MainSidebarView: View {
    @ObservedObject public var model: AppModel
    @Environment(\.openWindow) private var openWindow

    private var activeTaskCount: Int {
        model.tasks.filter { $0.status == .downloading || $0.status == .pending }.count
    }

    private var loggedInCloudPlatforms: [CloudPlatform] {
        model.settings.driveAccountOrder.filter { !(model.cloudAccounts[$0] ?? []).isEmpty }
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            NavigationSplitView {
                List(selection: $model.sidebarSelection) {
                    Section("工作区") {
                        ForEach(MainTab.allCases) { tab in
                            NavigationLink(value: SidebarSelection.tab(tab)) {
                                HStack {
                                    Label(tab.title, systemImage: tab.symbolName)
                                    Spacer()
                                    if tab == .downloads && activeTaskCount > 0 {
                                        Text("\(activeTaskCount)")
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Color.accentColor, in: Capsule())
                                            .foregroundStyle(.white)
                                    }
                                }
                            }
                        }
                    }

                    if !loggedInCloudPlatforms.isEmpty {
                        Section("已登录个人网盘") {
                            ForEach(loggedInCloudPlatforms) { plat in
                                NavigationLink(value: SidebarSelection.personalDrive(plat)) {
                                    Label(plat.displayName, systemImage: "folder.fill")
                                }
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .navigationSplitViewColumnWidth(min: 200, ideal: 225, max: 270)
            } detail: {
                detailView
            }

            // 上传 / 递归收集进度悬浮条
            if model.isUploading, let prog = model.uploadProgress {
                uploadBanner(prog)
                    .padding(14)
            } else if let recText = model.recursiveProgressText {
                recursiveBanner(recText)
                    .padding(14)
            }

            if let toast = model.toastMessage {
                Text(toast)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(radius: 6)
                    .padding(.bottom, 22)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onAppear {
            model.downloadNotifications.bind(model) { [openWindow] in
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
        }
        .sheet(isPresented: $model.showAddManualDownloadSheet) {
            AddManualDownloadSheet(model: model, initialUrl: model.manualDownloadInitialUrl)
        }
        .sheet(item: $model.pendingDownloadLinkPrompt) { prompt in
            DownloadLinkSheet(model: model, prompt: prompt)
        }
        .sheet(item: $model.activePreview) { previewSession in
            PreviewSheetView(model: model, session: previewSession)
        }
        .sheet(item: $model.activeCloudLogin) { target in
            CloudLoginSheet(model: model, target: target)
        }
        .sheet(item: $model.activeVideoLogin) { plat in
            VideoLoginSheet(model: model, platform: plat)
        }
        .sheet(isPresented: $model.showAuthBackupSheet) {
            AuthImportSheet(model: model)
        }
        .sheet(item: $model.availableUpdate) { rel in
            UpdateReleaseSheet(release: rel)
        }
        .alert(model.alertTitle ?? "提示", isPresented: .init(get: { model.alertMessage != nil }, set: { if !$0 { model.alertMessage = nil } })) {
            Button("确定", role: .cancel) { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
    }

    @ViewBuilder
    private var detailView: some View {
        switch model.sidebarSelection {
        case .tab(.resolve), .none:
            ResolveView(model: model)
        case .tab(.accounts):
            AccountHubView(model: model)
        case .tab(.downloads):
            DownloadQueueView(model: model)
        case .tab(.bookmarks):
            BookmarkView(model: model)
        case .tab(.history):
            ResolveHistoryView(model: model)
        case .personalDrive(let plat):
            PersonalDriveBrowserView(model: model, platform: plat)
        }
    }

    private func uploadBanner(_ prog: UploadProgress) -> some View {
        HStack(spacing: 12) {
            ProgressView(value: Double(prog.sentBytes), total: Double(max(1, prog.totalBytes)))
                .frame(width: 140)
            VStack(alignment: .leading, spacing: 2) {
                Text("正在上传 (\(prog.index)/\(prog.total))：\(prog.fileName)")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Text("\(prog.phase.displayText) · \(FormattingHelpers.formatBytes(prog.sentBytes)) / \(FormattingHelpers.formatBytes(prog.totalBytes))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Button("取消") {
                model.uploadRunner.cancel()
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .shadow(radius: 5)
    }

    private func recursiveBanner(_ text: String) -> some View {
        HStack(spacing: 12) {
            ProgressView()
                .controlSize(.small)
            Text(text)
                .font(.caption)
            Button("取消") {
                model.recursiveTask?.cancel()
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .shadow(radius: 5)
    }
}

private struct UpdateReleaseSheet: View {
    let release: AppUpdateRelease
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("发现新版本 \(release.version)", systemImage: "sparkles")
                .font(.headline)
            if release.isPrerelease {
                Text("预发布版本")
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.15), in: Capsule())
                    .foregroundStyle(.orange)
            }
            ScrollView {
                Text(release.notes.isEmpty ? "暂无更新说明" : release.notes)
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)

            HStack {
                Spacer()
                Button("稍后") { dismiss() }
                if !release.dmgAssetUrl.isEmpty, let url = URL(string: release.dmgAssetUrl) {
                    Button("下载 DMG 安装包") {
                        NSWorkspace.shared.open(url)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                } else if let html = URL(string: release.htmlUrl) {
                    Button("前往 GitHub 查看") {
                        NSWorkspace.shared.open(html)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}
