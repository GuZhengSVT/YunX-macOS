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
    @State private var sortMediaByType = false
    @State private var gopeedHTTP = false
    @State private var maxConcurrent: Int = 3
    @State private var retryCount: Int = 3
    @State private var speedLimitMB: Int = 0
    @State private var customSpeedKBText: String = ""
    @State private var defaultThreads: Int = 32
    @State private var platformThreads: [CloudPlatform: Int] = [:]
    @State private var quarkNoSave: Bool = true
    @State private var baidu = BaiduP2PSettings()
    @State private var batchFolder: Bool = true
    @State private var mediaDetailed: Bool = false
    @State private var vivoMotionPair = false
    @State private var multiAccount: Bool = false
    @State private var multiSource: Bool = false

    var body: some View {
        Form {
            Section("保存路径与下载引擎") {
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

                Toggle("按类型存入图片、影片、音乐目录下的 YunX 文件夹", isOn: $sortMediaByType)
                    .disabled(model.settings.usesCustomDirectory)
                    .onChange(of: sortMediaByType) { _, value in model.settings.sortMediaByType = value }
                Text("自定义目录优先。配对实况图始终保存在同一下载目录。")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("普通 HTTP(S) 直链", selection: $gopeedHTTP) {
                    Text("内置下载器").tag(false)
                    Text("Gopeed").tag(true)
                }
                .onChange(of: gopeedHTTP) { _, value in model.settings.gopeedHTTPEnabled = value }
                if gopeedHTTP {
                    Text("新建普通直链任务优先使用 Gopeed。需凭据、限速、代理、多源、镜像回退、HLS、合轨或百度 P2P 的任务使用内置下载器。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                LabeledContent("Gopeed 辅助引擎") {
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
                Toggle("实况图导出为 iQOO Neo9S Pro+ 配对文件（JPG + MP4）", isOn: $vivoMotionPair)
                    .onChange(of: vivoMotionPair) { _, v in model.settings.vivoMotionPair = v }
                    .help("默认保存为单文件 Motion Photo。配对文件供导入支持该格式的安卓相册使用。")
                Toggle("启用多账号并发下载 (C1)", isOn: $multiAccount)
                    .onChange(of: multiAccount) { _, v in
                        model.settings.multiAccountDownload = v
                        if !v { multiSource = false }
                    }
                Toggle("启用单文件多源异账加速 (C2)", isOn: $multiSource)
                    .disabled(!multiAccount)
                    .onChange(of: multiSource) { _, v in model.settings.multiSourceDownload = v }
            }

            Section("百度网盘") {
                Toggle("优先使用 P2P 下载（实验性）", isOn: $baidu.enabled)
                Text("默认使用 HTTPS CDN。P2P 只下载，节点不可用时由 CDN 补齐。节点发现使用 HTTP，会向节点透露 IP 和资源标识。")
                    .font(.caption).foregroundStyle(.secondary)
                if baidu.enabled {
                    Stepper("并发分片数  \(baidu.workers)", value: $baidu.workers, in: 1...32)
                    Stepper("低速检测窗口  \(baidu.slowSeconds) 秒", value: $baidu.slowSeconds, in: 1...120)
                    TextField("低速切换阈值（KiB/s）", value: $baidu.slowKiBps, format: .number)
                    TextField("切换所需的最小剩余大小（KiB）", value: $baidu.minimumRemainingKiB, format: .number)
                }
            }
            .onChange(of: baidu) { _, value in
                model.settings.baiduP2P = value
                baidu = model.settings.baiduP2P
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
        sortMediaByType = model.settings.sortMediaByType
        gopeedHTTP = model.settings.gopeedHTTPEnabled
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
        baidu = model.settings.baiduP2P
        batchFolder = model.settings.batchDownloadFolderEnabled
        mediaDetailed = model.settings.mediaNamingDetailed
        vivoMotionPair = model.settings.vivoMotionPair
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
    @AppStorage("quick_resolve_menu") private var quickResolveMenu = true
    @State private var saveHistory = true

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

            Section("文件与图集") {
                Toggle("图集连续滚动（关闭后每页显示 10 张）", isOn: $model.videoImageInfiniteScroll)
                Toggle("长文件名自动换行（最多 3 行）", isOn: $model.fileNameMultiLine)
            }

            Section("便利性与更新选项") {
                Toggle("在菜单栏显示快捷解析", isOn: $quickResolveMenu)
                Toggle("在菜单栏显示实时下载总速度", isOn: $model.showMenuDownloadSpeed)
                    .disabled(!quickResolveMenu)
                Toggle("下载时阻止 Mac 自动睡眠（屏幕可正常关闭）", isOn: $model.keepDownloadWhenLocked)
                Toggle("后台下载完成或失败时通知我", isOn: Binding(
                    get: { model.notificationsEnabled },
                    set: { enabled in Task { await model.setDownloadNotifications(enabled) } }
                ))
                .disabled(model.requestingNotifications)
                Toggle("在本机记录解析历史（含分享提取码，最多 200 条）", isOn: $saveHistory)
                    .onChange(of: saveHistory) { _, v in model.settings.resolveHistoryEnabled = v }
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
            saveHistory = model.settings.resolveHistoryEnabled
            clipboardSuggest = model.settings.clipboardSuggestEnabled
            cloudThumbs = model.settings.cloudThumbnails
            acceptPre = model.settings.acceptPrereleaseUpdate
        }
    }
}

private struct DiagnosticsAndAboutTab: View {
    @ObservedObject var model: AppModel

    @State private var diagnosticEnabled = false
    @State private var fullFileSha256 = false
    @State private var entryCount = 0

    var body: some View {
        Form {
            Section("诊断日志（已内置敏感凭据自动脱敏）") {
                Toggle("开启详细下载与网络诊断日志", isOn: $diagnosticEnabled)
                    .onChange(of: diagnosticEnabled) { _, v in
                        model.settings.diagnosticMode = v
                        DiagnosticLog.shared.isDiagnosticEnabled = v
                    }
                Toggle("合并下载分片时在诊断日志记录整文件 SHA-256", isOn: $fullFileSha256)
                    .disabled(!diagnosticEnabled)
                    .onChange(of: fullFileSha256) { _, value in model.settings.fullFileSha256 = value }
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
                Text("云析 YunX-macOS 是基于 CYQawa/YunX（commit ae85eb0，AGPL-3.0）构建的原生 macOS 移植版，完全遵循 GNU Affero General Public License v3.0 开源。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("随包独立的命令行下载辅助引擎 YunXGopeedHelper 基于 GopeedLab/gopeed v2.0.0 构建，采用 GNU General Public License v3.0。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            diagnosticEnabled = model.settings.diagnosticMode
            fullFileSha256 = model.settings.fullFileSha256
            entryCount = DiagnosticLog.shared.snapshot().count
        }
    }
}
