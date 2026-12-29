// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import AppKit
import SwiftUI
import YunXCore

@main
public struct YunXMacApp: App {
    @StateObject private var model = AppModel()
    @AppStorage("quick_resolve_menu") private var quickResolveMenu = true

    public init() {}

    public var body: some Scene {
        Window("云析 YunX", id: "main") {
            MainSidebarView(model: model)
                .frame(minWidth: 1020, minHeight: 680)
                .preferredColorScheme(preferredScheme)
                .onOpenURL { url in
                    model.handleIncomingURL(url)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    model.checkClipboardOnActivate()
                }
                .task {
                    await model.bootstrap()
                }
        }
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建链接解析") {
                    model.sidebarSelection = .tab(.resolve)
                    model.clearResolveResult()
                    model.resolveInputFocusTrigger += 1
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("新建手动 / 磁力下载…") {
                    model.manualDownloadInitialUrl = ""
                    model.showAddManualDownloadSheet = true
                }
                .keyboardShortcut("d", modifiers: .command)

                Divider()

                Button("导入 / 导出 .yunx 账号备份…") {
                    model.pendingBackupFileText = nil
                    model.showAuthBackupSheet = true
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])
            }

            CommandMenu("导航") {
                Button("链接解析") { model.sidebarSelection = .tab(.resolve) }
                    .keyboardShortcut("1", modifiers: .command)
                Button("网盘与账号") { model.sidebarSelection = .tab(.accounts) }
                    .keyboardShortcut("2", modifiers: .command)
                Button("下载管理") { model.sidebarSelection = .tab(.downloads) }
                    .keyboardShortcut("3", modifiers: .command)
                Button("收藏夹") { model.sidebarSelection = .tab(.bookmarks) }
                    .keyboardShortcut("4", modifiers: .command)
                Button("解析历史") { model.sidebarSelection = .tab(.history) }
                    .keyboardShortcut("5", modifiers: .command)
            }

            CommandMenu("下载控制") {
                Button("全部继续") {
                    model.downloadManager.resumeAll()
                    model.refreshTasks()
                }
                Button("全部暂停") {
                    Task {
                        await model.downloadManager.pauseAll()
                        model.refreshTasks()
                    }
                }
                Divider()
                Button("回收待清理的云端临时目录") {
                    Task { await model.cleanupAllEligibleTempItems() }
                }
            }
        }

        MenuBarExtra(isInserted: $quickResolveMenu) {
            QuickResolveView(model: model)
                .preferredColorScheme(preferredScheme)
        } label: {
            let speed = model.menuDownloadSpeed
            HStack(spacing: 4) {
                Image(systemName: "icloud.and.arrow.down").accessibilityLabel("云析快捷解析")
                if !speed.isEmpty { Text(speed).monospacedDigit() }
            }
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(model: model)
                .preferredColorScheme(preferredScheme)
        }
    }

    private var preferredScheme: ColorScheme? {
        switch model.appearanceMode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}
