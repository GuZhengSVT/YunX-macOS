// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import SwiftUI
import WebKit
import YunXPlatforms

/// 隔离的数据存储登录 WebView（支持独立 Cookie 抽取、自定义桌面 UA 与可选固定视口宽度）
@MainActor
public struct LoginWebView: NSViewRepresentable {
    public let url: URL
    public let userAgent: String
    public let viewportWidth: Int?
    public let onWebViewCreated: (WKWebView) -> Void
    public let onPageFinished: (WKWebView) -> Void

    public init(
        url: URL,
        userAgent: String = PlatformHelpers.chromeDesktopUA,
        viewportWidth: Int? = nil,
        onWebViewCreated: @escaping (WKWebView) -> Void = { _ in },
        onPageFinished: @escaping (WKWebView) -> Void = { _ in }
    ) {
        self.url = url
        self.userAgent = userAgent
        self.viewportWidth = viewportWidth
        self.onWebViewCreated = onWebViewCreated
        self.onPageFinished = onPageFinished
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(viewportWidth: viewportWidth, onPageFinished: onPageFinished)
    }

    public func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: cfg)
        webView.customUserAgent = userAgent
        webView.navigationDelegate = context.coordinator
        onWebViewCreated(webView)
        webView.load(URLRequest(url: url))
        return webView
    }

    public func updateNSView(_ nsView: WKWebView, context: Context) {}

    public static func readCookieHeader(from webView: WKWebView, domainSuffix: String) async -> String {
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        let filtered = cookies.filter { cookie in
            let dom = cookie.domain.lowercased()
            let suffix = domainSuffix.lowercased()
            return dom == suffix || dom.hasSuffix("." + suffix) || dom.contains(suffix)
        }
        return filtered.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    public final class Coordinator: NSObject, WKNavigationDelegate {
        private let viewportWidth: Int?
        private let onPageFinished: (WKWebView) -> Void

        init(viewportWidth: Int?, onPageFinished: @escaping (WKWebView) -> Void) {
            self.viewportWidth = viewportWidth
            self.onPageFinished = onPageFinished
        }

        public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            if let viewportWidth {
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
            onPageFinished(webView)
        }
    }
}
