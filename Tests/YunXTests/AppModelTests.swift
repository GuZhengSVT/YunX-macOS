import AppKit
import SwiftUI
import XCTest
@testable import YunXApp
import YunXCore
import YunXPlatforms

@MainActor
final class AppModelTests: XCTestCase {
    private func model() throws -> AppModel {
        let db = try YunXDatabase(path: ":memory:")
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "YunX.test.\(UUID())")!)
        return AppModel(database: db, settings: settings, secretStore: InMemorySecretStore())
    }

    func testReopenHistoryPresentsFileWithoutStartingDownload() async throws {
        let app = try model()
        app.passcodeInput = "old"
        let file = "https://github.com/example/repo/releases/download/v1.0/file.zip"
        await app.startResolve(overrideInput: file)
        XCTAssertEqual(app.history.map(\.link), [file])
        XCTAssertEqual(app.pendingDownloadLinkPrompt?.fallbackUrl, file)
        XCTAssertEqual(app.pendingDownloadLinkPrompt?.file.fname, "file.zip")
        XCTAssertEqual(app.passcodeInput, "")
        XCTAssertTrue(try app.database.fetchTaskSummaries().isEmpty)
        let entry = try XCTUnwrap(app.history.first)
        app.bookmarkHistory(entry)
        app.bookmarkHistory(entry)
        XCTAssertEqual(app.bookmarks.count, 1)
        XCTAssertTrue(app.bookmarkedResources.contains(entry.id))
        app.pendingDownloadLinkPrompt = nil
        app.presentOutcome(.video(VideoParseResult(platform: .douyin, title: "test", medias: [], originalUrl: "")))
        await app.startResolve(overrideInput: "https://example.org/new.bin")
        XCTAssertNil(app.currentOutcome)
        XCTAssertTrue(app.showAddManualDownloadSheet)
        XCTAssertEqual(app.manualDownloadInitialUrl, "https://example.org/new.bin")
        XCTAssertEqual(app.history.map(\.link), [file])
        XCTAssertFalse(app.notificationsEnabled)
    }

    func testHistoryAndQuickPanelLayout() async throws {
        _ = NSApplication.shared
        let app = try model()
        let entries = [
            ResolveHistoryRecord.make(link: "https://pan.quark.cn/s/abc", pwd: "1234", title: "旅行照片", detail: "12 项文件"),
            ResolveHistoryRecord.make(link: "https://www.bilibili.com/zh-Hant/video/BV1aB23cD45f", title: "沿着海岸线骑行", author: "示例作者 @12345", detail: "1 个视频"),
            ResolveHistoryRecord.make(link: "https://github.com/example/project", title: "example/project", detail: "仓库")
        ]
        for item in entries { try app.database.recordHistory(XCTUnwrap(item)) }
        app.refreshHistory()
        app.bookmarkHistory(try XCTUnwrap(entries[0]))
        app.toastMessage = nil
        app.sidebarSelection = .tab(.history)
        try await checkLayout(MainSidebarView(model: app), width: 1020, height: 680, name: "history")
        try await checkLayout(QuickResolveView(model: app), width: 390, height: 145, name: "quick")
    }

    private func checkLayout(_ content: some View, width: CGFloat, height: CGFloat, name: String) async throws {
        let host = NSHostingView(rootView: content.frame(width: width, height: height)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize.width, width, accuracy: 1)
        XCTAssertEqual(host.fittingSize.height, height, accuracy: 1)
        if let path = ProcessInfo.processInfo.environment["YUNX_TEST_RENDER_DIR"] {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("\(name).png"))
        }
    }
}
