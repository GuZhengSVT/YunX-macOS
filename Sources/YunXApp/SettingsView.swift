// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import YunXCore
import YunXEngine
import YunXPlatforms

public struct SettingsView: View {
    @ObservedObject public var model: AppModel

    public var body: some View {
        TabView {
            DownloadSettingsTab(model: model)
                .tabItem { Label("下载与引擎", systemImage: "arrow.down.circle") }

            NetworkSettingsTab(model: model)
                .tabItem { Label("网络与代理", systemImage: "network") }

            BehaviorSettingsTab(model: model)
                .tabItem { Label("界面与行为", systemImage: "slider.horizontal.3") }

            DiagnosticsAndAboutTab(model: model)
                .tabItem { Label("诊断与关于", systemImage: "info.circle") }
        }
        .padding(20)
        .frame(width: 680, height: 520)
    }
}

private struct DownloadSettingsTab: View {
    @ObservedObject var model: AppModel

    @State private var downloadDirPath: String = ""
    @State private var maxConcurrent: Int = 3
    @State private var retryCount: Int = 3
    @State private var speedLimitMB: Int = 0
    @State private var customSpeedKBText: String = ""
    @State private var defaultThreads: Int = 32
    @State private var platformThreads: [CloudPlatform: Int] = [:]
    @State private var quarkNoSave: Bool = true
    @State private var batchFolder: Bool = true
    @State private var mediaDetailed: Bool = false
    @State private var multiAccount: Bool = false
    @State private var multiSource: Bool = false

    var body: some View {
        Form {
            Section("保存路径与磁力引擎") {
                HStack {
                    Text(downloadDirPath)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("选择目录…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        if panel.runModal() == .OK, let u = panel.url {
                            model.settings.setDownloadDirectory(u)
                            downloadDirPath = u.path
                        }
                    }
                    Button("恢复默认") {
                        model.settings.setDownloadDirectory(nil)
                        downloadDirPath = model.settings.downloadDirectoryURL.path
                    }
                }

                LabeledContent("Gopeed 磁力辅助引擎") {
                    if let helperURL = GopeedHelperManager.shared.resolveBinaryURL() {
                        Label("已就绪 (\(helperURL.lastPathComponent))", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Label("未检测到 YunXGopeedHelper（HTTP/HLS 下载不受影响）", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
            }

            Section("并发、重试与限速") {
                Picker("最大同时下载任务数", selection: $maxConcurrent) {
                    ForEach([1, 2, 3, 5, 8], id: \.self) { n in
                        Text("\(n)").tag(n)
                    }
                }
                .onChange(of: maxConcurrent) { _, v in
                    model.settings.maxConcurrentDownloads = v
                    Task { await GopeedHelperManager.shared.updateMaxRunning(v) }
                }

                Picker("自动重试次数", selection: $retryCount) {
                    ForEach([0, 1, 2, 3, 5, 8, 10], id: \.self) { n in
                        Text("\(n)").tag(n)
                    }
                }
                .onChange(of: retryCount) { _, v in model.settings.downloadRetryCount = v }

                HStack {
                    Picker("全局限速", selection: $speedLimitMB) {
                        Text("不限速").tag(0)
                        Text("1 MB/s").tag(1)
                        Text("2 MB/s").tag(2)
                        Text("5 MB/s").tag(5)
                        Text("10 MB/s").tag(10)
                        Text("自定义 KB/s").tag(-1)
                    }
                    .onChange(of: speedLimitMB) { _, val in
                        if val >= 0 {
                            model.settings.downloadSpeedLimitBps = Int64(val) * 1024 * 1024
                        }
                    }
                    if speedLimitMB == -1 {
                        TextField("KB/s", text: $customSpeedKBText)
                            .frame(width: 80)
                        Button("应用") {
                            if let kb = Int64(customSpeedKBText), kb > 0 {
                                model.settings.downloadSpeedLimitBps = kb * 1024
                            }
                        }
                    }
                }
            }

            Section("下载行为与命名策略") {
                Toggle("夸克优先尝试免转存直链下载", isOn: $quarkNoSave)
                    .onChange(of: quarkNoSave) { _, v in model.settings.quarkNoSaveDownload = v }
                Toggle("多文件下载按分享目录 / 图集标题分文件夹存放", isOn: $batchFolder)
                    .onChange(of: batchFolder) { _, v in model.settings.batchDownloadFolderEnabled = v }
                Toggle("视频与图集使用详细媒体命名（平台_作者_标题_时间_序号）", isOn: $mediaDetailed)
                    .onChange(of: mediaDetailed) { _, v in model.settings.mediaNamingDetailed = v }
                Toggle("启用多账号并发下载 (C1)", isOn: $multiAccount)
                    .onChange(of: multiAccount) { _, v in
                        model.settings.multiAccountDownload = v
                        if !v { multiSource = false }
                    }
                Toggle("启用单文件多源异账加速 (C2)", isOn: $multiSource)
                    .disabled(!multiAccount)
                    .onChange(of: multiSource) { _, v in model.settings.multiSourceDownload = v }
            }

            Section("各平台下载线程数（迅雷固定锁定 8 线程）") {
                Picker("全局默认 / 通用 / 视频", selection: $defaultThreads) {
                    ForEach(SettingsStore.threadOptions, id: \.self) { t in Text("\(t) 线程").tag(t) }
                }
                .onChange(of: defaultThreads) { _, v in model.settings.defaultDownloadThreads = v }

                ForEach(CloudPlatform.allCases) { plat in
                    if plat == .xunlei {
                        LabeledContent(plat.displayName) {
                            Text("8 线程（平台固定上限）")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Picker(plat.displayName, selection: Binding(
                            get: { platformThreads[plat] ?? defaultThreads },
                            set: { newVal in
                                platformThreads[plat] = newVal
                                model.settings.setDownloadThreads(newVal, for: plat.downloadPlatform)
                            }
                        )) {
                            ForEach(SettingsStore.threadOptions, id: \.self) { t in Text("\(t) 线程").tag(t) }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { load() }
    }

    private func load() {
        downloadDirPath = model.settings.downloadDirectoryURL.path
        maxConcurrent = model.settings.maxConcurrentDownloads
        retryCount = model.settings.downloadRetryCount
        let bps = model.settings.downloadSpeedLimitBps
        if bps == 0 {
            speedLimitMB = 0
        } else if bps % (1024 * 1024) == 0, [1, 2, 5, 10].contains(Int(bps / (1024 * 1024))) {
            speedLimitMB = Int(bps / (1024 * 1024))
        } else {
            speedLimitMB = -1
            customSpeedKBText = String(bps / 1024)
        }
        defaultThreads = model.settings.defaultDownloadThreads
        for p in CloudPlatform.allCases {
            platformThreads[p] = model.settings.downloadThreads(for: p.downloadPlatform)
        }
        quarkNoSave = model.settings.quarkNoSaveDownload
        batchFolder = model.settings.batchDownloadFolderEnabled
        mediaDetailed = model.settings.mediaNamingDetailed
        multiAccount = model.settings.multiAccountDownload
        multiSource = model.settings.multiSourceDownload
    }
}

private struct NetworkSettingsTab: View {
    @ObservedObject var model: AppModel

    @State private var proxyEnabled = false
    @State private var proxyHost = ""
    @State private var proxyPortText = "7890"
    @State private var githubMirror = ""

    var body: some View {
        Form {
            Section("HTTP 代理设置（全局生效）") {
                Toggle("启用自定义 HTTP 代理", isOn: $proxyEnabled)
                TextField("代理主机（如 127.0.0.1）", text: $proxyHost)
                TextField("端口（如 7890）", text: $proxyPortText)
                HStack {
                    Spacer()
                    Button("应用代理配置") {
                        let cleanHost = proxyHost.trimmingCharacters(in: .whitespacesAndNewlines)
                        let port = Int(proxyPortText) ?? SettingsStore.defaultProxyPort
                        if proxyEnabled && (cleanHost.isEmpty || !(1...65535).contains(port)) {
                            model.showError("启用代理时请填写有效的主机与端口 (1-65535)")
                            return
                        }
                        model.settings.proxyEnabled = proxyEnabled
                        model.settings.proxyHost = cleanHost
                        model.settings.proxyPort = port
                        HTTPClient.shared.configure(from: model.settings)
                        model.showToast(proxyEnabled ? "已启用代理 \(cleanHost):\(port)" : "已关闭自定义代理")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Section("GitHub 加速镜像") {
                TextField("镜像前缀（如 https://cdn.gh-proxy.org/）", text: $githubMirror)
                HStack {
                    Button("恢复默认镜像") {
                        githubMirror = SettingsStore.defaultGitHubMirrorPrefix
                        model.settings.githubMirrorPrefix = nil
                    }
                    Spacer()
                    Button("保存镜像前缀") {
                        model.settings.githubMirrorPrefix = githubMirror
                        model.showToast("已更新 GitHub 镜像前缀")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            proxyEnabled = model.settings.proxyEnabled
            proxyHost = model.settings.proxyHost
            proxyPortText = String(model.settings.proxyPort)
            githubMirror = model.settings.effectiveGitHubMirrorPrefix
        }
    }
}

private struct BehaviorSettingsTab: View {
    @ObservedObject var model: AppModel

    @State private var appearance: AppAppearanceMode = .system
    @State private var clipboardSuggest: Bool = true
    @State private var cloudThumbs: Bool = true
    @State private var acceptPre: Bool = false

    var body: some View {
        Form {
            Section("外观主题") {
                Picker("颜色外观", selection: $appearance) {
                    ForEach(AppAppearanceMode.allCases, id: \.self) { m in
                        Text(m.title).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: appearance) { _, val in
                    model.settings.appearanceMode = val
                    model.appearanceMode = val
                }
            }

            Section("便利性与更新选项") {
                Toggle("窗口聚焦时自动识别剪贴板中的链接", isOn: $clipboardSuggest)
                    .onChange(of: clipboardSuggest) { _, v in
                        model.settings.clipboardSuggestEnabled = v
                        if !v { model.clipboardSuggestion = nil }
                    }
                Toggle("网盘文件列表显示图片缩略图", isOn: $cloudThumbs)
                    .onChange(of: cloudThumbs) { _, v in model.settings.cloudThumbnails = v }
                Toggle("检查更新时包含预发布测试版 (Beta/RC)", isOn: $acceptPre)
                    .onChange(of: acceptPre) { _, v in model.settings.acceptPrereleaseUpdate = v }
            }

            Section("账号备份") {
                Button("打开 .yunx 备份导入与导出…") {
                    model.pendingBackupFileText = nil
                    model.showAuthBackupSheet = true
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            appearance = model.settings.appearanceMode
            clipboardSuggest = model.settings.clipboardSuggestEnabled
            cloudThumbs = model.settings.cloudThumbnails
            acceptPre = model.settings.acceptPrereleaseUpdate
        }
    }
}

private struct DiagnosticsAndAboutTab: View {
    @ObservedObject var model: AppModel

    @State private var diagnosticEnabled = false
    @State private var entryCount = 0

    var body: some View {
        Form {
            Section("诊断日志（已内置敏感凭据自动脱敏）") {
                Toggle("开启详细下载与网络诊断日志", isOn: $diagnosticEnabled)
                    .onChange(of: diagnosticEnabled) { _, v in
                        model.settings.diagnosticMode = v
                        DiagnosticLog.shared.isDiagnosticEnabled = v
                    }
                LabeledContent("当前环形日志条目") {
                    Text("\(entryCount) 条")
                }
                HStack {
                    Button("清空日志") {
                        DiagnosticLog.shared.clear()
                        entryCount = 0
                    }
                    Button("导出脱敏日志…") {
                        let panel = NSSavePanel()
                        panel.nameFieldStringValue = "yunx_diagnostic_\(Int(Date().timeIntervalSince1970)).log"
                        panel.allowedContentTypes = [.plainText, .log]
                        if panel.runModal() == .OK, let u = panel.url {
                            try? DiagnosticLog.shared.exportText().write(to: u, atomically: true, encoding: .utf8)
                            model.showToast("已导出诊断日志")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Section("版本与更新") {
                LabeledContent("当前版本") {
                    Text("v\(UpdateChecker.currentVersion) (macOS arm64)")
                }
                Button(model.isCheckingUpdate ? "正在检查更新…" : "立即检查 GitHub Releases 更新") {
                    Task { await model.checkUpdatesManually() }
                }
                .disabled(model.isCheckingUpdate)
            }

            Section("开源协议与上游致谢") {
                Text("云析 YunX-macOS 是基于 CYQawa/YunX（commit 0a651c4，AGPL-3.0）构建的原生 macOS 移植版，完全遵循 GNU Affero General Public License v3.0 开源。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("随包独立的命令行磁力辅助引擎 YunXGopeedHelper 基于 GopeedLab/gopeed v2.0.0 构建，采用 GNU General Public License v3.0。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            diagnosticEnabled = model.settings.diagnosticMode
            entryCount = DiagnosticLog.shared.snapshot().count
        }
    }
}
