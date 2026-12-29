// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import Foundation
import Network
import YunXCore

public struct ProxyMediaEntry: Sendable {
    public let url: String
    public let headers: [String: String]
    public let isHls: Bool
    public let mimeTypeHint: String?
    public let audioUrl: String?
    public let audioHeaders: [String: String]

    public init(
        url: String,
        headers: [String: String] = [:],
        isHls: Bool = false,
        mimeTypeHint: String? = nil,
        audioUrl: String? = nil,
        audioHeaders: [String: String] = [:]
    ) {
        self.url = url
        self.headers = headers
        self.isHls = isHls
        self.mimeTypeHint = mimeTypeHint
        self.audioUrl = audioUrl
        self.audioHeaders = audioHeaders
    }
}

/// 本地回环受保护媒体中继（使 AVPlayer 与图片预览器无缝支持 Referer / Cookie / Range / 非 .m3u8 HLS）
public final class LocalMediaProxy: @unchecked Sendable {
    public static let shared = LocalMediaProxy()

    private struct ProxyState {
        var listener: NWListener?
        var port: UInt16 = 0
        var entries: [String: ProxyMediaEntry] = [:]
    }

    private let state = LockedBox(ProxyState())
    private let queue = DispatchQueue(label: "com.yunx.mediaproxy", qos: .userInitiated)
    private let httpClient: HTTPClient

    public init(httpClient: HTTPClient = .shared) {
        self.httpClient = httpClient
    }

    public func ensureStarted() async throws -> UInt16 {
        if let existing = state.withLock({ $0.port != 0 && $0.listener != nil ? $0.port : nil }) {
            return existing
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let newListener = try NWListener(using: params, on: .any)

        let boundPort: UInt16 = try await withCheckedThrowingContinuation { cont in
            let resumed = LockedBox(false)
            newListener.stateUpdateHandler = { stateUpdate in
                let shouldResume = resumed.withLock { r -> Bool in
                    if r { return false }
                    switch stateUpdate {
                    case .ready, .failed, .cancelled:
                        r = true
                        return true
                    default:
                        return false
                    }
                }
                guard shouldResume else { return }
                switch stateUpdate {
                case .ready:
                    if let p = newListener.port?.rawValue {
                        cont.resume(returning: p)
                    } else {
                        cont.resume(throwing: YunXError.network("LocalMediaProxy 未分配端口"))
                    }
                case .failed(let err):
                    cont.resume(throwing: err)
                case .cancelled:
                    cont.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            newListener.start(queue: self.queue)
        }

        state.withLock { st in
            st.listener = newListener
            st.port = boundPort
        }
        return boundPort
    }

    public func register(_ entry: ProxyMediaEntry) async throws -> URL {
        let p = try await ensureStarted()
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        state.withLock { st in
            st.entries[token] = entry
        }

        let ext: String
        if entry.isHls {
            ext = "m3u8"
        } else if entry.audioUrl != nil {
            ext = "mp4"
        } else if let pathExt = URL(string: entry.url)?.pathExtension, !pathExt.isEmpty, pathExt.count <= 5 {
            ext = pathExt
        } else {
            ext = "mp4"
        }
        return URL(string: "http://127.0.0.1:\(p)/media/\(token)/stream.\(ext)")!
    }

    public func unregister(_ url: URL) {
        let token = url.deletingLastPathComponent().lastPathComponent
        state.withLock { $0.entries.removeValue(forKey: token) }
    }

    public func unregisterAll() {
        state.withLock { $0.entries.removeAll() }
    }

    public func stop() {
        let l = state.withLock { st -> NWListener? in
            let old = st.listener
            st.listener = nil
            st.port = 0
            st.entries.removeAll()
            return old
        }
        l?.cancel()
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, accumulated: Data())
    }

    private func receiveHTTPRequest(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil {
                connection.cancel()
                return
            }
            var buffer = accumulated
            if let data { buffer.append(data) }
            if let sepRange = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = buffer[..<sepRange.lowerBound]
                let headerText = String(data: headerData, encoding: .utf8) ?? ""
                Task {
                    await self.processRequest(headerText: headerText, connection: connection)
                }
            } else if isComplete || buffer.count > 64 * 1024 {
                connection.cancel()
            } else {
                self.receiveHTTPRequest(on: connection, accumulated: buffer)
            }
        }
    }

    private func processRequest(headerText: String, connection: NWConnection) async {
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendSimple(connection: connection, status: "400 Bad Request", body: Data())
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimple(connection: connection, status: "400 Bad Request", body: Data())
            return
        }
        let method = String(parts[0]).uppercased()
        let targetPath = String(parts[1])

        var reqHeaders = [String: String]()
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                reqHeaders[k] = v
            }
        }

        let pathParts = targetPath.split(separator: "?", maxSplits: 1).first?
            .split(separator: "/").map(String.init) ?? []
        guard pathParts.count >= 2, pathParts[0] == "media" else {
            sendSimple(connection: connection, status: "404 Not Found", body: Data())
            return
        }
        let token = pathParts[1]
        let (entry, currentPort) = state.withLock { ($0.entries[token], $0.port) }

        guard let entry else {
            sendSimple(connection: connection, status: "404 Not Found", body: Data())
            return
        }

        if pathParts.count == 3 && pathParts[2] == "audio.m4a",
           let audio = entry.audioUrl, let targetURL = URL(string: audio) {
            await relayUpstream(targetURL: targetURL, method: method,
                                headers: entry.audioHeaders.isEmpty ? entry.headers : entry.audioHeaders,
                                rangeHeader: reqHeaders["range"], rewriteHlsWithToken: nil,
                                mimeOverride: "audio/mp4", connection: connection)
            return
        }

        if entry.isHls, pathParts.count >= 3 && pathParts[2] == "sub",
           let comps = URLComponents(string: "http://localhost\(targetPath)"),
           let encoded = comps.queryItems?.first(where: { $0.name == "u" })?.value,
           let urlData = HashAndCipher.base64UrlDecode(encoded),
           let targetStr = String(data: urlData, encoding: .utf8),
           let targetURL = try? HlsRequestPolicy.initialURL(targetStr),
           let originURL = URL(string: entry.url) {
            let scopedHeaders = HlsRequestPolicy.headers(for: targetURL, credentialOrigin: originURL, headers: entry.headers)
            await relayUpstream(
                targetURL: targetURL,
                method: method,
                headers: scopedHeaders,
                rangeHeader: reqHeaders["range"],
                rewriteHlsWithToken: targetStr.lowercased().contains(".m3u") ? (token, currentPort) : nil,
                mimeOverride: nil,
                connection: connection
            )
            return
        }

        guard let targetURL = URL(string: entry.url) else {
            sendSimple(connection: connection, status: "400 Bad Request", body: Data())
            return
        }

        await relayUpstream(
            targetURL: targetURL,
            method: method,
            headers: entry.headers,
            rangeHeader: reqHeaders["range"],
            rewriteHlsWithToken: entry.isHls ? (token, currentPort) : nil,
            mimeOverride: entry.isHls ? "application/vnd.apple.mpegurl" : entry.mimeTypeHint,
            connection: connection
        )
    }

    private func relayUpstream(
        targetURL: URL,
        method: String,
        headers: [String: String],
        rangeHeader: String?,
        rewriteHlsWithToken: (token: String, port: UInt16)?,
        mimeOverride: String?,
        connection: NWConnection
    ) async {
        do {
            var currentURL = targetURL
            let originURL = targetURL
            var resp: HTTPResponse!
            for _ in 0...5 {
                var req = URLRequest(url: currentURL)
                req.httpMethod = method == "HEAD" ? "HEAD" : "GET"
                let scoped = HlsRequestPolicy.headers(for: currentURL, credentialOrigin: originURL, headers: headers)
                for (k, v) in scoped { req.setValue(v, forHTTPHeaderField: k) }
                if let rangeHeader { req.setValue(rangeHeader, forHTTPHeaderField: "Range") }
                resp = try await httpClient.execute(req, allowRedirects: false, useDownloadSession: true)
                if (300...399).contains(resp.statusCode),
                   let loc = resp.headers.first(where: { $0.key.caseInsensitiveCompare("Location") == .orderedSame })?.value,
                   let next = URL(string: loc, relativeTo: currentURL)?.absoluteURL {
                    currentURL = next
                    continue
                }
                break
            }

            var bodyData = resp.data
            if let (token, port) = rewriteHlsWithToken,
               let text = String(data: bodyData, encoding: .utf8) {
                let rewritten = rewritePlaylist(text, baseURL: resp.finalURL, token: token, port: port)
                bodyData = Data(rewritten.utf8)
            }

            var outHeaders = [(String, String)]()
            let ct = mimeOverride ?? resp.header("Content-Type")
            if !ct.isEmpty { outHeaders.append(("Content-Type", ct)) }
            let acceptRanges = resp.header("Accept-Ranges")
            if !acceptRanges.isEmpty { outHeaders.append(("Accept-Ranges", acceptRanges)) }
            let contentRange = resp.header("Content-Range")
            if !contentRange.isEmpty { outHeaders.append(("Content-Range", contentRange)) }
            let length = method == "HEAD" ? Int(resp.header("Content-Length")) ?? 0 : bodyData.count
            outHeaders.append(("Content-Length", String(length)))
            outHeaders.append(("Connection", "close"))

            let statusText = resp.statusCode == 206 ? "206 Partial Content" : "\(resp.statusCode) OK"
            sendSimple(connection: connection, status: statusText, headers: outHeaders, body: method == "HEAD" ? Data() : bodyData)
        } catch {
            sendSimple(connection: connection, status: "502 Bad Gateway", body: Data())
        }
    }

    private func rewritePlaylist(_ playlist: String, baseURL: URL, token: String, port: UInt16) -> String {
        let lines = playlist.components(separatedBy: .newlines)
        return lines.map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("#EXT-X-MAP"), let range = trimmed.range(of: #"URI="([^"]+)""#, options: .regularExpression) {
                let matched = String(trimmed[range])
                let inner = String(matched.dropFirst(5).dropLast(1))
                if let resolved = URL(string: inner, relativeTo: baseURL)?.absoluteURL {
                    let b64 = HashAndCipher.base64UrlEncode(Data(resolved.absoluteString.utf8), keepPadding: false)
                    let proxied = "http://127.0.0.1:\(port)/media/\(token)/sub?u=\(b64)"
                    return trimmed.replacingOccurrences(of: matched, with: "URI=\"\(proxied)\"")
                }
                return line
            }
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                return line
            }
            if let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL {
                let b64 = HashAndCipher.base64UrlEncode(Data(resolved.absoluteString.utf8), keepPadding: false)
                return "http://127.0.0.1:\(port)/media/\(token)/sub?u=\(b64)"
            }
            return line
        }.joined(separator: "\n")
    }

    private func sendSimple(
        connection: NWConnection,
        status: String,
        headers: [(String, String)] = [("Connection", "close")],
        body: Data
    ) {
        var head = "HTTP/1.1 \(status)\r\n"
        for (k, v) in headers {
            head += "\(k): \(v)\r\n"
        }
        head += "\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
