// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (HlsDownloader.kt)

import Foundation
import YunXCore

/// 安全 HLS 下载器（HTTPS-only + 手动重定向校验 + 跨源脱敏敏感头 + 尺寸与分片硬上限）
public final class HlsDownloader: Sendable {
    public static let maxRedirects = 5
    public static let maxPlaylistBytes = 1 * 1024 * 1024        // 1 MiB
    public static let maxSegments = 20_000
    public static let maxSegmentBytes: Int64 = 512 * 1024 * 1024 // 512 MiB
    public static let maxTotalBytes: Int64 = 100 * 1024 * 1024 * 1024 // 100 GiB
    public static let bufferSize = 64 * 1024

    private let httpClient: HTTPClient
    private let speedLimiter: SpeedLimiter?

    public init(httpClient: HTTPClient = .shared, speedLimiter: SpeedLimiter? = nil) {
        self.httpClient = httpClient
        self.speedLimiter = speedLimiter
    }

    public func download(
        urlString: String,
        headers: [String: String],
        destinationURL: URL,
        onProgress: @Sendable (Int64, Int64) -> Void
    ) async throws -> Int64 {
        let credentialOrigin = try HlsRequestPolicy.initialURL(urlString)
        var (mediaPlaylistURL, playlistText) = try await fetchPlaylist(
            url: credentialOrigin,
            credentialOrigin: credentialOrigin,
            headers: headers
        )

        if let variant = firstVariantURL(in: playlistText, base: mediaPlaylistURL) {
            let resolvedVariant = try HlsRequestPolicy.resolve(base: mediaPlaylistURL, candidate: variant)
            (mediaPlaylistURL, playlistText) = try await fetchPlaylist(
                url: resolvedVariant,
                credentialOrigin: credentialOrigin,
                headers: headers
            )
        }

        let lines = playlistText.components(separatedBy: .newlines).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        for line in lines {
            if line.hasPrefix("#EXT-X-KEY") {
                throw YunXError.unsupported("暂不支持加密 HLS（#EXT-X-KEY）")
            }
            if line.hasPrefix("#EXT-X-BYTERANGE") {
                throw YunXError.unsupported("暂不支持 #EXT-X-BYTERANGE 分片清单")
            }
        }

        var mapURL: URL?
        for line in lines where line.hasPrefix("#EXT-X-MAP") {
            if let uriStr = extractMapURI(line) {
                mapURL = try HlsRequestPolicy.resolve(base: mediaPlaylistURL, candidate: uriStr)
                break
            }
        }

        var segmentURLs = [URL]()
        for line in lines {
            if line.isEmpty || line.hasPrefix("#") { continue }
            let seg = try HlsRequestPolicy.resolve(base: mediaPlaylistURL, candidate: line)
            segmentURLs.append(seg)
            if segmentURLs.count > Self.maxSegments {
                throw YunXError.invalidArgument("HLS 分片数超过上限 (\(Self.maxSegments))")
            }
        }

        guard !segmentURLs.isEmpty else {
            throw YunXError.server(code: "HLS", message: "HLS 播放列表里没有分片")
        }

        let dir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destinationURL)
        var succeeded = false
        defer {
            try? outHandle.close()
            if !succeeded {
                try? FileManager.default.removeItem(at: destinationURL)
            }
        }

        var totalWritten: Int64 = 0
        var queue = [URL]()
        if let mapURL { queue.append(mapURL) }
        queue.append(contentsOf: segmentURLs)

        let totalSegments = Int64(queue.count)
        for (idx, segURL) in queue.enumerated() {
            try Task.checkCancellation()
            let segBytes = try await downloadSegment(
                url: segURL,
                credentialOrigin: credentialOrigin,
                headers: headers,
                outputHandle: outHandle,
                currentTotal: totalWritten
            )
            guard segBytes > 0 else {
                throw YunXError.server(code: "HLS", message: "HLS 分片为空")
            }
            totalWritten += segBytes
            onProgress(Int64(idx + 1), totalSegments)
        }

        try outHandle.synchronize()
        succeeded = true
        return totalWritten
    }

    private func fetchPlaylist(
        url: URL,
        credentialOrigin: URL,
        headers: [String: String]
    ) async throws -> (URL, String) {
        let resp = try await fetchFollowingRedirects(
            url: url,
            credentialOrigin: credentialOrigin,
            headers: headers,
            maxBytes: Int64(Self.maxPlaylistBytes)
        )
        guard let text = String(data: resp.data, encoding: .utf8) ?? String(data: resp.data, encoding: .isoLatin1) else {
            throw YunXError.server(code: "HLS", message: "HLS 播放列表解码失败")
        }
        return (resp.finalURL, text)
    }

    private func downloadSegment(
        url: URL,
        credentialOrigin: URL,
        headers: [String: String],
        outputHandle: FileHandle,
        currentTotal: Int64
    ) async throws -> Int64 {
        let resp = try await fetchFollowingRedirects(
            url: url,
            credentialOrigin: credentialOrigin,
            headers: headers,
            maxBytes: Self.maxSegmentBytes
        )
        let (sum, overflow) = currentTotal.addingReportingOverflow(Int64(resp.data.count))
        if overflow || sum > Self.maxTotalBytes {
            throw YunXError.invalidArgument("HLS 下载总大小超出上限")
        }
        if let speedLimiter {
            try await speedLimiter.throttle(bytes: Int64(resp.data.count))
        }
        try outputHandle.write(contentsOf: resp.data)
        return Int64(resp.data.count)
    }

    private func fetchFollowingRedirects(
        url: URL,
        credentialOrigin: URL,
        headers: [String: String],
        maxBytes: Int64
    ) async throws -> HTTPResponse {
        var current = url
        for _ in 0...Self.maxRedirects {
            try Task.checkCancellation()
            let reqHeaders = HlsRequestPolicy.headers(
                for: current,
                credentialOrigin: credentialOrigin,
                headers: headers
            )
            let resp = try await httpClient.get(current, headers: reqHeaders, allowRedirects: false)
            if (300...399).contains(resp.statusCode) {
                let location = resp.header("Location")
                guard !location.isEmpty else {
                    throw YunXError.server(code: "HLS", message: "HLS 重定向缺少 Location")
                }
                current = try HlsRequestPolicy.resolve(base: current, candidate: location)
                continue
            }
            guard resp.isSuccessful else {
                throw YunXError.server(code: "HTTP \(resp.statusCode)", message: "HLS 请求失败 (HTTP \(resp.statusCode))")
            }
            if Int64(resp.data.count) > maxBytes {
                throw YunXError.invalidArgument("HLS 资源体超过上限")
            }
            return resp
        }
        throw YunXError.network("HLS 重定向次数超过上限 (\(Self.maxRedirects))")
    }

    private func firstVariantURL(in playlist: String, base: URL) -> String? {
        let lines = playlist.components(separatedBy: .newlines).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var expectVariant = false
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                expectVariant = true
                continue
            }
            if expectVariant {
                if line.isEmpty || line.hasPrefix("#") { continue }
                return line
            }
        }
        return nil
    }

    private func extractMapURI(_ line: String) -> String? {
        let pattern = #"URI="([^"]+)""#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: line) else {
            return nil
        }
        return String(line[range])
    }
}
