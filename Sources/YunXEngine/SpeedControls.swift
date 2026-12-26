// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (DownloadManager.kt §5.1.1 / SpeedLimiter / SpeedRecorder)

import Foundation
import YunXCore

/// 进程级在飞分片信号量：所有任务、主分片池、弹性区与补片重试共用同一预算
public final class GlobalInflightBudget: @unchecked Sendable {
    public let capacity: Int
    private struct State {
        var available: Int
        var waiters: [CheckedContinuation<Void, Error>] = []
    }
    private let state: LockedBox<State>

    public init(capacity: Int = 64) {
        let clamped = min(max(capacity, 8), 512)
        self.capacity = clamped
        self.state = LockedBox(State(available: clamped))
    }

    public func acquire() async throws {
        try Task.checkCancellation()
        let acquiredImmediately = state.withLock { st -> Bool in
            if st.available > 0 {
                st.available -= 1
                return true
            }
            return false
        }
        if acquiredImmediately { return }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let resumeNow = state.withLock { st -> Bool in
                if st.available > 0 {
                    st.available -= 1
                    return true
                }
                st.waiters.append(cont)
                return false
            }
            if resumeNow {
                cont.resume()
            }
        }
        if Task.isCancelled {
            release()
            throw CancellationError()
        }
    }

    public func release() {
        let next = state.withLock { st -> CheckedContinuation<Void, Error>? in
            if !st.waiters.isEmpty {
                return st.waiters.removeFirst()
            }
            st.available = min(capacity, st.available + 1)
            return nil
        }
        next?.resume()
    }

    public func withPermit<T>(_ body: () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await body()
    }
}

/// 令牌桶全局限速器（limitBps <= 0 关闭；单次阻塞上限 200ms 避免取消迟钝）
public final class SpeedLimiter: @unchecked Sendable {
    private struct State {
        var tokens: Double = 0
        var lastRefillTime: TimeInterval = Date().timeIntervalSinceReferenceDate
    }
    private let state = LockedBox(State())
    private let limitProvider: @Sendable () -> Int64

    public init(limitProvider: @escaping @Sendable () -> Int64) {
        self.limitProvider = limitProvider
    }

    public func throttle(bytes: Int64) async throws {
        var remaining = Double(bytes)
        while remaining > 0 {
            try Task.checkCancellation()
            let limit = limitProvider()
            guard limit > 0 else { return }

            let waitNs: UInt64? = state.withLock { st in
                let now = Date().timeIntervalSinceReferenceDate
                let elapsed = max(0, now - st.lastRefillTime)
                st.lastRefillTime = now
                st.tokens = min(Double(limit), st.tokens + elapsed * Double(limit))
                // 单次写入可以超过一秒的配额，分次消费，避免等待一个永远装不满的令牌桶。
                let used = min(remaining, st.tokens)
                st.tokens -= used
                remaining -= used
                if remaining == 0 { return nil }
                let waitSec = min(max(remaining / Double(limit), 0.001), 0.2)
                return UInt64(waitSec * 1_000_000_000)
            }
            guard let waitNs else { return }
            try await Task.sleep(nanoseconds: waitNs)
        }
    }
}

/// 5 秒滑动窗口速度采样器（250ms 节流刷新）
public final class SpeedRecorder: @unchecked Sendable {
    private static let windowSec: TimeInterval = 5.0
    private static let emitIntervalSec: TimeInterval = 0.25

    private struct State {
        var samples: [(time: TimeInterval, totalBytes: Int64)]
        var cumulativeBytes: Int64
        var lastEmitTime: TimeInterval = 0
        var cachedSpeedBps: Int64 = 0
    }
    private let state: LockedBox<State>

    public init(initialBytes: Int64 = 0) {
        let now = Date().timeIntervalSinceReferenceDate
        self.state = LockedBox(State(samples: [(now, initialBytes)], cumulativeBytes: initialBytes))
    }

    public func record(delta: Int64) -> (totalBytes: Int64, shouldEmit: Bool, speedBps: Int64) {
        state.withLock { st in
            st.cumulativeBytes += delta
            let now = Date().timeIntervalSinceReferenceDate
            st.samples.append((now, st.cumulativeBytes))
            let cutoff = now - Self.windowSec
            while st.samples.count > 2, let first = st.samples.first, first.time < cutoff {
                st.samples.removeFirst()
            }
            if now - st.lastEmitTime >= Self.emitIntervalSec {
                st.lastEmitTime = now
                if let oldest = st.samples.first, now > oldest.time {
                    let dt = now - oldest.time
                    let db = max(0, st.cumulativeBytes - oldest.totalBytes)
                    st.cachedSpeedBps = Int64(Double(db) / dt)
                }
                return (st.cumulativeBytes, true, st.cachedSpeedBps)
            }
            return (st.cumulativeBytes, false, st.cachedSpeedBps)
        }
    }

    public func currentSpeedBps() -> Int64 {
        state.withLock { st in
            let now = Date().timeIntervalSinceReferenceDate
            let cutoff = now - Self.windowSec
            while st.samples.count > 2, let first = st.samples.first, first.time < cutoff {
                st.samples.removeFirst()
            }
            if let oldest = st.samples.first, now > oldest.time {
                let dt = now - oldest.time
                let db = max(0, st.cumulativeBytes - oldest.totalBytes)
                st.cachedSpeedBps = Int64(Double(db) / dt)
            }
            return st.cachedSpeedBps
        }
    }
}
