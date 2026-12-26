// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import AppKit
import SwiftUI
import WebKit

/// 隔离的数据存储登录 WebView（支持独立 Cookie 抽取、桌面 UA、网页缩放、弹窗跳转与自动打开登录面板）
@MainActor
struct LoginWebView: NSViewRepresentable {
    let site: WebLoginSite
    let dataStore: WKWebsiteDataStore
    var pageZoom: CGFloat = WebLoginZoom.defaultValue
    var reloadToken: Int = 0
    var openLoginToken: Int = 0

    func makeCoordinator() -> Coordinator {
        Coordinator(site: site, reloadToken: reloadToken, openLoginToken: openLoginToken)
    }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = dataStore
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: cfg)
        webView.customUserAgent = site.userAgent
        webView.allowsMagnification = true
        webView.pageZoom = WebLoginZoom.clamp(pageZoom)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.load(URLRequest(url: site.url))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        let clampedZoom = WebLoginZoom.clamp(pageZoom)
        if abs(nsView.pageZoom - clampedZoom) > 0.001 {
            nsView.pageZoom = clampedZoom
        }
        if reloadToken != context.coordinator.lastReloadToken {
            context.coordinator.lastReloadToken = reloadToken
            if nsView.url != nil {
                nsView.reload()
            } else {
                nsView.load(URLRequest(url: site.url))
            }
        }
        if openLoginToken != context.coordinator.lastOpenLoginToken {
            context.coordinator.lastOpenLoginToken = openLoginToken
            context.coordinator.triggerAutoOpenLogin(on: nsView, resetGuard: true)
        }
    }

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.navigationDelegate = nil
        nsView.uiDelegate = nil
        nsView.stopLoading()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let site: WebLoginSite
        var lastReloadToken: Int
        var lastOpenLoginToken: Int

        init(site: WebLoginSite, reloadToken: Int, openLoginToken: Int) {
            self.site = site
            self.lastReloadToken = reloadToken
            self.lastOpenLoginToken = openLoginToken
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if let viewportWidth = site.viewportWidth {
                let js = """
                (function(){
                  var meta = document.querySelector('meta[name=viewport]');
                  if (!meta) { meta = document.createElement('meta'); meta.name = 'viewport'; document.head.appendChild(meta); }
                  meta.content = 'width=\(viewportWidth),minimum-scale=0.2,maximum-scale=5.0,user-scalable=yes';
                  window.dispatchEvent(new Event('resize'));
                })();
                """
                webView.evaluateJavaScript(js, completionHandler: nil)
            }
            triggerAutoOpenLogin(on: webView, resetGuard: false)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
            }
            return nil
        }

        func triggerAutoOpenLogin(on webView: WKWebView, resetGuard: Bool) {
            guard let script = site.autoOpenLoginScript else { return }
            let js = resetGuard ? "window.__yunxBaiduLoginOpened = false;\n" + script : script
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }
}

/// 使 macOS 原生 SwiftUI `.sheet` 在网页登录模式下支持拖拽边缘缩放并适配屏幕可见区域。
struct LoginSheetSizingModifier: ViewModifier {
    let isWebLogin: Bool
    let compactWidth: CGFloat

    func body(content: Content) -> some View {
        content
            .frame(
                minWidth: isWebLogin ? WebLoginWindowMetrics.minSize.width : compactWidth,
                idealWidth: isWebLogin ? WebLoginWindowMetrics.idealSize.width : compactWidth,
                maxWidth: isWebLogin ? .infinity : compactWidth,
                minHeight: isWebLogin ? WebLoginWindowMetrics.minSize.height : nil,
                idealHeight: isWebLogin ? WebLoginWindowMetrics.idealSize.height : nil,
                maxHeight: isWebLogin ? .infinity : nil
            )
            .background(
                LoginSheetWindowConfigurator(
                    isWebLogin: isWebLogin,
                    compactWidth: compactWidth
                )
            )
    }
}

extension View {
    func loginSheetSizing(isWebLogin: Bool, compactWidth: CGFloat) -> some View {
        modifier(LoginSheetSizingModifier(isWebLogin: isWebLogin, compactWidth: compactWidth))
    }
}

@MainActor
private struct LoginSheetWindowConfigurator: NSViewRepresentable {
    let isWebLogin: Bool
    let compactWidth: CGFloat

    final class Coordinator {
        var lastAppliedWebLogin: Bool?
        var savedWebLoginSize: CGSize?
        var pendingApplyWork: DispatchWorkItem?

        @MainActor
        func scheduleApply(to window: NSWindow, isWebLogin: Bool, compactWidth: CGFloat) {
            pendingApplyWork?.cancel()
            let modeChanged = lastAppliedWebLogin != isWebLogin
            if modeChanged, lastAppliedWebLogin == true, !isWebLogin {
                // 在 SwiftUI 缩小 sheet 之前先记录用户当前拉伸后的网页登录尺寸
                savedWebLoginSize = window.contentLayoutRect.size
            }
            let work = DispatchWorkItem { [weak self, weak window] in
                guard let self, let window else { return }
                // 再顺延一个主队列周期，确保位于 SwiftUI SheetPresentationWindow 布局同步之后执行
                DispatchQueue.main.async { [weak self, weak window] in
                    guard let self, let window else { return }
                    self.apply(to: window, isWebLogin: isWebLogin, compactWidth: compactWidth)
                }
            }
            pendingApplyWork = work
            DispatchQueue.main.async(execute: work)
        }

        @MainActor
        func enforceConstraintsIfNeeded(on window: NSWindow, isWebLogin: Bool, compactWidth: CGFloat) {
            if isWebLogin {
                if !window.styleMask.contains(.resizable) {
                    window.styleMask.insert(.resizable)
                }
                if window.contentMinSize != WebLoginWindowMetrics.minSize {
                    window.contentMinSize = WebLoginWindowMetrics.minSize
                }
            } else {
                if window.styleMask.contains(.resizable) {
                    window.styleMask.remove(.resizable)
                }
                let compactMin = CGSize(width: compactWidth, height: 180)
                if window.contentMinSize != compactMin {
                    window.contentMinSize = compactMin
                }
            }
        }

        @MainActor
        func apply(to window: NSWindow, isWebLogin: Bool, compactWidth: CGFloat) {
            let modeChanged = lastAppliedWebLogin != isWebLogin

            if isWebLogin {
                if !window.styleMask.contains(.resizable) {
                    window.styleMask.insert(.resizable)
                }
                window.contentMinSize = WebLoginWindowMetrics.minSize
                window.contentMaxSize = CGSize(
                    width: CGFloat.greatestFiniteMagnitude,
                    height: CGFloat.greatestFiniteMagnitude
                )
                if modeChanged {
                    let screen = window.sheetParent?.screen ?? window.screen ?? NSScreen.main
                    let defaultSize = WebLoginWindowMetrics.initialSize(for: screen?.visibleFrame)
                    let target = savedWebLoginSize ?? defaultSize
                    let clamped = CGSize(
                        width: max(WebLoginWindowMetrics.minSize.width, target.width),
                        height: max(WebLoginWindowMetrics.minSize.height, target.height)
                    )
                    resizeWindow(window, toContentSize: clamped)
                    lastAppliedWebLogin = true
                }
            } else {
                if window.styleMask.contains(.resizable) {
                    window.styleMask.remove(.resizable)
                }
                window.contentMinSize = CGSize(width: compactWidth, height: 180)
                if modeChanged {
                    if lastAppliedWebLogin == true {
                        window.contentView?.layoutSubtreeIfNeeded()
                        let fittingHeight = window.contentView?.fittingSize.height ?? 320
                        let clampedHeight = max(220, min(560, fittingHeight))
                        resizeWindow(window, toContentSize: CGSize(width: compactWidth, height: clampedHeight))
                    }
                    lastAppliedWebLogin = false
                }
            }
        }

        @MainActor
        private func resizeWindow(_ window: NSWindow, toContentSize contentSize: CGSize) {
            let newFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize)).size
            var frame = window.frame
            let dx = (newFrameSize.width - frame.width) / 2
            let dy = newFrameSize.height - frame.height
            frame.origin.x -= dx
            frame.origin.y -= dy
            frame.size = newFrameSize
            window.setFrame(frame, display: true)
        }
    }

    final class WindowObserverView: NSView {
        var onAttachToWindow: (@MainActor (NSWindow) -> Void)?
        var onLayoutInWindow: (@MainActor (NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            onAttachToWindow?(window)
        }

        override func layout() {
            super.layout()
            guard let window else { return }
            onLayoutInWindow?(window)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WindowObserverView {
        let view = WindowObserverView()
        let coordinator = context.coordinator
        let web = isWebLogin
        let compact = compactWidth
        view.onAttachToWindow = { window in
            coordinator.scheduleApply(to: window, isWebLogin: web, compactWidth: compact)
        }
        view.onLayoutInWindow = { window in
            coordinator.enforceConstraintsIfNeeded(on: window, isWebLogin: web, compactWidth: compact)
        }
        return view
    }

    func updateNSView(_ nsView: WindowObserverView, context: Context) {
        let coordinator = context.coordinator
        let web = isWebLogin
        let compact = compactWidth
        nsView.onAttachToWindow = { window in
            coordinator.scheduleApply(to: window, isWebLogin: web, compactWidth: compact)
        }
        nsView.onLayoutInWindow = { window in
            coordinator.enforceConstraintsIfNeeded(on: window, isWebLogin: web, compactWidth: compact)
        }
        if let window = nsView.window {
            coordinator.scheduleApply(to: window, isWebLogin: web, compactWidth: compact)
        }
    }
}
