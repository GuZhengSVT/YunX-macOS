// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (HeadlessWebView.kt)

import Foundation
import WebKit
import YunXCore

public struct HeadlessWebResult: Sendable {
    public let html: String
    public let finalURL: String
    public let cookies: String
    public let evalOutput: String
}

/// 无界面 WKWebView 运行器（用于抖音详情抓取 / 迅雷 Web 验证码令牌刷新兜底）
@MainActor
public final class HeadlessWebSession: NSObject, WKNavigationDelegate {
    private var webView: WKWebView?
    private var finishedContinuation: CheckedContinuation<Void, Error>?
    private var timeoutTask: Task<Void, Never>?

    public override init() {
        super.init()
    }

    public func loadAndExtract(
        url: URL,
        userAgent: String,
        documentStartScript: String? = nil,
        readyCheckJs: String? = nil,
        extractJs: String,
        timeoutSeconds: TimeInterval = 40.0
    ) async throws -> HeadlessWebResult {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        if let documentStartScript, !documentStartScript.isEmpty {
            let script = WKUserScript(source: documentStartScript, injectionTime: .atDocumentStart, forMainFrameOnly: false)
            config.userContentController.addUserScript(script)
        }

        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        wv.customUserAgent = userAgent
        wv.navigationDelegate = self
        self.webView = wv

        defer {
            timeoutTask?.cancel()
            wv.stopLoading()
            wv.navigationDelegate = nil
            self.webView = nil
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.finishedContinuation = cont
            let req = URLRequest(url: url)
            wv.load(req)
            self.timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                if let c = self?.finishedContinuation {
                    self?.finishedContinuation = nil
                    c.resume(throwing: YunXError.network("无界面页面加载超时"))
                }
            }
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        if let readyCheckJs, !readyCheckJs.isEmpty {
            while Date() < deadline {
                try Task.checkCancellation()
                let res = try? await wv.evaluateJavaScript(readyCheckJs)
                if let str = res as? String, str == "true" { break }
                if let b = res as? Bool, b { break }
                try await Task.sleep(nanoseconds: 350_000_000)
            }
        }

        let evalRaw = try await wv.evaluateJavaScript(extractJs)
        let evalOutput = (evalRaw as? String) ?? ""
        let html = (try? await wv.evaluateJavaScript("document.documentElement.outerHTML")) as? String ?? ""
        let finalURL = wv.url?.absoluteString ?? url.absoluteString

        let cookies = await wv.configuration.websiteDataStore.httpCookieStore.allCookies()
        let cookieHeader = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")

        return HeadlessWebResult(html: html, finalURL: finalURL, cookies: cookieHeader, evalOutput: evalOutput)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let c = finishedContinuation {
            finishedContinuation = nil
            c.resume()
        }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if let c = finishedContinuation {
            finishedContinuation = nil
            c.resume(throwing: error)
        }
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if let c = finishedContinuation {
            finishedContinuation = nil
            c.resume(throwing: error)
        }
    }
}
