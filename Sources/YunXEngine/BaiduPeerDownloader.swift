// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (BaiduP2pDownloader.kt / DownloadManager.kt)

import Foundation
import YunXCore

final class BaiduPeerDownloader: Sendable {
    static let blockSize: Int64 = 1 << 20
    private let plan: BaiduP2PPlan
    private let settings: BaiduP2PSettings
    private let transport = BaiduPeerTransport()
    private let session: URLSession
    private let cookie: String
    private let cooldown = LockedBox<[String: Date]>([:])
    private let budget: GlobalInflightBudget
    private let limiter: SpeedLimiter

    init(plan: BaiduP2PPlan, settings: BaiduP2PSettings, cookie: String, client: HTTPClient,
         budget: GlobalInflightBudget, limiter: SpeedLimiter) {
        self.plan = plan
        self.settings = settings
        self.cookie = cookie
        self.budget = budget
        self.limiter = limiter
        let config = client.downloadSession.configuration
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = Double(max(60, settings.slowSeconds * 2))
        self.session = URLSession(configuration: config, delegate: transport, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    private func request(_ url: URL, body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(BaiduP2PPlan.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    func prepare() async throws -> [BaiduPeer] {
        guard settings.enabled, BaiduCookie.isComplete(cookie), Int64(plan.uid) != nil else { return [] }
        let id = HashAndCipher.md5Data(Data((plan.devuid + "|yunx-p2p-peer").utf8))
        let version = BaiduP2PPlan.sdkVersion
        let config = "https://pan.baidu.com/cms/config?method=query&clienttype=9&version=\(version)&uk=\(plan.uid)&open_p2p_upload=0"
        let form = HTTPClient.formEncodedBody([
            ("version", version), ("peerid", HashAndCipher.hexUpper(id)), ("uk", plan.uid),
            ("fgid", plan.fgid), ("cfg", "p2sp_time_sharing")
        ])
        guard let configURL = URL(string: config),
              let seedURL = URL(string: "http://nj.t.bcsp2p.baidu.com/seed?uk=\(plan.uid)") else { return [] }
        var off = request(configURL, body: Data(form.utf8))
        off.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        off.setValue(cookie, forHTTPHeaderField: "Cookie")
        let (_, response) = try await transport.fetch(off, session: session, limit: 64 * 1024)
        guard let json = try JSONSerialization.jsonObject(with: response) as? [String: Any],
              (json["error_code"] as? NSNumber)?.intValue == 0 || (json["error_code"] as? String) == "0" else {
            throw YunXError.network("未能确认百度 P2P 上传已关闭")
        }

        // Cookie 仅发送到上面的 HTTPS 设置接口和下方的 HTTPS CDN。
        let data = try BaiduPeerProtocol.query(plan: plan, peerID: id, timestamp: Int64(Date().timeIntervalSince1970),
                                              sequence: Int64.random(in: 0...0x7fffffff))
        let (_, packet) = try await transport.fetch(request(seedURL, body: data), session: session, limit: 2_097_152)
        return try BaiduPeerProtocol.peers(from: packet, fileSize: plan.fileSize)
    }

    private func read(_ range: Range<Int64>, peers: [BaiduPeer]) async throws -> Data {
        let now = Date()
        var tried = Set<String>()
        for peer in peers where peer.isPublic && peer.covers(range) {
            guard tried.count < 5 else { break }
            let address = peer.endpoint
            guard cooldown.withLock({ ($0[address] ?? .distantPast) <= now }), tried.insert(address).inserted,
                  let url = URL(string: "http://\(address)/pop/tpdata") else { continue }
            try Task.checkCancellation()
            do {
                let body = BaiduPeerProtocol.request(plan: plan, range: range)
                return try await fetchRange(request(url, body: body), range: range, peer: true)
            } catch {
                try Task.checkCancellation()
                cooldown.withLock { $0[address] = Date().addingTimeInterval(30) }
            }
        }
        for raw in plan.cdnURLs where BaiduP2PPlan.isCDN(raw) {
            try Task.checkCancellation()
            guard let url = URL(string: raw) else { continue }
            var cdn = request(url)
            cdn.setValue(cookie, forHTTPHeaderField: "Cookie")
            do { return try await fetchRange(cdn, range: range, peer: false) }
            catch { try Task.checkCancellation() }
        }
        throw YunXError.network("百度下载分片不可用，请重试或重新获取链接")
    }

    private func fetchRange(_ input: URLRequest, range: Range<Int64>, peer: Bool) async throws -> Data {
        var req = input
        req.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        req.timeoutInterval = peer ? Double(max(10, settings.slowSeconds)) : 45
        let (response, data) = try await transport.fetch(req, session: session, limit: range.count,
                                                          slowPolicy: peer ? settings : nil)
        guard data.count == range.count, let parsed = HttpRangePolicy.parse(response.value(forHTTPHeaderField: "Content-Range")),
              parsed.start == range.lowerBound, parsed.end == range.upperBound - 1,
              parsed.total == nil || parsed.total == plan.fileSize else { throw BaiduPeerProtocol.invalid }
        if !peer {
            if let md5 = response.value(forHTTPHeaderField: "Content-MD5"),
               Data(base64Encoded: md5) != HashAndCipher.md5Data(data) { throw BaiduPeerProtocol.invalid }
            return data
        }

        let plain: Data
        if let version = response.value(forHTTPHeaderField: "Keyversion") {
            guard let key = plan.keys.first(where: { $0.version == Int64(version) }) else { throw BaiduPeerProtocol.invalid }
            plain = try BaiduPeerProtocol.decode(data, key: key, offset: range.lowerBound)
        } else {
            plain = data
        }
        // 节点缺少校验信息时同样换源，不把未经校验的分片交给合并程序。
        guard let raw = response.value(forHTTPHeaderField: "Content-Crc")?.lowercased() else { throw BaiduPeerProtocol.invalid }
        let text = raw.hasPrefix("0x") ? String(raw.dropFirst(2)) : raw
        let radix = raw.hasPrefix("0x") || text.contains(where: { "abcdef".contains($0) }) ? 16 : 10
        guard let expected = UInt32(text, radix: radix),
              HashAndCipher.crc32(plain) == expected || HashAndCipher.crc32(data) == expected else {
            throw BaiduPeerProtocol.invalid
        }
        return plain
    }

    /// 一个文件由固定区间的 part 组成。切换节点、回退 CDN、修改并发和重启都沿用原区间。
    func download(directory: URL, workers: Int, cdnOnly: Bool,
                  progress: @escaping @Sendable (Int64, Int64, Int) -> Void) async throws -> [URL] {
        let total = plan.fileSize, block = Self.blockSize
        guard total > 0, total <= Int64.max / 64 else { throw BaiduPeerProtocol.invalid }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let marker = directory.appendingPathComponent("plan.txt")
        let signature = HashAndCipher.sha256Hex("\(plan.fgid)|\(total)|\(block)")
        let previous = (try? String(contentsOf: marker, encoding: .utf8))?.split(separator: ":") ?? []
        let concurrency = max(1, min(settings.workers, workers))
        let blockCount = (total + block - 1) / block
        let span: Int64
        if previous.count == 2, previous[0] == signature, let saved = Int64(previous[1]),
           saved > 0, saved <= total + block, saved % block == 0, (total - 1) / saved < 32 {
            span = saved
        } else {
            span = ((blockCount - 1) / Int64(concurrency) + 1) * block
            for file in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                where file.lastPathComponent.hasPrefix("part_") {
                try fileManager.removeItem(at: file)
            }
            try "\(signature):\(span)".write(to: marker, atomically: true, encoding: .utf8)
        }

        let spans = stride(from: Int64(0), to: total, by: Int(span)).map { $0..<min($0 + span, total) }
        let files = spans.indices.map { directory.appendingPathComponent("part_\($0)") }
        var resumed: Int64 = 0
        for (index, file) in files.enumerated() {
            if !fileManager.fileExists(atPath: file.path) { try Data().write(to: file) }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            let length = Int64(try handle.seekToEnd())
            let expected = Int64(spans[index].count)
            let valid = length == expected ? length : (length > expected ? 0 : length - length % block)
            if valid != length { try handle.truncate(atOffset: UInt64(valid)) }
            resumed += valid
        }
        let parallelism = min(concurrency, spans.count)
        progress(resumed, 0, parallelism)
        if resumed == total { return files }
        let peers: [BaiduPeer]
        do { peers = cdnOnly ? [] : try await prepare() }
        catch {
            try Task.checkCancellation()
            peers = []
        }
        if peers.isEmpty {
            DiagnosticLog.shared.info(.download, "百度下载使用 HTTPS CDN 补齐剩余分片")
        }
        let speed = SpeedRecorder(initialBytes: resumed)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for worker in 0..<parallelism {
                group.addTask { [self] in
                    for i in stride(from: worker, to: spans.count, by: parallelism) {
                        let handle = try FileHandle(forWritingTo: files[i])
                        defer { try? handle.close() }
                        let span = spans[i]
                        var offset = span.lowerBound + Int64(try handle.seekToEnd())
                        while offset < span.upperBound {
                            try Task.checkCancellation()
                            let range = offset..<min(offset + block, span.upperBound)
                            let bytes = try await budget.withPermit { try await self.read(range, peers: peers) }
                            try await limiter.throttle(bytes: Int64(bytes.count))
                            try handle.write(contentsOf: bytes)
                            offset = range.upperBound
                            let (done, emit, bps) = speed.record(delta: Int64(bytes.count))
                            if emit || done == total { progress(done, bps, parallelism) }
                        }
                        try handle.synchronize()
                    }
                }
            }
            try await group.waitForAll()
        }
        return files
    }
}
