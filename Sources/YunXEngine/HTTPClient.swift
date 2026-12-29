// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import Foundation
import YunXCore

public struct HTTPResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let setCookies: [HTTPCookie]
    public let data: Data
    public let finalURL: URL

    public var isSuccessful: Bool { (200...299).contains(statusCode) }

    public func header(_ name: String) -> String {
        for (k, v) in headers where k.caseInsensitiveCompare(name) == .orderedSame {
            return v
        }
        return ""
    }

    public var text: String {
        String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }

    public func jsonObject() throws -> [String: Any] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw YunXError.server(code: "JSON", message: "响应不是有效的 JSON 对象")
        }
        return obj
    }

    public func jsonArray() throws -> [Any] {
        guard let arr = try JSONSerialization.jsonObject(with: data) as? [Any] else {
            throw YunXError.server(code: "JSON", message: "响应不是有效的 JSON 数组")
        }
        return arr
    }
}

/// 禁用自动重定向的 Delegate（用于 HLS、短链展开、微博、Pixiv、蓝奏等手动重定向控制）
private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// 全局网络客户端工厂（禁用系统 Cookie 罐以防多账号串号；支持实时代理切换与测试注入 URLProtocol）
public final class HTTPClient: @unchecked Sendable {
    public static let shared = HTTPClient()

    private let lock = NSLock()
    private let protocolClasses: [AnyClass]?
    private let noRedirectDelegate = NoRedirectSessionDelegate()

    private var proxyHost: String?
    private var proxyPort: Int = 0
    private var _apiSession: URLSession?
    private var _downloadSession: URLSession?
    private var _noRedirectSession: URLSession?

    public init(protocolClasses: [AnyClass]? = nil) {
        self.protocolClasses = protocolClasses
    }

    public func setProxy(host: String?, port: Int) {
        lock.lock()
        defer { lock.unlock() }
        let cleanHost = host?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanHost, !cleanHost.isEmpty, (1...65535).contains(port) {
            proxyHost = cleanHost
            proxyPort = port
        } else {
            proxyHost = nil
            proxyPort = 0
        }
        _apiSession?.invalidateAndCancel()
        _downloadSession?.invalidateAndCancel()
        _noRedirectSession?.invalidateAndCancel()
        _apiSession = nil
        _downloadSession = nil
        _noRedirectSession = nil
    }

    public func configure(from settings: SettingsStore) {
        if settings.proxyEnabled {
            setProxy(host: settings.proxyHost, port: settings.proxyPort)
        } else {
            setProxy(host: nil, port: 0)
        }
    }

    public var apiSession: URLSession {
        lock.lock()
        defer { lock.unlock() }
        if let s = _apiSession { return s }
        let cfg = baseConfiguration(maxConnectionsPerHost: 16, timeout: 60)
        let s = URLSession(configuration: cfg)
        _apiSession = s
        return s
    }

    public var downloadSession: URLSession {
        lock.lock()
        defer { lock.unlock() }
        if let s = _downloadSession { return s }
        let cfg = baseConfiguration(maxConnectionsPerHost: 64, timeout: 60)
        let s = URLSession(configuration: cfg)
        _downloadSession = s
        return s
    }

    public var noRedirectSession: URLSession {
        lock.lock()
        defer { lock.unlock() }
        if let s = _noRedirectSession { return s }
        let cfg = baseConfiguration(maxConnectionsPerHost: 16, timeout: 45)
        let s = URLSession(configuration: cfg, delegate: noRedirectDelegate, delegateQueue: nil)
        _noRedirectSession = s
        return s
    }

    private func baseConfiguration(maxConnectionsPerHost: Int, timeout: TimeInterval) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = maxConnectionsPerHost
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = max(timeout, 300)
        if let protocolClasses {
            cfg.protocolClasses = protocolClasses
        }
        if let host = proxyHost, (1...65535).contains(proxyPort) {
            cfg.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: true,
                kCFNetworkProxiesHTTPProxy as String: host,
                kCFNetworkProxiesHTTPPort as String: proxyPort,
                kCFNetworkProxiesHTTPSEnable as String: true,
                kCFNetworkProxiesHTTPSProxy as String: host,
                kCFNetworkProxiesHTTPSPort as String: proxyPort
            ]
        }
        return cfg
    }

    // MARK: - Request Execution

    public func execute(
        _ request: URLRequest,
        allowRedirects: Bool = true,
        useDownloadSession: Bool = false,
        onTaskCreated: ((URLSessionTask) -> Void)? = nil
    ) async throws -> HTTPResponse {
        try Task.checkCancellation()
        let session = allowRedirects ? (useDownloadSession ? downloadSession : apiSession) : noRedirectSession
        let start = Date()
        let activeTask = LockedBox<URLSessionTask?>(nil)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        if let urlErr = error as? URLError, urlErr.code == .cancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                        return
                    }
                    guard let httpResp = response as? HTTPURLResponse else {
                        continuation.resume(throwing: YunXError.network("非 HTTP 响应"))
                        return
                    }
                    var headersDict = [String: String]()
                    for (k, v) in httpResp.allHeaderFields {
                        if let ks = k as? String, let vs = v as? String {
                            headersDict[ks] = vs
                        }
                    }
                    let reqURL = httpResp.url ?? request.url ?? URL(string: "https://invalid.local")!
                    let cookies = HTTPCookie.cookies(withResponseHeaderFields: headersDict, for: reqURL)
                    let elapsedMs = Int(Date().timeIntervalSince(start) * 1000)
                    let method = request.httpMethod ?? "GET"
                    if !(200...399).contains(httpResp.statusCode) {
                        DiagnosticLog.shared.error(
                            .network,
                            "\(method) \(LogRedactor.url(reqURL.absoluteString)) -> HTTP \(httpResp.statusCode) (\(elapsedMs)ms)"
                        )
                    } else {
                        DiagnosticLog.shared.info(
                            .network,
                            "\(method) \(LogRedactor.url(reqURL.absoluteString)) -> HTTP \(httpResp.statusCode) (\(elapsedMs)ms)"
                        )
                    }
                    continuation.resume(returning: HTTPResponse(
                        statusCode: httpResp.statusCode,
                        headers: headersDict,
                        setCookies: cookies,
                        data: data ?? Data(),
                        finalURL: reqURL
                    ))
                }
                activeTask.set(task)
                onTaskCreated?(task)
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            activeTask.get()?.cancel()
        }
    }

    public func get(
        _ url: URL,
        headers: [String: String] = [:],
        allowRedirects: Bool = true,
        timeout: TimeInterval? = nil
    ) async throws -> HTTPResponse {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        if let timeout { req.timeoutInterval = timeout }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        return try await execute(req, allowRedirects: allowRedirects)
    }

    public func head(
        _ url: URL,
        headers: [String: String] = [:],
        allowRedirects: Bool = true,
        timeout: TimeInterval? = nil
    ) async throws -> HTTPResponse {
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        if let timeout { req.timeoutInterval = timeout }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        return try await execute(req, allowRedirects: allowRedirects)
    }

    public func post(
        _ url: URL,
        headers: [String: String] = [:],
        body: Data? = nil,
        allowRedirects: Bool = true
    ) async throws -> HTTPResponse {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        return try await execute(req, allowRedirects: allowRedirects)
    }

    public func postJson(
        _ url: URL,
        headers: [String: String] = [:],
        jsonObject: Any,
        allowRedirects: Bool = true
    ) async throws -> HTTPResponse {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: jsonObject)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        return try await execute(req, allowRedirects: allowRedirects)
    }

    public func postForm(
        _ url: URL,
        headers: [String: String] = [:],
        fields: [(String, String)],
        allowRedirects: Bool = true
    ) async throws -> HTTPResponse {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = Data(Self.formEncodedBody(fields).utf8)
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        return try await execute(req, allowRedirects: allowRedirects)
    }

    public static func formEncodedBody(_ fields: [(String, String)]) -> String {
        fields.map { k, v in
            "\(UploadSigning.escapeRFC3986(k))=\(UploadSigning.escapeRFC3986(v))"
        }.joined(separator: "&")
    }
}
