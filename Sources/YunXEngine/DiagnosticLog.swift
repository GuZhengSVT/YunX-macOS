// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import Foundation
import YunXCore

public enum LogCategory: String, CaseIterable, Sendable {
    case network = "NETWORK"
    case download = "DOWNLOAD"
    case upload = "UPLOAD"
    case crypto = "CRYPTO"
    case webview = "WEBVIEW"
    case operation = "OPERATION"
    case engine = "ENGINE"
}

public struct DiagnosticEntry: Identifiable, Sendable {
    public let id: UUID = UUID()
    public let timestamp: Date
    public let level: String
    public let category: LogCategory
    public let message: String
}

/// 统一脱敏日志环形缓冲（诊断模式可导出）
public final class DiagnosticLog: @unchecked Sendable {
    public static let shared = DiagnosticLog()

    private let lock = NSLock()
    private var entries: [DiagnosticEntry] = []
    private let maxEntries = 2000
    private var lastDownloadLogSecond: Int64 = 0
    private var downloadLogsInSecond: Int = 0

    public var isDiagnosticEnabled: Bool = false

    public init() {}

    public func info(_ category: LogCategory, _ message: String) {
        record(level: "INFO", category: category, message: message, force: false)
    }

    public func warn(_ category: LogCategory, _ message: String) {
        record(level: "WARN", category: category, message: message, force: true)
    }

    public func error(_ category: LogCategory, _ message: String) {
        record(level: "ERROR", category: category, message: message, force: true)
    }

    public func throttledDownload(_ message: String) {
        guard isDiagnosticEnabled else { return }
        let sec = Int64(Date().timeIntervalSince1970)
        lock.lock()
        if sec != lastDownloadLogSecond {
            lastDownloadLogSecond = sec
            downloadLogsInSecond = 0
        }
        downloadLogsInSecond += 1
        let allow = downloadLogsInSecond <= 20
        lock.unlock()
        if allow {
            record(level: "DEBUG", category: .download, message: message, force: false)
        }
    }

    private func record(level: String, category: LogCategory, message: String, force: Bool) {
        guard force || isDiagnosticEnabled else { return }
        let redacted = LogRedactor.line(message)
        lock.lock()
        if entries.count >= maxEntries {
            entries.removeFirst(entries.count - maxEntries + 1)
        }
        entries.append(DiagnosticEntry(timestamp: Date(), level: level, category: category, message: redacted))
        lock.unlock()
    }

    public func snapshot() -> [DiagnosticEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func exportText() -> String {
        let fmt = ISO8601DateFormatter()
        return snapshot().map { e in
            "[\(fmt.string(from: e.timestamp))] [\(e.level)] [\(e.category.rawValue)] \(e.message)"
        }.joined(separator: "\n")
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}
