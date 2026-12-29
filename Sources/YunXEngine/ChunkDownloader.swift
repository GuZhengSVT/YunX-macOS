// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (ChunkDownloader.kt)

import CryptoKit
import Foundation
import YunXCore

public enum ChunkResult: Sendable {
    case ok
    case rangeIgnored
    case failed
}

public final class ChunkLiveState: @unchecked Sendable {
    private let lock = NSLock()
    public let start: Int64
    public let end: Int64
    public let totalExpected: Int64
    private var _bytes: Int64
    private var _lastBytes: Int64
    private var _lastAtMs: Int64
    private var _lastProgressAtMs: Int64
    private var _lastBps: Int64 = 0
    private var _preempt: Bool = false
    private var _preemptCount: Int = 0
    private var _lastPreemptAtMs: Int64 = 0
    public let startedAtMs: Int64

    public init(start: Int64, end: Int64, initialBytes: Int64 = 0) {
        self.start = start
        self.end = end
        self.totalExpected = end == Int64.max ? -1 : (end - start + 1)
        self._bytes = initialBytes
        self._lastBytes = initialBytes
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        self.startedAtMs = now
        self._lastAtMs = now
        self._lastProgressAtMs = now
    }

    public func setBytes(_ b: Int64) {
        lock.lock()
        if b > _bytes {
            _lastProgressAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        }
        _bytes = b
        lock.unlock()
    }

    public func addBytes(_ delta: Int64) {
        guard delta > 0 else { return }
        lock.lock()
        _bytes += delta
        _lastProgressAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        lock.unlock()
    }

    public func sampleSpeed(nowMs: Int64) -> (bytes: Int64, lastBps: Int64, elapsedMs: Int64) {
        lock.lock()
        defer { lock.unlock() }
        let dt = max(1, nowMs - _lastAtMs)
        let db = max(0, _bytes - _lastBytes)
        _lastBps = (db * 1000) / dt
        _lastBytes = _bytes
        _lastAtMs = nowMs
        return (_bytes, _lastBps, max(0, nowMs - startedAtMs))
    }

    public func markPreempted(nowMs: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard _preemptCount < 3, (nowMs - _lastPreemptAtMs) >= 10_000 else {
            return false
        }
        _preempt = true
        _preemptCount += 1
        _lastPreemptAtMs = nowMs
        return true
    }

    public func consumePreemptFlag() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let v = _preempt
        _preempt = false
        return v
    }

    public var isPreempted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _preempt
    }
}

private struct PreemptedError: Error {}
private struct HtmlResponseError: Error {}

/// 基于 URLSessionDataDelegate 的流式响应载体（首包头到达即返回，支持即时打断阻塞读）
private final class StreamingTaskContext: NSObject, @unchecked Sendable {
    let continuation: AsyncThrowingStream<Data, Error>.Continuation
    var headerContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private let lock = NSLock()
    var responseResolved = false

    init(
        continuation: AsyncThrowingStream<Data, Error>.Continuation,
        headerContinuation: CheckedContinuation<HTTPURLResponse, Error>
    ) {
        self.continuation = continuation
        self.headerContinuation = headerContinuation
    }

    func resolveHeader(_ response: HTTPURLResponse) {
        lock.lock()
        let cont = headerContinuation
        headerContinuation = nil
        responseResolved = true
        lock.unlock()
        cont?.resume(returning: response)
    }

    func failHeader(_ error: Error) {
        lock.lock()
        let cont = headerContinuation
        headerContinuation = nil
        responseResolved = true
        lock.unlock()
        cont?.resume(throwing: error)
    }
}

private final class StreamingSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var contexts: [Int: StreamingTaskContext] = [:]

    func register(_ task: URLSessionTask, context: StreamingTaskContext) {
        lock.lock()
        contexts[task.taskIdentifier] = context
        lock.unlock()
    }

    private func context(for task: URLSessionTask) -> StreamingTaskContext? {
        lock.lock()
        defer { lock.unlock() }
        return contexts[task.taskIdentifier]
    }

    private func removeContext(for task: URLSessionTask) -> StreamingTaskContext? {
        lock.lock()
        defer { lock.unlock() }
        return contexts.removeValue(forKey: task.taskIdentifier)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse,
              let ctx = context(for: dataTask) else {
            completionHandler(.cancel)
            return
        }
        ctx.resolveHeader(http)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let ctx = context(for: dataTask), !data.isEmpty else { return }
        ctx.continuation.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ctx = removeContext(for: task) else { return }
        if let error {
            let mapped: Error
            if let urlErr = error as? URLError, urlErr.code == .cancelled {
                mapped = CancellationError()
            } else {
                mapped = error
            }
            ctx.failHeader(mapped)
            ctx.continuation.finish(throwing: mapped)
        } else {
            ctx.failHeader(YunXError.network("请求未收到响应头即结束"))
            ctx.continuation.finish()
        }
    }
}

/// 分片与流式下载器（Range 校验 + SHA-256 增量验片 + 实时抢占/取消）
public final class ChunkDownloader: @unchecked Sendable {
    public static let chunkRetries = 3
    public static let rangeRetries = 4
    public static let bufferSize = 64 * 1024

    private let httpClient: HTTPClient
    private let speedLimiter: SpeedLimiter?
    private let streamDelegate = StreamingSessionDelegate()
    private let streamSessionLock = NSLock()
    private var _streamSession: URLSession?

    private let callsLock = NSLock()
    private var activeCalls: [Int64: [Int: URLSessionTask]] = [:]
    private var activeChunkCalls: [String: URLSessionTask] = [:]

    public init(httpClient: HTTPClient = .shared, speedLimiter: SpeedLimiter? = nil) {
        self.httpClient = httpClient
        self.speedLimiter = speedLimiter
    }

    private func streamSession() -> URLSession {
        streamSessionLock.lock()
        defer { streamSessionLock.unlock() }
        if let s = _streamSession { return s }
        let baseCfg = httpClient.downloadSession.configuration
        let s = URLSession(configuration: baseCfg, delegate: streamDelegate, delegateQueue: nil)
        _streamSession = s
        return s
    }

    public func resetSession() {
        streamSessionLock.lock()
        _streamSession?.invalidateAndCancel()
        _streamSession = nil
        streamSessionLock.unlock()
    }

    // MARK: - Task Tracking & Cancellation

    private func registerCall(taskId: Int64, chunkKey: String?, task: URLSessionTask) {
        callsLock.lock()
        var map = activeCalls[taskId] ?? [:]
        map[task.taskIdentifier] = task
        activeCalls[taskId] = map
        if let chunkKey {
            activeChunkCalls["\(taskId):\(chunkKey)"] = task
        }
        callsLock.unlock()
    }

    private func unregisterCall(taskId: Int64, chunkKey: String?, task: URLSessionTask) {
        callsLock.lock()
        activeCalls[taskId]?.removeValue(forKey: task.taskIdentifier)
        if activeCalls[taskId]?.isEmpty == true {
            activeCalls.removeValue(forKey: taskId)
        }
        if let chunkKey {
            let key = "\(taskId):\(chunkKey)"
            if activeChunkCalls[key]?.taskIdentifier == task.taskIdentifier {
                activeChunkCalls.removeValue(forKey: key)
            }
        }
        callsLock.unlock()
    }

    public func cancelCalls(taskId: Int64) {
        callsLock.lock()
        let tasks = Array((activeCalls.removeValue(forKey: taskId) ?? [:]).values)
        let prefix = "\(taskId):"
        for key in activeChunkCalls.keys where key.hasPrefix(prefix) {
            activeChunkCalls.removeValue(forKey: key)
        }
        callsLock.unlock()
        tasks.forEach { $0.cancel() }
    }

    public func cancelChunkCall(taskId: Int64, chunkKey: String) {
        callsLock.lock()
        let task = activeChunkCalls.removeValue(forKey: "\(taskId):\(chunkKey)")
        callsLock.unlock()
        task?.cancel()
    }

    // MARK: - Size Probe

    public func getTotalSize(urlString: String, headers: [String: String]) async -> Int64? {
        guard let url = URL(string: urlString) else { return nil }
        // 1) Range 0-0 探测
        var rangeReq = URLRequest(url: url)
        rangeReq.httpMethod = "GET"
        for (k, v) in headers { rangeReq.setValue(v, forHTTPHeaderField: k) }
        rangeReq.setValue("bytes=0-0", forHTTPHeaderField: "Range")

        if let (http, task) = try? await openStreamOnlyHeaders(request: rangeReq) {
            task.cancel()
            let ct = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            if !ct.contains("text/html"), http.statusCode == 206 {
                let cr = http.value(forHTTPHeaderField: "Content-Range")
                if let parsed = HttpRangePolicy.parse(cr), parsed.start == 0, parsed.end == 0, let total = parsed.total, total > 0 {
                    return total
                }
            }
        }

        // 2) 回退普通 GET 读 Content-Length
        var plainReq = URLRequest(url: url)
        plainReq.httpMethod = "GET"
        for (k, v) in headers { plainReq.setValue(v, forHTTPHeaderField: k) }

        if let (http, task) = try? await openStreamOnlyHeaders(request: plainReq) {
            task.cancel()
            let ct = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
            if !ct.contains("text/html"), (200...299).contains(http.statusCode), http.expectedContentLength > 0 {
                return http.expectedContentLength
            }
        }
        return nil
    }

    private func openStreamOnlyHeaders(request: URLRequest) async throws -> (HTTPURLResponse, URLSessionDataTask) {
        let (http, _, task) = try await openStream(request: request)
        return (http, task)
    }

    private func openStream(
        request: URLRequest
    ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>, URLSessionDataTask) {
        let session = streamSession()
        var streamCont: AsyncThrowingStream<Data, Error>.Continuation!
        let stream = AsyncThrowingStream<Data, Error> { cont in
            streamCont = cont
        }
        var createdTask: URLSessionDataTask!
        let response: HTTPURLResponse = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { headerCont in
                let task = session.dataTask(with: request)
                createdTask = task
                let ctx = StreamingTaskContext(continuation: streamCont, headerContinuation: headerCont)
                streamDelegate.register(task, context: ctx)
                task.resume()
            }
        } onCancel: {
            createdTask?.cancel()
        }
        return (response, stream, createdTask)
    }

    // MARK: - Chunk Download

    public func downloadChunk(
        taskId: Int64,
        urlString: String,
        start: Int64,
        end: Int64,
        partURL: URL,
        headers: [String: String],
        liveState: ChunkLiveState?,
        onBytes: @Sendable (Int64) -> Void
    ) async -> (result: ChunkResult, sha256Hex: String?) {
        guard let url = URL(string: urlString) else { return (.failed, nil) }
        let chunkKey = String(start)
        let unknownTotal = (end == Int64.max)
        let expectedTotal = unknownTotal ? Int64.max : (end - start + 1)

        var existing = fileSize(partURL)
        if !unknownTotal && existing >= expectedTotal {
            liveState?.setBytes(expectedTotal)
            let hex = try? sha256HexOfFile(partURL)
            return (.ok, hex)
        }
        liveState?.setBytes(existing)

        let maxAttempts = Self.chunkRetries + Self.rangeRetries
        var attempt = 0

        while attempt < maxAttempts {
            if Task.isCancelled { return (.failed, nil) }
            existing = fileSize(partURL)
            if !unknownTotal && existing >= expectedTotal {
                let hex = try? sha256HexOfFile(partURL)
                return (.ok, hex)
            }

            let from = start + existing
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue(unknownTotal ? "bytes=\(from)-" : "bytes=\(from)-\(end)", forHTTPHeaderField: "Range")

            var activeTask: URLSessionDataTask?
            do {
                let (http, stream, dataTask) = try await openStream(request: req)
                activeTask = dataTask
                registerCall(taskId: taskId, chunkKey: chunkKey, task: dataTask)
                defer {
                    dataTask.cancel()
                    unregisterCall(taskId: taskId, chunkKey: chunkKey, task: dataTask)
                }

                let ct = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
                if ct.contains("text/html") {
                    DiagnosticLog.shared.warn(.download, "分片收到 text/html，拒绝写入")
                    return (.failed, nil)
                }

                if http.statusCode == 200 {
                    // 服务器忽略 Range：立即返回让调度器释放信号量
                    return (.rangeIgnored, nil)
                }
                guard http.statusCode == 206 else {
                    DiagnosticLog.shared.warn(.download, "分片非 206 响应: HTTP \(http.statusCode)")
                    return (.failed, nil)
                }

                let cr = http.value(forHTTPHeaderField: "Content-Range")
                if !HttpRangePolicy.matches(cr, requestedStart: from, requestedEnd: unknownTotal ? nil : end) {
                    DiagnosticLog.shared.warn(.download, "Content-Range 不匹配期望起点 \(from): \(cr ?? "nil")")
                    return (.failed, nil)
                }

                try FileManager.default.createDirectory(at: partURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: partURL.path) {
                    FileManager.default.createFile(atPath: partURL.path, contents: nil)
                }
                let handle = try FileHandle(forUpdating: partURL)
                defer { try? handle.close() }
                try handle.seek(toOffset: UInt64(existing))

                var hasher = try seedSHA256FromPrefix(partURL, prefixBytes: existing)
                var written = existing

                for try await chunk in stream {
                    if Task.isCancelled { throw CancellationError() }
                    if liveState?.consumePreemptFlag() == true {
                        throw PreemptedError()
                    }
                    let remaining = unknownTotal ? Int64(chunk.count) : max(0, expectedTotal - written)
                    if remaining <= 0 { break }

                    let slice: Data
                    if Int64(chunk.count) > remaining {
                        slice = chunk.prefix(Int(remaining))
                    } else {
                        slice = chunk
                    }
                    if !slice.isEmpty {
                        if let speedLimiter {
                            try await speedLimiter.throttle(bytes: Int64(slice.count))
                        }
                        try handle.write(contentsOf: slice)
                        hasher.update(data: slice)
                        let added = Int64(slice.count)
                        written += added
                        liveState?.addBytes(added)
                        onBytes(added)
                    }
                    if !unknownTotal && written >= expectedTotal {
                        break
                    }
                }
                try handle.synchronize()

                if unknownTotal || written == expectedTotal {
                    let digestHex = HashAndCipher.hexLower(Data(hasher.finalize()))
                    return (.ok, digestHex)
                }
                // EOF 提前结束，重连继续
                attempt += 1
            } catch is PreemptedError {
                if let t = activeTask {
                    unregisterCall(taskId: taskId, chunkKey: chunkKey, task: t)
                }
                // 慢连接抢占：零退避立即重连（不消耗 attempt 次数）
                continue
            } catch is CancellationError {
                if liveState?.consumePreemptFlag() == true {
                    continue
                }
                return (.failed, nil)
            } catch {
                if Task.isCancelled { return (.failed, nil) }
                if liveState?.consumePreemptFlag() == true {
                    continue
                }
                attempt += 1
                if attempt >= maxAttempts {
                    return (.failed, nil)
                }
                let backoffMs = min(500 * UInt64(attempt), 3000)
                try? await Task.sleep(nanoseconds: backoffMs * 1_000_000)
            }
        }
        return (.failed, nil)
    }

    // MARK: - Single Stream Fallback

    public func downloadFull(
        taskId: Int64,
        urlString: String,
        targetURL: URL,
        headers: [String: String],
        expectedTotal: Int64,
        onBytes: @Sendable (Int64) -> Void
    ) async throws -> Bool {
        guard let url = URL(string: urlString) else { return false }
        try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: targetURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: targetURL)
        try handle.truncate(atOffset: 0)
        defer { try? handle.close() }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        let (http, stream, dataTask) = try await openStream(request: req)
        registerCall(taskId: taskId, chunkKey: "full", task: dataTask)
        defer {
            dataTask.cancel()
            unregisterCall(taskId: taskId, chunkKey: "full", task: dataTask)
        }

        let ct = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        if ct.contains("text/html") {
            throw HtmlResponseError()
        }
        guard (200...299).contains(http.statusCode) else {
            return false
        }

        var written: Int64 = 0
        for try await chunk in stream {
            try Task.checkCancellation()
            let slice: Data
            if expectedTotal > 0 {
                let remaining = max(0, expectedTotal - written)
                if remaining <= 0 { break }
                slice = Int64(chunk.count) > remaining ? chunk.prefix(Int(remaining)) : chunk
            } else {
                slice = chunk
            }
            if !slice.isEmpty {
                if let speedLimiter {
                    try await speedLimiter.throttle(bytes: Int64(slice.count))
                }
                try handle.write(contentsOf: slice)
                written += Int64(slice.count)
                onBytes(Int64(slice.count))
            }
        }
        try handle.synchronize()
        if expectedTotal > 0 && written < expectedTotal {
            return false
        }
        return written > 0
    }

    // MARK: - Merge & Verify

    public func mergeChunksToDestination(
        parts: [URL],
        expectedDigests: [String: String],
        destinationURL: URL,
        onFullDigest: ((String) -> Void)? = nil,
        onProgress: @Sendable (Int64) -> Void
    ) throws -> Int64 {
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outHandle.close() }

        var totalWritten: Int64 = 0
        var fullDigest = onFullDigest == nil ? nil : SHA256()
        for part in parts {
            if Task.isCancelled { throw CancellationError() }
            let inHandle = try FileHandle(forReadingFrom: part)
            var hasher = SHA256()
            do {
                while let chunk = try inHandle.read(upToCount: Self.bufferSize), !chunk.isEmpty {
                    if Task.isCancelled {
                        try? inHandle.close()
                        throw CancellationError()
                    }
                    hasher.update(data: chunk)
                    fullDigest?.update(data: chunk)
                    try outHandle.write(contentsOf: chunk)
                    totalWritten += Int64(chunk.count)
                }
                try inHandle.close()
            } catch {
                try? inHandle.close()
                throw error
            }

            let actualHex = HashAndCipher.hexLower(Data(hasher.finalize()))
            if let expected = expectedDigests[part.lastPathComponent], expected != actualHex {
                throw YunXError.server(code: "CHECKSUM", message: "分片校验失败: \(part.lastPathComponent)")
            }
            onProgress(totalWritten)
        }
        try outHandle.synchronize()
        if let fullDigest { onFullDigest?(HashAndCipher.hexLower(Data(fullDigest.finalize()))) }
        return totalWritten
    }

    // MARK: - Helpers

    public func fileSize(_ url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let n = attrs[.size] as? NSNumber else {
            return 0
        }
        return n.int64Value
    }

    private func seedSHA256FromPrefix(_ url: URL, prefixBytes: Int64) throws -> SHA256 {
        var hasher = SHA256()
        guard prefixBytes > 0, let handle = try? FileHandle(forReadingFrom: url) else {
            return hasher
        }
        defer { try? handle.close() }
        var remaining = prefixBytes
        while remaining > 0 {
            let count = Int(min(Int64(Self.bufferSize), remaining))
            guard let data = try handle.read(upToCount: count), !data.isEmpty else { break }
            hasher.update(data: data)
            remaining -= Int64(data.count)
        }
        return hasher
    }

    public func sha256HexOfFile(_ url: URL) throws -> String {
        let size = fileSize(url)
        let hasher = try seedSHA256FromPrefix(url, prefixBytes: size)
        return HashAndCipher.hexLower(Data(hasher.finalize()))
    }
}
