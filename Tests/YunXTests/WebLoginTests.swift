import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import YunXApp
import YunXCore
import YunXPlatforms

@MainActor
final class WebLoginTests: XCTestCase {
    private func put(_ name: String, _ value: String, domain: String, into store: WKHTTPCookieStore) async throws {
        let origin = try XCTUnwrap(URL(string: "https://\(domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")))/"))
        let cookie = try XCTUnwrap(HTTPCookie.cookies(withResponseHeaderFields: [
            "Set-Cookie": "\(name)=\(value); Domain=\(domain); Path=/; Secure; HttpOnly"
        ], for: origin).first)
        XCTAssertTrue(cookie.isHTTPOnly)
        await store.setCookie(cookie)
    }

    private func findWebView(_ view: NSView) -> WKWebView? {
        if let webView = view as? WKWebView { return webView }
        for child in view.subviews {
            if let found = findWebView(child) { return found }
        }
        return nil
    }

    private func present(_ site: WebLoginSite, session: WebLoginSession,
                         save: @escaping @MainActor (String) async throws -> Void) throws -> NSWindow {
        _ = NSApplication.shared
        var isolated = site
        isolated.url = URL(string: "about:blank")!
        let pane = WebLoginPane(site: isolated, session: session, buttonTitle: "保存", save: save)
        let host = NSHostingView(rootView: pane.frame(width: 680, height: 460))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 460),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        return window
    }

    func testMountedWebViewDetectsInitialQuarkLoginAndKeepsSessionsIsolated() async throws {
        let site = try XCTUnwrap(WebLoginSite.cloud(.quark))
        let session = WebLoginSession()
        var headers = [String]()
        let window = try present(site, session: session) { headers.append($0) }
        defer { window.close() }
        let webView = try XCTUnwrap(findWebView(XCTUnwrap(window.contentView)))
        let store = webView.configuration.websiteDataStore
        XCTAssertFalse(store.isPersistent)
        let cookies = store.httpCookieStore
        try await put("__pus", "user", domain: ".quark.cn", into: cookies)
        try await put("__puus", "session==", domain: "pan.quark.cn", into: cookies)
        try await put("__puus", "ignored", domain: "unrelated-quark.cn", into: cookies)
        for _ in 0..<100 where !session.saved { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertEqual(headers, ["__pus=user; __puus=session=="])
        await session.check(site, manual: true) { _ in XCTFail("不应重复保存") }
        let other = WebLoginSession()
        await other.check(site, manual: true) { _ in XCTFail("另一窗口不应读到登录信息") }
        XCTAssertTrue(other.hasError)
        XCTAssertTrue(other.status.contains("未检测到"))
    }

    func testBaiduWaitsForPanTokenAndStableLoginKeys() async throws {
        let site = try XCTUnwrap(WebLoginSite.cloud(.baidu))
        let session = WebLoginSession()
        let store = session.dataStore.httpCookieStore
        try await put("BDUSS", "account", domain: ".baidu.com", into: store)
        try await put("STOKEN", "wrong", domain: "passport.baidu.com", into: store)
        await session.check(site, manual: true) { _ in XCTFail("不能使用其它域的 STOKEN") }
        XCTAssertTrue(session.status.contains("STOKEN"))
        XCTAssertFalse(session.status.contains("account"))
        try await put("STOKEN", "pan", domain: ".pan.baidu.com", into: store)
        await session.check(site, manual: false) { _ in XCTFail("需两次稳定采样") }
        try await put("analytics", "new", domain: ".baidu.com", into: store)
        await session.check(site, manual: false) { header in
            XCTAssertEqual(BaiduCookie.fields(header), ["BDUSS": "account", "STOKEN": "pan", "analytics": "new"])
        }
        XCTAssertTrue(session.saved)
    }

    func testManualSaveReportsMissingCookieAndRetriesValidationWithoutWaiting() async throws {
        let site = try XCTUnwrap(WebLoginSite.cloud(.quark))
        let session = WebLoginSession()
        let store = session.dataStore.httpCookieStore
        try await put("__pus", "login", domain: ".quark.cn", into: store)
        await session.check(site, manual: true) { _ in XCTFail("缺少会话字段") }
        XCTAssertTrue(session.status.contains("__puus"))
        try await put("__puus", "second", domain: "drive-pc.quark.cn", into: store)
        await session.check(site, manual: false) { _ in
            XCTAssertTrue(session.isValidating)
            throw YunXError.network("网络连接失败")
        }
        XCTAssertTrue(session.hasError)
        XCTAssertTrue(session.status.contains("网络连接失败"))
        XCTAssertFalse(session.isValidating)
        await session.check(site, manual: false) { _ in XCTFail("自动重试过快") }
        await session.check(site, manual: true) { header in
            XCTAssertTrue(header.contains("__puus=second"))
            await session.check(site, manual: false) { _ in XCTFail("验证过程中不能重复保存") }
        }
        XCTAssertTrue(session.saved)
        XCTAssertFalse(session.hasError)
    }

    func testOtherWebLoginsIgnoreGuestAndForeignCookies() async throws {
        let cases: [(WebLoginSite?, [(String, String)])] = [
            (.cloud(.uc), [("__pus", ".uc.cn"), ("__puus", "drive.uc.cn")]),
            (.cloud(.pan115), [("UID", ".115.com"), ("SEID", "webapi.115.com")]),
            (.cloud(.c139), [("authorization", "mail.10086.cn")]),
            (.video(.bilibili), [("SESSDATA", ".bilibili.com")]),
            (.video(.xhs), [("web_session", ".xiaohongshu.com")])
        ]
        for (config, fields) in cases {
            let site = try XCTUnwrap(config)
            let session = WebLoginSession()
            let store = session.dataStore.httpCookieStore
            try await put("foreign", "unrelated", domain: "example.org", into: store)
            if site.detection == .xhs {
                try await put("web_session", "guest", domain: ".xiaohongshu.com", into: store)
            }
            await session.check(site, manual: false) { _ in
                XCTAssertEqual(site.detection, .xhs)
                throw YunXError.loginRequired("游客")
            }
            XCTAssertFalse(session.saved)
            XCTAssertFalse(session.hasError)
            for (name, domain) in fields { try await put(name, "test", domain: domain, into: store) }
            await session.check(site, manual: false) { header in
                XCTAssertEqual(Set(PlatformHelpers.cookieMap(from: header).keys), Set(fields.map { $0.0 }))
            }
            XCTAssertTrue(session.saved, site.url.host ?? "")
        }
        XCTAssertNil(WebLoginSite.video(.pixiv))
        XCTAssertNil(WebLoginSite.cloud(.xunlei))
    }

    func testLeavingPaneCancelsRunningValidation() async throws {
        let site = try XCTUnwrap(WebLoginSite.cloud(.quark))
        let session = WebLoginSession()
        let window = try present(site, session: session) { _ in
            try await Task.sleep(for: .seconds(8))
            XCTFail("关闭窗口后不能再保存凭据")
        }
        defer { window.close() }
        let store = session.dataStore.httpCookieStore
        try await put("__pus", "one", domain: ".quark.cn", into: store)
        try await put("__puus", "two", domain: ".quark.cn", into: store)
        for _ in 0..<100 where !session.isValidating { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertTrue(session.isValidating)
        window.contentView = nil
        for _ in 0..<50 where session.isValidating { try await Task.sleep(for: .milliseconds(40)) }
        XCTAssertFalse(session.isValidating)
        XCTAssertFalse(session.saved)
    }

    func testAllSevenWebLoginSitesZoomAndWindowMetrics() throws {
        let sevenSites: [WebLoginSite?] = [
            .cloud(.quark),
            .cloud(.uc),
            .cloud(.baidu),
            .cloud(.c139),
            .cloud(.pan115),
            .video(.bilibili),
            .video(.xhs)
        ]
        XCTAssertEqual(sevenSites.compactMap { $0 }.count, 7)
        XCTAssertNotNil(WebLoginSite.cloud(.baidu)?.autoOpenLoginScript)
        XCTAssertNil(WebLoginSite.cloud(.quark)?.autoOpenLoginScript)

        XCTAssertEqual(WebLoginZoom.clamp(0.1), WebLoginZoom.min)
        XCTAssertEqual(WebLoginZoom.clamp(4.0), WebLoginZoom.max)
        XCTAssertEqual(WebLoginZoom.zoomOut(1.0), 0.9)
        XCTAssertEqual(WebLoginZoom.zoomIn(1.0), 1.1)
        XCTAssertEqual(WebLoginZoom.label(0.8), "80%")

        let large = WebLoginWindowMetrics.initialSize(for: NSRect(x: 0, y: 0, width: 1728, height: 1080))
        XCTAssertEqual(large, WebLoginWindowMetrics.idealSize)
        let small = WebLoginWindowMetrics.initialSize(for: NSRect(x: 0, y: 0, width: 960, height: 680))
        XCTAssertEqual(small.width, 880)
        XCTAssertEqual(small.height, 584)
        let tiny = WebLoginWindowMetrics.initialSize(for: NSRect(x: 0, y: 0, width: 640, height: 480))
        XCTAssertEqual(tiny, WebLoginWindowMetrics.minSize)
    }

    func testLoginWebViewAppliesPageZoomAndAllowsMagnification() async throws {
        let site = try XCTUnwrap(WebLoginSite.cloud(.baidu))
        var isolated = site
        isolated.url = URL(string: "about:blank")!
        let session = WebLoginSession()
        _ = NSApplication.shared

        let host = NSHostingView(
            rootView: LoginWebView(site: isolated, dataStore: session.dataStore, pageZoom: 0.8)
                .frame(width: 720, height: 540)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 540),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()

        let webView = try XCTUnwrap(findWebView(XCTUnwrap(window.contentView)))
        XCTAssertTrue(webView.allowsMagnification)
        XCTAssertEqual(webView.pageZoom, 0.8, accuracy: 0.001)

        host.rootView = LoginWebView(site: isolated, dataStore: session.dataStore, pageZoom: 1.3)
            .frame(width: 720, height: 540)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(webView.pageZoom, 1.3, accuracy: 0.001)
    }

    func testLoginSheetSizingEnablesResizableSheetAndPreservesUserResize() async throws {
        _ = NSApplication.shared

        final class SheetToggleModel: ObservableObject {
            @Published var isWebLogin = true
            @Published var statusTick = 0
        }

        struct HostHarness: View {
            @ObservedObject var toggle: SheetToggleModel
            @State private var shown = true
            var body: some View {
                Color.clear
                    .frame(width: 1180, height: 760)
                    .sheet(isPresented: $shown) {
                        VStack {
                            Text("tick \(toggle.statusTick)")
                            if toggle.isWebLogin {
                                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                            } else {
                                Text("Manual").frame(height: 160)
                            }
                        }
                        .padding(20)
                        .loginSheetSizing(isWebLogin: toggle.isWebLogin, compactWidth: 480)
                    }
            }
        }

        let toggle = SheetToggleModel()
        let parent = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 1180, height: 760),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        parent.isReleasedWhenClosed = false
        parent.contentView = NSHostingView(rootView: HostHarness(toggle: toggle))
        parent.makeKeyAndOrderFront(nil)
        defer {
            if let sheet = parent.attachedSheet {
                parent.endSheet(sheet)
            }
            parent.close()
        }

        var sheetWindow: NSWindow?
        for _ in 0..<80 {
            if let attached = parent.attachedSheet,
               attached.styleMask.contains(.resizable),
               attached.contentMinSize == WebLoginWindowMetrics.minSize,
               attached.contentLayoutRect.width >= WebLoginWindowMetrics.minSize.width {
                sheetWindow = attached
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let sheet = try XCTUnwrap(sheetWindow, "网页登录 sheet 必须可拉伸")
        XCTAssertTrue(sheet.styleMask.contains(.resizable))
        XCTAssertEqual(sheet.contentMinSize, WebLoginWindowMetrics.minSize)
        XCTAssertGreaterThanOrEqual(sheet.contentLayoutRect.width, WebLoginWindowMetrics.minSize.width)
        XCTAssertGreaterThanOrEqual(sheet.contentLayoutRect.height, WebLoginWindowMetrics.minSize.height)

        // 模拟用户手工拉伸窗口，随后刷新 SwiftUI 状态，确保窗口尺寸不会被重置
        var resizedFrame = sheet.frame
        resizedFrame.size.width = 912
        resizedFrame.size.height = 640
        sheet.setFrame(resizedFrame, display: true)
        toggle.statusTick += 1
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sheet.frame.size.width, 912, accuracy: 2)
        XCTAssertEqual(sheet.frame.size.height, 640, accuracy: 2)

        // 切到手动凭据模式后再切回网页登录，恢复可拉伸和上次尺寸
        toggle.isWebLogin = false
        for _ in 0..<40 where sheet.styleMask.contains(.resizable) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(sheet.styleMask.contains(.resizable))

        toggle.isWebLogin = true
        for _ in 0..<40 where !sheet.styleMask.contains(.resizable) || sheet.contentMinSize != WebLoginWindowMetrics.minSize {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(sheet.styleMask.contains(.resizable))
        XCTAssertEqual(sheet.contentMinSize, WebLoginWindowMetrics.minSize)
        XCTAssertEqual(sheet.frame.size.width, 912, accuracy: 2)
        XCTAssertEqual(sheet.frame.size.height, 640, accuracy: 2)
    }

    func testBaiduAutoOpenLoginScriptClicksOnceOnLandingPageOnly() async throws {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: cfg)

        let landingHTML = """
        <html><body>
        <button class="bd-login-button__wrapper" onclick="window.__clicks=(window.__clicks||0)+1">去登录</button>
        </body></html>
        """
        webView.loadHTMLString(landingHTML, baseURL: URL(string: "https://pan.baidu.com/")!)
        for _ in 0..<60 where webView.isLoading { try await Task.sleep(for: .milliseconds(25)) }

        let script = WebLoginSite.baiduAutoOpenLoginScript
        _ = try await webView.evaluateJavaScript(script)
        _ = try await webView.evaluateJavaScript(script)
        let clicks = try await webView.evaluateJavaScript("window.__clicks || 0") as? Int
        XCTAssertEqual(clicks, 1)

        // 已登录后的 /disk/main 页面不应误触发点击
        webView.loadHTMLString(landingHTML, baseURL: URL(string: "https://pan.baidu.com/disk/main")!)
        for _ in 0..<60 where webView.isLoading { try await Task.sleep(for: .milliseconds(25)) }
        _ = try await webView.evaluateJavaScript(script)
        let mainClicks = try await webView.evaluateJavaScript("window.__clicks || 0") as? Int
        XCTAssertEqual(mainClicks, 0)
    }
}
