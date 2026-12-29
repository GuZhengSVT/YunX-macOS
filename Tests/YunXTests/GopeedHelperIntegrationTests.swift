import Network
import XCTest
@testable import YunXCore
@testable import YunXEngine

private final class GopeedFixtureHTTPServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "test.gopeed.fixture.http")
    private var listener: NWListener?
    private let payload: Data
    let receivedReferer = LockedBox(false)
    let delayResponses = LockedBox(false)

    init(payload: Data) {
        self.payload = payload
    }

    func start() async throws -> UInt16 {
        let l = try NWListener(using: .tcp, on: .any)
        self.listener = l
        return try await withCheckedThrowingContinuation { cont in
            let done = LockedBox(false)
            l.stateUpdateHandler = { st in
                let ok = done.withLock { d -> Bool in
                    if d { return false }
                    if case .ready = st { d = true; return true }
                    if case .failed = st { d = true; return true }
                    return false
                }
                guard ok else { return }
                if case .ready = st, let port = l.port?.rawValue {
                    cont.resume(returning: port)
                } else if case .failed(let e) = st {
                    cont.resume(throwing: e)
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            l.start(queue: self.queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        readReq(conn, buf: Data())
    }

    private func readReq(_ conn: NWConnection, buf: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, _ in
            guard let self else { conn.cancel(); return }
            var cur = buf
            if let data { cur.append(data) }
            guard let sep = cur.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete { conn.cancel() } else { self.readReq(conn, buf: cur) }
                return
            }
            let head = String(data: cur[..<sep.lowerBound], encoding: .utf8) ?? ""
            let lines = head.components(separatedBy: "\r\n")
            let method = lines.first?.split(separator: " ").first.map(String.init) ?? "GET"
            if lines.contains(where: { $0.lowercased() == "referer: https://mp.weixin.qq.com/" }) {
                self.receivedReferer.set(true)
            }
            var rangeHeader: String?
            for l in lines.dropFirst() {
                if l.lowercased().hasPrefix("range:") {
                    rangeHeader = String(l.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                }
            }

            // 略微限速发送以模拟可暂停的任务窗口
            if let rangeHeader, rangeHeader.hasPrefix("bytes=") {
                let spec = rangeHeader.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
                let start = Int(spec[0]) ?? 0
                let end = spec.count > 1 && !spec[1].isEmpty ? min(self.payload.count - 1, Int(spec[1]) ?? (self.payload.count - 1)) : (self.payload.count - 1)
                let slice = start <= end ? Data(self.payload[start...end]) : Data()
                let respHead = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(start)-\(end)/\(self.payload.count)\r\nContent-Length: \(slice.count)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
                var out = Data(respHead.utf8)
                if method != "HEAD" { out.append(slice) }
                if self.delayResponses.get() && method == "GET" {
                    let delayed = out
                    self.queue.asyncAfter(deadline: .now() + 0.5) {
                        conn.send(content: delayed, completion: .contentProcessed { _ in conn.cancel() })
                    }
                } else {
                    conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
                }
            } else {
                let respHead = "HTTP/1.1 200 OK\r\nContent-Length: \(self.payload.count)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n\r\n"
                var out = Data(respHead.utf8)
                if method != "HEAD" { out.append(self.payload) }
                if self.delayResponses.get() && method == "GET" {
                    let delayed = out
                    self.queue.asyncAfter(deadline: .now() + 0.5) {
                        conn.send(content: delayed, completion: .contentProcessed { _ in conn.cancel() })
                    }
                } else {
                    conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
                }
            }
        }
    }
}

final class GopeedHelperIntegrationTests: XCTestCase {

    func testHTTPQueueUsesHelperAndCommitsFilesWithoutOverwriting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = GopeedHelperManager(customBaseDir: root.appendingPathComponent("gopeed"))
        defer { helper.stop() }
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "YunX.test.\(UUID())")!)
        let dir = root.appendingPathComponent("downloads", isDirectory: true)
        settings.setDownloadDirectory(dir)
        settings.defaultDownloadThreads = 2
        settings.downloadRetryCount = 0
        let db = try YunXDatabase(path: ":memory:")
        let manager = DownloadManager(database: db, settings: settings, cacheBaseURL: root.appendingPathComponent("cache"))
        manager.magnetBridge = helper
        let payload = Data(repeating: 42, count: 1024 * 256)
        let server = GopeedFixtureHTTPServer(payload: payload)
        let port = try await server.start()
        defer { server.stop() }
        let url = "http://127.0.0.1:\(port)/test.bin"
        var item = DownloadTaskRecord(url: url, fileName: "test.bin")
        XCTAssertFalse(manager.shouldUseGopeedHTTP(item))
        settings.gopeedHTTPEnabled = true
        XCTAssertTrue(manager.shouldUseGopeedHTTP(item))
        item.platform = DownloadPlatform.github
        XCTAssertFalse(manager.shouldUseGopeedHTTP(item))
        item.platform = DownloadPlatform.baidu
        settings.baiduP2P.enabled = true
        XCTAssertFalse(manager.shouldUseGopeedHTTP(item))
        item.platform = DownloadPlatform.generic
        item.requestHeadersJson = DownloadTaskRecord.encodeHeaders(["Cookie": "example=test"])
        XCTAssertFalse(manager.shouldUseGopeedHTTP(item))
        item.requestHeadersJson = "{}"
        item.mergeAudioUrl = "https://example.com/audio"
        XCTAssertFalse(manager.shouldUseGopeedHTTP(item))
        item.mergeAudioUrl = ""
        item.url += ".m3u8"
        XCTAssertFalse(manager.shouldUseGopeedHTTP(item))

        let headers = ["Referer": "https://mp.weixin.qq.com/"]
        var ids: [Int64] = []
        for index in 0..<2 {
            ids.append(try await manager.enqueue(url: url + "?n=\(index)", fileName: "同名/原始.bin", headers: headers))
        }
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            let tasks = try db.fetchTaskSummaries()
            if tasks.allSatisfy({ $0.status == .completed || $0.status == .failed }) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let tasks = try db.fetchAllTasks()
        XCTAssertTrue(helper.isRunning)
        XCTAssertTrue(server.receivedReferer.get())
        XCTAssertEqual(tasks.count, 2)
        XCTAssertEqual(Set(tasks.map(\.savePath)).count, 2)
        for task in tasks {
            XCTAssertEqual(task.status, .completed, task.errorMsg)
            XCTAssertTrue(task.engineTaskId.isEmpty)
            guard task.status == .completed else { continue }
            XCTAssertTrue(task.savePath.hasPrefix(dir.appendingPathComponent("同名").path + "/"))
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: task.savePath)), payload)
        }
        for id in ids { await manager.remove(taskId: id) }
    }

    func testHTTPQueuePausesAndRestartsWithOriginalEngine() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let helper = GopeedHelperManager(customBaseDir: root.appendingPathComponent("engine"))
        defer { helper.stop() }
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "YunX.test.\(UUID())")!)
        settings.setDownloadDirectory(root.appendingPathComponent("downloads", isDirectory: true))
        settings.gopeedHTTPEnabled = true
        settings.defaultDownloadThreads = 1
        settings.downloadRetryCount = 0
        let db = try YunXDatabase(path: ":memory:")
        let manager = DownloadManager(database: db, settings: settings, cacheBaseURL: root.appendingPathComponent("cache"))
        manager.magnetBridge = helper
        let payload = Data(repeating: 87, count: 512 * 1024)
        let server = GopeedFixtureHTTPServer(payload: payload)
        server.delayResponses.set(true)
        let port = try await server.start()
        defer { server.stop() }
        let id = try await manager.enqueue(url: "http://127.0.0.1:\(port)/clip.mp4", fileName: "video.mp4")
        let limit = Date().addingTimeInterval(10)
        while Date() < limit {
            if let task = try db.fetchTask(id: id), !task.engineTaskId.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        await manager.pause(taskId: id)
        let paused = try XCTUnwrap(db.fetchTask(id: id))
        XCTAssertEqual(paused.status, .paused)
        XCTAssertFalse(paused.engineTaskId.isEmpty)
        helper.stop()
        server.delayResponses.set(false)
        settings.gopeedHTTPEnabled = false
        manager.resume(taskId: id)
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            let current = try XCTUnwrap(db.fetchTask(id: id))
            if current.status != .pending && current.status != .downloading { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let final = try XCTUnwrap(db.fetchTask(id: id))
        XCTAssertTrue(helper.isRunning)
        XCTAssertEqual(final.status, .completed, final.errorMsg)
        if final.status == .completed {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: final.savePath)), payload)
        }
        await manager.remove(taskId: id)
    }

    func testGopeedHelperAuthConfigPersistenceAndMagnetTask() async throws {
        let testRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("yunx_gopeed_test_\(UUID().uuidString)", isDirectory: true)
        let helperBase = testRoot.appendingPathComponent("gopeed_state", isDirectory: true)
        let downloadDir = testRoot.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: helperBase, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloadDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: testRoot) }

        let mgr = GopeedHelperManager(customBaseDir: helperBase)
        XCTAssertTrue(mgr.isAvailable, "YunXGopeedHelper 二进制必须已通过 build_gopeed_helper.sh 编译")

        try await mgr.startIfNeeded(downloadDir: downloadDir, maxRunning: 2)
        defer { mgr.stop() }
        XCTAssertTrue(mgr.isRunning)

        // 1. 验证未携带 X-Api-Token 时返回 401
        let unauthURL = URL(string: "http://127.0.0.1:\(mgr.currentPort)/api/v1/info")!
        let unauthResp = try await HTTPClient.shared.get(unauthURL)
        XCTAssertEqual(unauthResp.statusCode, 401)

        // 2. 验证版本与 BT 不做种配置（seedTime == 1）
        let version = try await mgr.engineVersion()
        XCTAssertFalse(version.isEmpty)
        let cfgResp = try await mgr.invoke(method: "GET", path: "/api/v1/config")
        let cfgData = cfgResp["data"] as? [String: Any]
        let proto = cfgData?["protocolConfig"] as? [String: Any]
        let bt = proto?["bt"] as? [String: Any]
        XCTAssertEqual((bt?["seedKeep"] as? Bool), false)
        XCTAssertEqual((bt?["seedTime"] as? NSNumber)?.intValue, 1)

        // 3. 验证磁力任务接收、状态查询、非阻塞删除以及不污染工作目录 .torrent.bolt.db
        let magnetUrl = "magnet:?xt=urn:btih:0123456789ABCDEF0123456789ABCDEF01234567&dn=YunX+Test+Magnet"
        let magnetId = try await mgr.createTask(url: magnetUrl, saveDir: downloadDir, name: "")
        XCTAssertFalse(magnetId.isEmpty)
        let mStatus = try await mgr.taskStatus(engineTaskId: magnetId)
        XCTAssertTrue(["wait", "running", "ready", "pause", "done"].contains(mStatus.status))
        try await mgr.pauseTask(engineTaskId: magnetId)
        try await mgr.deleteTask(engineTaskId: magnetId)
        let strayBoltPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".torrent.bolt.db").path
        XCTAssertFalse(FileManager.default.fileExists(atPath: strayBoltPath), "helper 不得在调用方当前工作目录遗留 .torrent.bolt.db")

        // 4. 启动本地 HTTP 测试服务并创建任务 -> 暂停 -> 杀掉并重启 Helper（共享 BoltDB）-> 恢复并完成
        let payload = Data((0..<262_144).map { UInt8(($0 * 17) & 0xFF) })
        let expectedSha = HashAndCipher.sha256Hex(payload)
        let server = GopeedFixtureHTTPServer(payload: payload)
        let httpPort = try await server.start()
        defer { server.stop() }

        let taskId = try await mgr.createTask(
            url: "http://127.0.0.1:\(httpPort)/gopeed_sample.bin",
            saveDir: downloadDir,
            name: "gopeed_sample.bin"
        )
        try await Task.sleep(nanoseconds: 200_000_000)
        try? await mgr.pauseTask(engineTaskId: taskId)

        // 停止并重启同一个 BoltDB 存储目录的 Helper
        mgr.stop()
        XCTAssertFalse(mgr.isRunning)

        let mgr2 = GopeedHelperManager(customBaseDir: helperBase)
        try await mgr2.startIfNeeded(downloadDir: downloadDir, maxRunning: 3)
        defer { mgr2.stop() }
        try? await mgr2.continueTask(engineTaskId: taskId)

        let deadline = Date().addingTimeInterval(10.0)
        var finalStatus = ""
        while Date() < deadline {
            let st = try await mgr2.taskStatus(engineTaskId: taskId)
            finalStatus = st.status
            if finalStatus == "done" || finalStatus == "error" { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(finalStatus, "done")
        let downloadedFile = downloadDir.appendingPathComponent("gopeed_sample.bin")
        XCTAssertTrue(FileManager.default.fileExists(atPath: downloadedFile.path))
        let diskData = try Data(contentsOf: downloadedFile)
        XCTAssertEqual(HashAndCipher.sha256Hex(diskData), expectedSha)
    }
}
