// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (WebLoginAutoDetect.kt / *LoginScreen.kt)

import AppKit
import SwiftUI
import WebKit
import YunXCore
import YunXPlatforms

enum WebLoginZoom {
    static let min: CGFloat = 0.5
    static let max: CGFloat = 2.0
    static let defaultValue: CGFloat = 1.0
    static let step: CGFloat = 0.1

    static func clamp(_ value: CGFloat) -> CGFloat {
        let clamped = Swift.min(max, Swift.max(min, value))
        return (clamped * 100).rounded() / 100
    }

    static func zoomOut(_ current: CGFloat) -> CGFloat {
        clamp(current - step)
    }

    static func zoomIn(_ current: CGFloat) -> CGFloat {
        clamp(current + step)
    }

    static func label(_ value: CGFloat) -> String {
        "\(Int((clamp(value) * 100).rounded()))%"
    }
}

enum WebLoginWindowMetrics {
    static let minSize = CGSize(width: 720, height: 540)
    static let idealSize = CGSize(width: 1060, height: 720)

    static func initialSize(for visibleFrame: NSRect?) -> CGSize {
        guard let visibleFrame, visibleFrame.width > 0, visibleFrame.height > 0 else {
            return idealSize
        }
        let maxW = floor(visibleFrame.width - 80)
        let maxH = floor(visibleFrame.height - 96)
        return CGSize(
            width: max(minSize.width, min(idealSize.width, maxW)),
            height: max(minSize.height, min(idealSize.height, maxH))
        )
    }
}

struct WebLoginSite {
    enum Detection { case standard, baidu, xhs }

    var url: URL
    let domains: [String] // 同名字段优先采用排在前面的域
    let requiredKeys: [String]
    var userAgent = PlatformHelpers.chromeDesktopUA
    var viewportWidth: Int?
    var detection: Detection = .standard
    var autoOpenLoginScript: String? = nil

    static let baiduAutoOpenLoginScript = """
    (function(){
      var host = (location.hostname || '').toLowerCase();
      var path = location.pathname || '/';
      if (host !== 'pan.baidu.com' || (path !== '/' && path !== '/login')) { return; }
      if (window.__yunxBaiduLoginOpened) { return; }
      var hasDialog = function() {
        var el = document.querySelector('.tang-pass-pop-login, .pass-login-pop-content, [id^="TANGRAM__PSP_"][id$="__content"]');
        return !!(el && el.offsetWidth > 0 && el.offsetHeight > 0);
      };
      var findButton = function() {
        var direct = document.querySelector('.bd-login-button__wrapper');
        if (direct) { return direct; }
        var nodes = document.querySelectorAll('button, a, [role="button"]');
        for (var i = 0; i < nodes.length; i++) {
          var txt = (nodes[i].textContent || '').replace(/\\s+/g, '');
          if (txt === '去登录' || txt === '立即登录') { return nodes[i]; }
        }
        return null;
      };
      var attempt = function() {
        if (window.__yunxBaiduLoginOpened) { return true; }
        if (hasDialog()) { window.__yunxBaiduLoginOpened = true; return true; }
        var btn = findButton();
        if (btn) {
          window.__yunxBaiduLoginOpened = true;
          btn.click();
          return true;
        }
        return false;
      };
      if (attempt()) { return; }
      var tries = 0;
      var timer = setInterval(function() {
        tries += 1;
        if (attempt() || tries >= 20) { clearInterval(timer); }
      }, 250);
    })();
    """

    static func cloud(_ platform: CloudPlatform) -> Self? {
        switch platform {
        case .quark:
            return Self(url: URL(string: "https://pan.quark.cn/?fr=pc&platform=pc")!,
                        domains: ["pan.quark.cn", "quark.cn", "drive-pc.quark.cn"],
                        requiredKeys: ["__pus", "__puus"], userAgent: QuarkAdapter.webUserAgent)
        case .uc:
            return Self(url: URL(string: "https://drive.uc.cn/")!,
                        domains: ["drive.uc.cn", "uc.cn", "pc-api.uc.cn"],
                        requiredKeys: ["__pus", "__puus"], userAgent: UCAdapter.userAgent)
        case .baidu:
            return Self(url: URL(string: "https://pan.baidu.com/")!,
                        domains: ["pan.baidu.com", "baidu.com"], requiredKeys: ["BDUSS", "STOKEN"],
                        userAgent: BaiduAdapter.webUserAgent, detection: .baidu,
                        autoOpenLoginScript: Self.baiduAutoOpenLoginScript)
        case .c139:
            return Self(url: URL(string: "https://yun.139.com/m/#/login")!,
                        domains: ["yun.139.com", "139.com", "personal-kd-njs.yun.139.com", "mail.10086.cn", "10086.cn"],
                        requiredKeys: ["authorization"], userAgent: C139Adapter.pcUserAgent)
        case .pan115:
            return Self(url: URL(string: "https://115.com/")!,
                        domains: ["115.com", "webapi.115.com"], requiredKeys: ["UID", "SEID"])
        default:
            return nil
        }
    }

    static func video(_ platform: VideoPlatform) -> Self? {
        guard let url = platform.loginURL else { return nil }
        switch platform {
        case .bilibili:
            return Self(url: url, domains: [platform.cookieDomain, "api.bilibili.com", "www.bilibili.com", "passport.bilibili.com"],
                        requiredKeys: ["SESSDATA"])
        case .xhs:
            return Self(url: url, domains: ["www.xiaohongshu.com", platform.cookieDomain],
                        requiredKeys: ["web_session"], viewportWidth: platform.loginViewportWidth, detection: .xhs)
        default:
            return nil
        }
    }

    func cookieHeader(from cookies: [HTTPCookie]) -> String {
        if detection == .baidu { return BaiduCookie.header(from: cookies) }
        let now = Date()
        var values = [String: String]()
        for domain in domains {
            for cookie in cookies {
                let host = cookie.domain.lowercased()
                guard (host == domain || host == "." + domain),
                      (cookie.expiresDate ?? .distantFuture) > now,
                      values[cookie.name] == nil,
                      !cookie.value.isEmpty, !["null", "undefined"].contains(cookie.value.lowercased()) else { continue }
                // 移动云盘有时在登录跳转域写入授权字段，不带入邮箱的其它 Cookie。
                if domain.hasSuffix("10086.cn") && cookie.name != "authorization" { continue }
                values[cookie.name] = cookie.value
            }
        }
        return PlatformHelpers.cookieString(from: values)
    }
}

/// 由登录窗口持有独立的临时 WebKit 数据存储。创建 NSView 时不回写 SwiftUI 状态。
@MainActor
final class WebLoginSession: ObservableObject {
    private(set) lazy var dataStore = WKWebsiteDataStore.nonPersistent()
    @Published private(set) var isValidating = false
    @Published private(set) var status = "完成网页登录后将自动验证并保存"
    @Published private(set) var hasError = false
    private(set) var saved = false

    private var previousKeys: [String]?
    private var failedKeys: [String]?
    private var retryAfter = ContinuousClock.now

    func check(_ site: WebLoginSite, manual: Bool, save: (String) async throws -> Void) async {
        guard !Task.isCancelled, !isValidating, !saved else { return }
        if manual {
            hasError = false
            status = "正在读取当前网页的 Cookie…"
        }
        let cookies = await dataStore.httpCookieStore.allCookies()
        guard !Task.isCancelled, !isValidating, !saved else { return }
        let header = site.cookieHeader(from: cookies)
        let fields = PlatformHelpers.cookieMap(from: header)
        let keys = site.requiredKeys.compactMap { fields[$0] }
        guard keys.count == site.requiredKeys.count else {
            previousKeys = nil
            if manual || !keys.isEmpty {
                let missing = site.requiredKeys.filter { fields[$0] == nil }.joined(separator: "、")
                let message = header.isEmpty ? "未检测到 Cookie，请先在上方网页完成登录" : "尚缺 \(missing)，请完成登录后稍候再试"
                if manual || message != status {
                    hasError = manual
                    status = message
                }
            }
            return
        }

        if !manual {
            // 百度分步写入。仅比较登录字段，避免统计 Cookie 不断刷新导致永远等不到稳定状态。
            if site.detection == .baidu, previousKeys != keys {
                previousKeys = keys
                hasError = false
                status = "已检测到百度登录信息，正在确认…"
                return
            }
            guard keys != failedKeys || ContinuousClock.now >= retryAfter else { return }
        }

        isValidating = true
        hasError = false
        status = "已读取 Cookie，正在验证登录状态…"
        defer { isValidating = false }
        do {
            try await save(header)
            saved = true
            status = "登录状态已保存"
        } catch {
            guard !Task.isCancelled else { return }
            failedKeys = keys
            retryAfter = .now + .seconds(15)
            if !manual, site.detection == .xhs, case YunXError.loginRequired = error {
                status = "等待小红书登录，完成后将自动验证并保存"
                return
            }
            hasError = true
            status = LogRedactor.line(error.localizedDescription)
        }
    }
}

struct WebLoginPane: View {
    let site: WebLoginSite
    @ObservedObject var session: WebLoginSession
    let buttonTitle: String
    let save: @MainActor (String) async throws -> Void
    @State private var manualRequest = 0
    @State private var pageZoom: CGFloat = WebLoginZoom.defaultValue
    @State private var reloadToken = 0
    @State private var openLoginToken = 0

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    reloadToken += 1
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .help("刷新当前网页")

                if site.autoOpenLoginScript != nil {
                    Button {
                        openLoginToken += 1
                    } label: {
                        Label("打开登录面板", systemImage: "person.crop.circle")
                    }
                    .controlSize(.small)
                    .help("显示百度官方登录面板")
                }

                Spacer()

                Text("可拖拽窗口边缘调整大小")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Button {
                        pageZoom = WebLoginZoom.zoomOut(pageZoom)
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    .controlSize(.small)
                    .disabled(pageZoom <= WebLoginZoom.min)
                    .keyboardShortcut("-", modifiers: .command)
                    .help("缩小网页 (⌘-)")

                    Button {
                        pageZoom = WebLoginZoom.defaultValue
                    } label: {
                        Text(WebLoginZoom.label(pageZoom))
                            .font(.caption.monospacedDigit())
                            .frame(minWidth: 38)
                    }
                    .controlSize(.small)
                    .disabled(abs(pageZoom - WebLoginZoom.defaultValue) < 0.001)
                    .keyboardShortcut("0", modifiers: .command)
                    .help("重置网页缩放 (⌘0)")

                    Button {
                        pageZoom = WebLoginZoom.zoomIn(pageZoom)
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }
                    .controlSize(.small)
                    .disabled(pageZoom >= WebLoginZoom.max)
                    .keyboardShortcut("=", modifiers: .command)
                    .help("放大网页 (⌘+)")
                }
            }

            LoginWebView(
                site: site,
                dataStore: session.dataStore,
                pageZoom: pageZoom,
                reloadToken: reloadToken,
                openLoginToken: openLoginToken
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.18)))

            HStack {
                if session.isValidating { ProgressView().controlSize(.small) }
                Text(session.status)
                    .font(.caption)
                    .foregroundStyle(session.hasError ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(session.isValidating ? "验证中…" : buttonTitle) { manualRequest += 1 }
                    .buttonStyle(.borderedProminent)
                    .disabled(session.isValidating || session.saved)
            }
        }
        // 手动请求立即替换等待中的轮询。切换模式或关闭窗口时一并取消在途验证。
        .task(id: manualRequest) {
            if manualRequest > 0 { await session.check(site, manual: true, save: save) }
            while !Task.isCancelled && !session.saved {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                await session.check(site, manual: false, save: save)
            }
        }
    }
}
