// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (DownloadManager.kt §5.1 / §5.2)

import Foundation

public struct ChunkPlan: Equatable, Sendable {
    public let chunkCount: Int
    public let chunkSize: Int64
    public let mainPoolCount: Int
    public let elasticStart: Int64
    public let totalSize: Int64

    public var signature: String {
        "chunks=\(chunkCount) total=\(totalSize) main=\(mainPoolCount)"
    }

    public func mainPoolRange(index: Int) -> (start: Int64, end: Int64)? {
        guard index >= 0 && index < mainPoolCount else { return nil }
        let start = Int64(index) * chunkSize
        guard start < totalSize else { return nil }
        let end = min(start + chunkSize, totalSize) - 1
        return (start, end)
    }

    public static func plan(totalSize: Int64, threads: Int) -> ChunkPlan {
        guard totalSize > 0 else {
            return ChunkPlan(chunkCount: 1, chunkSize: 0, mainPoolCount: 1, elasticStart: 0, totalSize: 0)
        }
        let minChunkBytes: Int64 = 256 * 1024 // 256 KiB
        let bySize: Int
        if totalSize < 5 * 1024 * 1024 {
            bySize = 1
        } else if totalSize < 50 * 1024 * 1024 {
            bySize = 8
        } else if totalSize < 500 * 1024 * 1024 {
            bySize = 32
        } else {
            bySize = 64
        }
        let want = max(bySize, max(1, threads) * 8)
        let maxByChunk = Int(max(1, totalSize / minChunkBytes))
        let chunkCount = min(want, max(1, min(maxByChunk, 512)))
        let chunkSize = (totalSize + Int64(chunkCount) - 1) / Int64(chunkCount)
        let mainPoolCount = min(max(Int(floor(Double(chunkCount) * 0.7)), 1), chunkCount)
        let elasticStart = min(Int64(mainPoolCount) * chunkSize, totalSize)
        return ChunkPlan(
            chunkCount: chunkCount,
            chunkSize: chunkSize,
            mainPoolCount: mainPoolCount,
            elasticStart: elasticStart,
            totalSize: totalSize
        )
    }
}

/// 弹性区顺序分配器（30% 弹性字节区间，按当前单线速度估算 5 秒一块，尾段自动收缩）
public final class ElasticAllocator: @unchecked Sendable {
    public static let minElasticBlock: Int64 = 256 * 1024
    public static let maxElasticBlock: Int64 = 4 * 1024 * 1024
    public static let minTailBlock: Int64 = 64 * 1024
    public static let targetSeconds: Int64 = 5

    private let lock = NSLock()
    private var nextStart: Int64
    private let totalSize: Int64
    private let defaultChunkSize: Int64
    private let workers: Int
    private let speedProvider: @Sendable () -> Int64

    public init(
        elasticStart: Int64,
        totalSize: Int64,
        defaultChunkSize: Int64,
        workers: Int,
        speedProvider: @escaping @Sendable () -> Int64
    ) {
        self.nextStart = elasticStart
        self.totalSize = totalSize
        self.defaultChunkSize = defaultChunkSize
        self.workers = max(1, workers)
        self.speedProvider = speedProvider
    }

    public func skipTo(_ offset: Int64) {
        lock.lock()
        if offset > nextStart {
            nextStart = min(offset, totalSize)
        }
        lock.unlock()
    }

    public func nextSegment() -> (start: Int64, end: Int64)? {
        lock.lock()
        defer { lock.unlock() }
        guard nextStart < totalSize else { return nil }

        let recentSpeed = speedProvider()
        let perWorker = recentSpeed / Int64(workers)
        let base: Int64
        if perWorker <= 0 {
            base = min(max(defaultChunkSize, Self.minElasticBlock), Self.maxElasticBlock)
        } else {
            base = min(max(perWorker * Self.targetSeconds, Self.minElasticBlock), Self.maxElasticBlock)
        }
        let remaining = totalSize - nextStart
        let block: Int64
        if remaining <= Int64(workers) * base {
            block = min(max(remaining / Int64(workers), Self.minTailBlock), base)
        } else {
            block = base
        }
        let start = nextStart
        let end = min(start + block - 1, totalSize - 1)
        nextStart = end + 1
        return (start, end)
    }

    /// 解析 `seg_<start>_<end>.part` 文件名（修复上游按 `_` 分割解析断点字节的 bug）
    public static func parseSegmentName(_ fileName: String) -> (start: Int64, end: Int64)? {
        guard fileName.hasPrefix("seg_"), fileName.hasSuffix(".part") else { return nil }
        let inner = fileName.dropFirst(4).dropLast(5)
        let parts = inner.split(separator: "_", maxSplits: 1)
        guard parts.count == 2,
              let start = Int64(parts[0]),
              let end = Int64(parts[1]),
              end >= start else {
            return nil
        }
        return (start, end)
    }
}
