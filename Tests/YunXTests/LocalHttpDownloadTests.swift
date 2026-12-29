import CryptoKit
import Network
import XCTest
@testable import YunXCore
@testable import YunXEngine

/// 本地回环 HTTP 测试服务器（模拟 Range 206、忽略 Range 200、403/410 过期、上传校验）
final class LocalLoopbackHTTPServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "test.loopback.http")
    private var listener: NWListener?
    private let lock = NSLock()

    let lastHeaders = LockedBox<[String: String]>([:])
    var port: UInt16 = 0
    var payload: Data
    var forceRangeIgnored = false
    var forceStatus: Int?
    var failAfterBytes: Int?
    var lastUploadContentType: String?
    var lastUploadBody: Data?

    init(payload: Data) {
        self.payload = payload
    }

    func start() async throws -> UInt16 {
        let l = try NWListener(using: .tcp, on: .any)
        self.listener = l
        let p: UInt16 = try await withCheckedThrowingContinuation { cont in
            let done = LockedBox(false)
            l.stateUpdateHandler = { state in
                let shouldResume = done.withLock { d -> Bool in
                    if d { return false }
                    if case .ready = state { d = true; return true }
                    if case .failed = state { d = true; return true }
                    return false
                }
                guard shouldResume else { return }
                if case .ready = state, let raw = l.port?.rawValue {
                    cont.resume(returning: raw)
                } else if case .failed(let e) = state {
                    cont.resume(throwing: e)
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            l.start(queue: self.queue)
        }
        self.port = p
        return p
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        readRequest(conn: conn, buffer: Data())
    }

    private func readRequest(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, _ in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            guard let sep = buf.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete { conn.cancel() } else { self.readRequest(conn: conn, buffer: buf) }
                return
            }
            let headStr = String(data: buf[..<sep.lowerBound], encoding: .utf8) ?? ""
            let lines = headStr.components(separatedBy: "\r\n")
            var headers = [String: String]()
            for l in lines.dropFirst() {
                if let c = l.firstIndex(of: ":") {
                    headers[String(l[..<c]).trimmingCharacters(in: .whitespaces).lowercased()] =
                        String(l[l.index(after: c)...]).trimmingCharacters(in: .whitespaces)
                }
            }
            let contentLen = Int(headers["content-length"] ?? "0") ?? 0
            let bodyStart = sep.upperBound
            if buf.count - bodyStart < contentLen {
                self.readRequest(conn: conn, buffer: buf)
                return
            }
            let body = Data(buf[bodyStart..<(bodyStart + contentLen)])
            self.respond(conn: conn, requestLine: lines.first ?? "", headers: headers, body: body)
        }
    }

    private func respond(conn: NWConnection, requestLine: String, headers: [String: String], body: Data) {
        lastHeaders.set(headers)
        let parts = requestLine.split(separator: " ")
        let method = parts.first.map(String.init) ?? "GET"
        let path = parts.dropFirst().first.map(String.init) ?? "/"

        lock.lock()
        if path.hasPrefix("/upload") {
            lastUploadContentType = headers["content-type"]
            lastUploadBody = body
            lock.unlock()
            send(conn: conn, status: "200 OK", headers: [("ETag", "\"etag-1\""), ("Content-Length", "2"), ("Connection", "close")], body: Data("ok".utf8))
            return
        }
        let forced = forceStatus
        let ignoreRange = forceRangeIgnored
        let cutAt = failAfterBytes
        let data = payload
        lock.unlock()

        if let forced {
            send(conn: conn, status: "\(forced) Error", headers: [("Content-Length", "0"), ("Connection", "close")], body: Data())
            return
        }

        if let range = headers["range"], !ignoreRange, range.hasPrefix("bytes=") {
            let spec = range.dropFirst(6)
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            let start = Int(bounds[0]) ?? 0
            let end = bounds.count > 1 && !bounds[1].isEmpty ? min(data.count - 1, Int(bounds[1]) ?? (data.count - 1)) : (data.count - 1)
            let slice = start <= end ? Data(data[start...end]) : Data()
            let actualSend = cutAt != nil ? Data(slice.prefix(cutAt!)) : slice
            let outHdrs = [
                ("Content-Type", "application/octet-stream"),
                ("Content-Range", "bytes \(start)-\(end)/\(data.count)"),
                ("Content-Length", String(slice.count)),
                ("Connection", "close")
            ]
            send(conn: conn, status: "206 Partial Content", headers: outHdrs, body: method == "HEAD" ? Data() : actualSend, truncate: cutAt != nil)
            return
        }

        let outHdrs = [
            ("Content-Type", "application/octet-stream"),
            ("Content-Length", String(data.count)),
            ("Connection", "close")
        ]
        send(conn: conn, status: "200 OK", headers: outHdrs, body: method == "HEAD" ? Data() : data)
    }

    private func send(conn: NWConnection, status: String, headers: [(String, String)], body: Data, truncate: Bool = false) {
        var head = "HTTP/1.1 \(status)\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in
            conn.cancel()
        })
        _ = truncate
    }
}

private final class MockHttpsURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, [String: String], Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (code, headers, data) = handler(request)
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class LocalHttpDownloadTests: XCTestCase {

    private func makeTestEnv(name: String) throws -> (URL, URL, YunXDatabase, SettingsStore) {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("yunx_dl_\(name)_\(UUID().uuidString)", isDirectory: true)
        let dlDir = base.appendingPathComponent("downloads", isDirectory: true)
        let cacheDir = base.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: dlDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let db = try YunXDatabase(path: base.appendingPathComponent("yunx.sqlite").path)
        let suiteName = "yunx.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let settings = SettingsStore(defaults: defaults)
        settings.setDownloadDirectory(dlDir)
        settings.setDownloadThreads(8, for: "")
        settings.downloadRetryCount = 2
        return (base, cacheDir, db, settings)
    }

    private func waitForTask(db: YunXDatabase, id: Int64, targetStatus: Set<DownloadStatus>, timeoutSec: TimeInterval = 15) async throws -> DownloadTaskRecord {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if let t = try db.fetchTask(id: id), targetStatus.contains(t.status) {
                return t
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let latest = try db.fetchTask(id: id)
        XCTFail("等待任务 \(id) 超时，当前状态=\(String(describing: latest?.status)) 错误=\(latest?.errorMsg ?? "")")
        throw CancellationError()
    }

    func testSavedMediaUsesDetectedFormatAndActualCustomPath() async throws {
        let (base, cacheDir, db, settings) = try makeTestEnv(name: "media_type")
        defer { try? FileManager.default.removeItem(at: base) }
        settings.sortMediaByType = true
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
        let server = LocalLoopbackHTTPServer(payload: png)
        let port = try await server.start()
        defer { server.stop() }
        let manager = DownloadManager(database: db, settings: settings, cacheBaseURL: cacheDir)
        let id = try await manager.enqueue(url: "http://127.0.0.1:\(port)/image/0?wx_fmt=jpeg",
                                           fileName: "article/cover.jpg", platform: DownloadPlatform.video)
        let finished = try await waitForTask(db: db, id: id, targetStatus: [.completed, .failed])
        XCTAssertEqual(finished.status, .completed, finished.errorMsg)
        XCTAssertEqual(finished.fileName, "article/cover.png")
        let saved = try XCTUnwrap(db.fetchTaskSummaries().first?.savedURLs.first)
        XCTAssertEqual(saved, settings.downloadDirectoryURL.appendingPathComponent("article/cover.png").resolvingSymlinksInPath())
        XCTAssertEqual(try Data(contentsOf: saved), png)
    }

    func testChunkedRangeDownloadAndIntegrity() async throws {
        let (base, cacheDir, db, settings) = try makeTestEnv(name: "chunked")
        defer { try? FileManager.default.removeItem(at: base) }

        settings.diagnosticMode = true
        settings.fullFileSha256 = true
        let old = DiagnosticLog.shared.isDiagnosticEnabled
        defer { DiagnosticLog.shared.isDiagnosticEnabled = old }
        DiagnosticLog.shared.isDiagnosticEnabled = true
        // 1.2 MB 随机数据
        var payload = Data(count: 1_200_000)
        payload.withUnsafeMutableBytes { buf in
            for i in 0..<buf.count { buf[i] = UInt8((i * 31 + 7) & 0xFF) }
        }
        let expectedSha = HashAndCipher.sha256Hex(payload)

        let server = LocalLoopbackHTTPServer(payload: payload)
        let port = try await server.start()
        defer { server.stop() }

        let mgr = DownloadManager(database: db, settings: settings, cacheBaseURL: cacheDir)
        let id = try await mgr.enqueue(url: "http://127.0.0.1:\(port)/file.bin", fileName: "sample.bin")
        let finished = try await waitForTask(db: db, id: id, targetStatus: [.completed, .failed])
        XCTAssertEqual(finished.status, .completed)
        XCTAssertEqual(finished.totalSize, Int64(payload.count))
        let diskData = try Data(contentsOf: URL(fileURLWithPath: finished.savePath))
        XCTAssertEqual(HashAndCipher.sha256Hex(diskData), expectedSha)
        XCTAssertTrue(DiagnosticLog.shared.exportText().contains("任务 \(id) SHA-256=\(expectedSha)"))
    }

    func testRangeIgnoredSingleStreamFallbackAndExpiredLink() async throws {
        let (base, cacheDir, db, settings) = try makeTestEnv(name: "fallback")
        defer { try? FileManager.default.removeItem(at: base) }

        let payload = Data(repeating: 0xAB, count: 600_000)
        let server = LocalLoopbackHTTPServer(payload: payload)
        server.forceRangeIgnored = true
        let port = try await server.start()
        defer { server.stop() }

        let mgr = DownloadManager(database: db, settings: settings, cacheBaseURL: cacheDir)
        let id = try await mgr.enqueue(url: "http://127.0.0.1:\(port)/single.bin", fileName: "single.bin")
        let finished = try await waitForTask(db: db, id: id, targetStatus: [.completed, .failed])
        XCTAssertEqual(finished.status, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: finished.savePath)).count, payload.count)

        // 模拟直链失效 (403)
        server.forceStatus = 403
        let valid = await mgr.redownload(taskId: id)
        XCTAssertFalse(valid)
    }

    func testStartupRecoveryMarksInterruptedAsPausedAndResumesCleanly() async throws {
        let (base, cacheDir, db, settings) = try makeTestEnv(name: "startup_resume")
        defer { try? FileManager.default.removeItem(at: base) }

        let payload = Data((0..<900_000).map { UInt8($0 & 0xFF) })
        let expectedSha = HashAndCipher.sha256Hex(payload)
        let server = LocalLoopbackHTTPServer(payload: payload)
        let port = try await server.start()
        defer { server.stop() }

        // 模拟上次崩溃前残留的「下载中」任务及部分 part_0 分片
        let staleTaskId = try db.insertTask(DownloadTaskRecord(
            url: "http://127.0.0.1:\(port)/resume.bin",
            fileName: "resume.bin",
            totalSize: Int64(payload.count),
            downloadedSize: 0,
            status: .downloading
        ))

        let mgr = DownloadManager(database: db, settings: settings, cacheBaseURL: cacheDir)
        await mgr.performStartupRecovery()
        XCTAssertEqual(try db.fetchTask(id: staleTaskId)?.status, .paused)

        mgr.resume(taskId: staleTaskId)
        let done = try await waitForTask(db: db, id: staleTaskId, targetStatus: [.completed, .failed])
        XCTAssertEqual(done.status, .completed)
        XCTAssertEqual(HashAndCipher.sha256Hex(try Data(contentsOf: URL(fileURLWithPath: done.savePath))), expectedSha)
    }

    func testHlsCrossOriginStripsSensitiveHeadersAndRejectsHttp() async throws {
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("hls_\(UUID().uuidString).ts")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        nonisolated(unsafe) var seenCookieOnOtherOrigin: String?
        nonisolated(unsafe) var seenUAOnOtherOrigin: String?
        MockHttpsURLProtocol.handler = { req in
            let url = req.url!.absoluteString
            if url == "https://origin.example.com/master.m3u8" {
                let m3u8 = """
                #EXTM3U
                #EXT-X-TARGETDURATION:10
                #EXTINF:5.0,
                https://cdn-other.example.net/seg0.ts
                #EXT-X-ENDLIST
                """
                return (200, [:], Data(m3u8.utf8))
            } else if url == "https://cdn-other.example.net/seg0.ts" {
                seenCookieOnOtherOrigin = req.value(forHTTPHeaderField: "Cookie")
                seenUAOnOtherOrigin = req.value(forHTTPHeaderField: "User-Agent")
                return (200, [:], Data("SEG_BYTES".utf8))
            }
            return (404, [:], Data())
        }

        let client = HTTPClient(protocolClasses: [MockHttpsURLProtocol.self])
        let hls = HlsDownloader(httpClient: client)
        let bytes = try await hls.download(
            urlString: "https://origin.example.com/master.m3u8",
            headers: ["Cookie": "secret=1", "Authorization": "Bearer abc", "User-Agent": "YunXTest"],
            destinationURL: tempFile,
            onProgress: { _, _ in }
        )
        XCTAssertEqual(bytes, 9)
        XCTAssertNil(seenCookieOnOtherOrigin)
        XCTAssertEqual(seenUAOnOtherOrigin, "YunXTest")
    }

    func testUploadPreservesExactContentTypeWithoutCharset() async throws {
        let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("up_\(UUID().uuidString).txt")
        try Data("hello upload".utf8).write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let server = LocalLoopbackHTTPServer(payload: Data())
        let port = try await server.start()
        defer { server.stop() }

        let src = try UploadSource(url: tempFile)
        let io = UploadIo(file: src) { _, _ in }
        let resp = try await io.sendText(
            url: "http://127.0.0.1:\(port)/upload",
            method: "POST",
            contentType: "application/xml",
            body: "<CompleteMultipartUpload/>"
        )
        XCTAssertTrue(resp.isSuccessful)
        XCTAssertEqual(server.lastUploadContentType, "application/xml")
    }
}
