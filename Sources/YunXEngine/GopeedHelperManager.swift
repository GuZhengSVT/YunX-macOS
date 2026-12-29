// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import Foundation
import YunXCore

/// 管理随包携带的独立 Go 下载辅助进程 `YunXGopeedHelper`（基于 Gopeed v2.0.0 GPL-3.0）
/// - 通过 127.0.0.1 随机空闲端口通信，强制每实例随机 `X-Api-Token`
/// - 保持标准输入管道开启，主应用异常退出时 helper 立即收到 EOF 并安全关闭
/// - 每次启动自动通过 REST 写入 `maxRunning` 与 `BT 不做种`（`seedTime=1`, 非 0）
public final class GopeedHelperManager: HTTPDownloadEngineBridge, @unchecked Sendable {
    public static let shared = GopeedHelperManager()

    private struct State {
        var process: Process?
        var stdinPipe: Pipe?
        var port: Int = 0
        var token: String = ""
        var storageDir: URL?
        var tempDir: URL?
        var downloadDir: URL?
        var maxRunning: Int = 3
        var versionCache: String = ""
    }

    // 一次批量入队只启动一个进程，避免并发打开同一个 BoltDB。
    private actor Startup {
        private var pending: Task<Void, Error>?

        func run(_ operation: @escaping @Sendable () async throws -> Void) async throws {
            if let pending { return try await pending.value }
            let task = Task { try await operation() }
            pending = task
            defer { pending = nil }
            try await task.value
        }
    }

    private let startup = Startup()
    private let state = LockedBox(State())
    private let httpClient: HTTPClient
    private let explicitBinaryURL: URL?
    private let customBaseDir: URL?

    public init(
        httpClient: HTTPClient = .shared,
        explicitBinaryURL: URL? = nil,
        customBaseDir: URL? = nil
    ) {
        self.httpClient = httpClient
        self.explicitBinaryURL = explicitBinaryURL
        self.customBaseDir = customBaseDir
    }

    public var isAvailable: Bool {
        resolveBinaryURL() != nil
    }

    public var isRunning: Bool {
        state.withLock { st in
            guard let p = st.process else { return false }
            return p.isRunning && st.port > 0
        }
    }

    public var currentPort: Int {
        state.withLock { $0.port }
    }

    public func resolveBinaryURL() -> URL? {
        if let explicitBinaryURL, FileManager.default.isExecutableFile(atPath: explicitBinaryURL.path) {
            return explicitBinaryURL
        }
        if let envPath = ProcessInfo.processInfo.environment["YUNX_GOPEED_HELPER_PATH"],
           FileManager.default.isExecutableFile(atPath: envPath) {
            return URL(fileURLWithPath: envPath)
        }
        // 1. 打包后 .app/Contents/Helpers/YunXGopeedHelper
        let bundled = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/YunXGopeedHelper")
        if FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        // 2. 开发态 / swift test 仓库内 Helper/YunXGopeedHelper/YunXGopeedHelper
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let candidates = [
            cwd.appendingPathComponent("Helper/YunXGopeedHelper/YunXGopeedHelper"),
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // YunXEngine
                .deletingLastPathComponent() // Sources
                .deletingLastPathComponent() // RepoRoot
                .appendingPathComponent("Helper/YunXGopeedHelper/YunXGopeedHelper")
        ]
        for c in candidates where FileManager.default.isExecutableFile(atPath: c.path) {
            return c
        }
        return nil
    }

    private func baseDataDirectory() throws -> URL {
        if let customBaseDir {
            try FileManager.default.createDirectory(at: customBaseDir, withIntermediateDirectories: true)
            return customBaseDir
        }
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = support.appendingPathComponent("YunX/gopeed", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public func startIfNeeded(downloadDir: URL, maxRunning: Int) async throws {
        try await startup.run { [self] in
            if isRunning {
                if state.withLock({ $0.downloadDir != downloadDir || $0.maxRunning != maxRunning }) {
                    try await applyRuntimeConfig(downloadDir: downloadDir, maxRunning: maxRunning)
                }
                return
            }
            try await launch(downloadDir: downloadDir, maxRunning: maxRunning)
        }
    }

    private func launch(downloadDir: URL, maxRunning: Int) async throws {

        guard let binURL = resolveBinaryURL() else {
            throw YunXError.unsupported("未找到磁力引擎辅助程序 YunXGopeedHelper")
        }

        let baseDir = try baseDataDirectory()
        let storageDir = baseDir.appendingPathComponent("store", isDirectory: true)
        let tempDir = baseDir.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: storageDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: downloadDir, withIntermediateDirectories: true)

        let token = HashAndCipher.randomHexLower(byteCount: 32)
        let clampedMax = max(1, maxRunning)

        let proc = Process()
        proc.executableURL = binURL
        proc.arguments = [
            "--storage-dir", storageDir.path,
            "--temp-dir", tempDir.path,
            "--download-dir", downloadDir.path,
            "--max-running", String(clampedMax)
        ]
        var env = ProcessInfo.processInfo.environment
        env["YUNX_GOPEED_TOKEN"] = token
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        try proc.run()
        var ready = false
        defer {
            if !ready {
                try? stdinPipe.fileHandleForWriting.close()
                if proc.isRunning { proc.terminate() }
            }
        }

        // 异步读取握手首行 {"port": N}（上限 15 秒）
        let port: Int = try await withThrowingTaskGroup(of: Int.self) { group in
            group.addTask {
                var buf = Data()
                let handle = stdoutPipe.fileHandleForReading
                while true {
                    try Task.checkCancellation()
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        if !proc.isRunning {
                            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                            let errStr = String(data: errData, encoding: .utf8) ?? ""
                            throw YunXError.server(code: "GOPEED_EXIT", message: "YunXGopeedHelper 启动退出: \(errStr)")
                        }
                        try await Task.sleep(nanoseconds: 50_000_000)
                        continue
                    }
                    buf.append(chunk)
                    if let nl = buf.firstIndex(of: 0x0A) {
                        let lineData = buf[..<nl]
                        if let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                           let p = json["port"] as? Int, p > 0 {
                            return p
                        }
                        throw YunXError.server(code: "GOPEED_HANDSHAKE", message: "YunXGopeedHelper 握手响应无效")
                    }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 15_000_000_000)
                if proc.isRunning { proc.terminate() }
                throw YunXError.network("启动 YunXGopeedHelper 超时")
            }
            guard let first = try await group.next() else {
                throw YunXError.network("YunXGopeedHelper 启动失败")
            }
            group.cancelAll()
            return first
        }

        // 持续排空 stdout/stderr 防止管道阻塞
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            _ = handle.availableData
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let d = handle.availableData
            if !d.isEmpty, let msg = String(data: d, encoding: .utf8) {
                DiagnosticLog.shared.info(.engine, "GopeedHelper: \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }

        proc.terminationHandler = { [weak self] _ in
            self?.state.withLock { st in
                if st.process === proc {
                    st.process = nil
                    st.port = 0
                    st.stdinPipe = nil
                }
            }
        }

        state.withLock { st in
            st.process = proc
            st.stdinPipe = stdinPipe
            st.port = port
            st.token = token
            st.storageDir = storageDir
            st.tempDir = tempDir
            st.downloadDir = downloadDir
            st.maxRunning = clampedMax
        }

        try await applyRuntimeConfig(downloadDir: downloadDir, maxRunning: clampedMax)
        ready = true
    }

    public func stop() {
        let (proc, pipe) = state.withLock { st -> (Process?, Pipe?) in
            let p = st.process
            let sp = st.stdinPipe
            st.process = nil
            st.stdinPipe = nil
            st.port = 0
            st.token = ""
            return (p, sp)
        }
        try? pipe?.fileHandleForWriting.close()
        if let proc, proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(3.0)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
    }

    // MARK: - Runtime Config (GET -> patch -> PUT)

    private func applyRuntimeConfig(downloadDir: URL, maxRunning: Int) async throws {
        let getResp = try await invoke(method: "GET", path: "/api/v1/config")
        var cfg = (getResp["data"] as? [String: Any]) ?? [:]
        cfg["downloadDir"] = downloadDir.path
        cfg["maxRunning"] = max(1, maxRunning)
        var protocols = (cfg["protocolConfig"] as? [String: Any]) ?? [:]
        var bt = (protocols["bt"] as? [String: Any]) ?? [:]
        // BT 不做种：seedTime=1（绝不能设 0，否则会永远做种）
        bt["seedKeep"] = false
        bt["seedRatio"] = 0
        bt["seedTime"] = 1
        protocols["bt"] = bt
        cfg["protocolConfig"] = protocols
        _ = try await invoke(method: "PUT", path: "/api/v1/config", jsonBody: cfg)
        state.withLock {
            $0.downloadDir = downloadDir
            $0.maxRunning = maxRunning
        }
    }

    public func updateDownloadDirectoryAndMaxRunning(downloadDir: URL, maxRunning: Int) async {
        guard isRunning else { return }
        _ = try? await applyRuntimeConfig(downloadDir: downloadDir, maxRunning: maxRunning)
        await updateMaxRunning(maxRunning)
    }

    public func updateMaxRunning(_ maxRunning: Int) async {
        guard isRunning else { return }
        let clamped = max(1, maxRunning)
        state.withLock { $0.maxRunning = clamped }
        do {
            let getResp = try await invoke(method: "GET", path: "/api/v1/config")
            guard var cfg = getResp["data"] as? [String: Any] else { return }
            cfg["maxRunning"] = clamped
            _ = try await invoke(method: "PUT", path: "/api/v1/config", jsonBody: cfg)

            // 补位唤醒排队中的 wait 任务（仅唤醒空位数）
            let tasksResp = try await invoke(method: "GET", path: "/api/v1/tasks")
            let arr = (tasksResp["data"] as? [[String: Any]]) ?? []
            var running = 0
            var waitingIds = [String]()
            for t in arr {
                let status = t["status"] as? String ?? ""
                if status == "running" {
                    running += 1
                } else if status == "wait", let id = t["id"] as? String, !id.isEmpty {
                    waitingIds.append(id)
                }
            }
            var freeSlots = clamped - running
            for id in waitingIds {
                guard freeSlots > 0 else { break }
                _ = try? await invoke(method: "PUT", path: "/api/v1/tasks/\(id)/continue")
                freeSlots -= 1
            }
        } catch {
            DiagnosticLog.shared.warn(.engine, "更新 Gopeed maxRunning 失败: \(error.localizedDescription)")
        }
    }

    // MARK: - MagnetEngineBridge

    public func engineVersion() async throws -> String {
        let json = try await invoke(method: "GET", path: "/api/v1/info")
        let data = json["data"] as? [String: Any]
        return data?["version"] as? String ?? ""
    }

    public func createTask(url: String, saveDir: URL, name: String) async throws -> String {
        try await createTask(url: url, saveDir: saveDir, name: name, headers: [:], connections: 0)
    }

    public func createTask(url: String, saveDir: URL, name: String, headers: [String: String], connections: Int) async throws -> String {
        var reqObj: [String: Any] = ["url": url]
        if !headers.isEmpty { reqObj["extra"] = ["header": headers] }
        var optsObj: [String: Any] = ["path": saveDir.path]
        if connections > 0 { optsObj["extra"] = ["connections": connections] }
        if !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            optsObj["name"] = name
        }
        let body: [String: Any] = [
            "req": reqObj,
            "opts": optsObj
        ]
        let json = try await invoke(method: "POST", path: "/api/v1/tasks", jsonBody: body)
        guard let id = json["data"] as? String, !id.isEmpty else {
            throw YunXError.server(code: "GOPEED", message: "Gopeed 未返回任务 ID")
        }
        return id
    }

    public func taskStatus(engineTaskId: String) async throws -> MagnetEngineTaskStatus {
        let json = try await invoke(method: "GET", path: "/api/v1/tasks/\(engineTaskId)")
        guard let data = json["data"] as? [String: Any] else {
            throw YunXError.server(code: "GOPEED", message: "缺少任务详情状态")
        }
        let status = data["status"] as? String ?? ""
        let progress = data["progress"] as? [String: Any]
        let downloaded = (progress?["downloaded"] as? NSNumber)?.int64Value ?? 0
        let speed = (progress?["speed"] as? NSNumber)?.int64Value ?? 0
        let meta = data["meta"] as? [String: Any]
        let res = meta?["res"] as? [String: Any]
        let total = (res?["size"] as? NSNumber)?.int64Value ?? 0
        let errMsg = data["errMsg"] as? String ?? ""
        return MagnetEngineTaskStatus(status: status, downloaded: downloaded, total: total, speed: speed, errorMessage: errMsg)
    }

    public func taskDetail(engineTaskId: String) async throws -> MagnetEngineTaskDetail {
        let json = try await invoke(method: "GET", path: "/api/v1/tasks/\(engineTaskId)")
        guard let data = json["data"] as? [String: Any] else {
            throw YunXError.server(code: "GOPEED", message: "缺少任务详情")
        }
        let meta = data["meta"] as? [String: Any]
        let res = meta?["res"] as? [String: Any]
        let files = (res?["files"] as? [[String: Any]]) ?? []
        let hasSubPath = files.contains { !((($0["path"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
        let name = (res?["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? (data["name"] as? String)
            ?? ""
        return MagnetEngineTaskDetail(name: name, fileCount: files.count, isFolder: hasSubPath || files.count > 1)
    }

    public func pauseTask(engineTaskId: String) async throws {
        if let info = try? await invoke(method: "GET", path: "/api/v1/tasks/\(engineTaskId)"),
           let data = info["data"] as? [String: Any],
           (data["protocol"] as? String) == "bt" {
            let meta = data["meta"] as? [String: Any]
            if meta?["res"] == nil || meta?["res"] is NSNull {
                // 未拿到种子元数据时 bt.Fetcher.Resolve 正持有 task.lock；直接跳过避免阻塞
                return
            }
        }
        _ = try await invoke(method: "PUT", path: "/api/v1/tasks/\(engineTaskId)/pause")
    }

    public func continueTask(engineTaskId: String) async throws {
        _ = try await invoke(method: "PUT", path: "/api/v1/tasks/\(engineTaskId)/continue")
    }

    public func deleteTask(engineTaskId: String) async throws {
        _ = try await invoke(method: "DELETE", path: "/api/v1/tasks/\(engineTaskId)")
    }

    // MARK: - Authenticated Loopback REST Invocation

    public func invoke(method: String, path: String, jsonBody: Any? = nil) async throws -> [String: Any] {
        let (port, token) = state.withLock { ($0.port, $0.token) }
        guard port > 0, !token.isEmpty else {
            throw YunXError.unsupported("磁力引擎尚未启动")
        }
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else {
            throw YunXError.invalidArgument("无效引擎接口路径: \(path)")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(token, forHTTPHeaderField: "X-Api-Token")
        if let jsonBody {
            req.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let resp = try await httpClient.execute(req, allowRedirects: false)
        guard let obj = try JSONSerialization.jsonObject(with: resp.data) as? [String: Any] else {
            throw YunXError.server(code: "GOPEED_HTTP_\(resp.statusCode)", message: "Gopeed 响应解析失败")
        }
        let code = (obj["code"] as? NSNumber)?.intValue ?? 0
        if !resp.isSuccessful || code != 0 {
            let msg = (obj["msg"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "HTTP \(resp.statusCode)"
            throw YunXError.server(code: "GOPEED(\(code))", message: msg)
        }
        return obj
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
