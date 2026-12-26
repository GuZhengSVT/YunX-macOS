// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (DownloadService.kt)

import AppKit
import UserNotifications
import YunXCore

@MainActor
final class DownloadNotifications: NSObject, UNUserNotificationCenterDelegate {
    private var openQueue: (() -> Void)?
    private var pendingOpen = false

    func install() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    func bind(_ model: AppModel, action: @escaping () -> Void) {
        openQueue = { [weak model] in
            model?.sidebarSelection = .tab(.downloads)
            action()
        }
        if pendingOpen {
            pendingOpen = false
            openQueue?()
        }
    }

    func requestPermission() async throws -> Bool {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            throw YunXError.unsupported("请从 YunX.app 打开应用后设置通知")
        }
        return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    func notify(_ tasks: [DownloadTaskSummary]) {
        guard !tasks.isEmpty, !NSApp.isActive, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let failed = tasks.filter { $0.status == .failed }.count
        let content = UNMutableNotificationContent()
        content.title = failed == 0 ? "下载完成" : "下载失败"
        if tasks.count == 1 {
            content.body = tasks[0].fileName
        } else {
            content.title = "下载管理"
            content.body = "\(tasks.count - failed) 个任务已完成，\(failed) 个任务失败"
        }
        content.threadIdentifier = "downloads"
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                             didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              response.notification.request.content.threadIdentifier == "downloads" else { return }
        await MainActor.run {
            if let openQueue { openQueue() }
            else { pendingOpen = true }
        }
    }
}
