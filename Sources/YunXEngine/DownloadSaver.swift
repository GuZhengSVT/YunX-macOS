// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (DownloadSaver.kt)

import Foundation
import YunXCore

public struct DownloadDestination: Sendable {
    public let finalURL: URL
    public let stagingURL: URL

    public init(finalURL: URL, stagingURL: URL) {
        self.finalURL = finalURL
        self.stagingURL = stagingURL
    }

    public func commit() throws {
        let dir = finalURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: finalURL.path) {
            try FileManager.default.removeItem(at: finalURL)
        }
        try FileManager.default.moveItem(at: stagingURL, to: finalURL)
    }

    public func abort() {
        try? FileManager.default.removeItem(at: stagingURL)
    }
}

/// 原子文件落盘、重名避让与目录/单文件清理
public enum DownloadSaver {
    private static let pendingPrefix = ".yunxpart_"
    private static let staleAgeSeconds: TimeInterval = 3600

    public static func prepareDestination(baseDir: URL, relativeFileName: String) throws -> DownloadDestination {
        let safe = DownloadPathPolicy.sanitize(relativeFileName, fallbackName: "download")
            ?? SafeRelativePath(fileName: "download", relativeDirectory: "")
        let targetDir: URL
        if safe.relativeDirectory.isEmpty {
            targetDir = baseDir
        } else {
            targetDir = baseDir.appendingPathComponent(safe.relativeDirectory, isDirectory: true)
        }
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let finalURL = pickConflictFreeURL(in: targetDir, fileName: safe.fileName)
        let stagingName = "\(pendingPrefix)\(UUID().uuidString)_\(safe.fileName)"
        let stagingURL = targetDir.appendingPathComponent(stagingName)
        return DownloadDestination(finalURL: finalURL, stagingURL: stagingURL)
    }

    public static func pickConflictFreeURL(in directory: URL, fileName: String) -> URL {
        let candidates = nameCandidates(fileName: fileName)
        for name in candidates {
            let candidate = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        let ext = (fileName as NSString).pathExtension
        let stem = (fileName as NSString).deletingPathExtension
        let suffix = UUID().uuidString.prefix(6)
        let fallbackName = ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)"
        return directory.appendingPathComponent(fallbackName)
    }

    public static func nameCandidates(fileName: String) -> [String] {
        let ext = (fileName as NSString).pathExtension
        let stem = (fileName as NSString).deletingPathExtension
        let ts = String(Int64(Date().timeIntervalSince1970))
        if ext.isEmpty {
            return [
                fileName,
                "\(stem)_\(ts)",
                "\(stem)_\(ts)_2",
                "\(stem)_\(ts)_3"
            ]
        }
        return [
            fileName,
            "\(stem)_\(ts).\(ext)",
            "\(stem)_\(ts)_2.\(ext)",
            "\(stem)_\(ts)_3.\(ext)"
        ]
    }

    /// 删除已落盘文件或磁力多文件目录（递归删除）
    public static func deleteSavedItem(atPath path: String) {
        let clean = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let url = URL(fileURLWithPath: clean)
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// 启动时清扫超过 1 小时的 `.yunxpart_` 残留暂存文件
    public static func purgeStalePendingFiles(in baseDir: URL) {
        guard let enumerator = FileManager.default.enumerator(
            at: baseDir,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-staleAgeSeconds)
        for case let fileURL as URL in enumerator {
            if fileURL.lastPathComponent.hasPrefix(pendingPrefix),
               let vals = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]),
               let mod = vals.contentModificationDate,
               mod < cutoff {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }
}
