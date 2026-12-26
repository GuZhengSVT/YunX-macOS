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

    @discardableResult
    public func commit() throws -> URL {
        let dir = finalURL.deletingLastPathComponent()
        var target = finalURL
        // 同名任务可能同时选中一个空闲路径。排他重命名避免覆盖已经完成的文件。
        for _ in 0..<16 {
            if renamex_np(stagingURL.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            let code = errno
            guard code == EEXIST else {
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            target = DownloadSaver.pickConflictFreeURL(in: dir, fileName: finalURL.lastPathComponent)
        }
        throw CocoaError(.fileWriteFileExists)
    }

    public func commitPair(video: URL) throws -> (image: URL, video: URL) {
        let folder = finalURL.deletingLastPathComponent()
        for candidate in DownloadSaver.nameCandidates(fileName: finalURL.lastPathComponent) {
            let image = folder.appendingPathComponent(candidate)
            let movie = image.deletingPathExtension().appendingPathExtension("mp4")
            if FileManager.default.fileExists(atPath: movie.path) { continue }
            if renamex_np(stagingURL.path, image.path, UInt32(RENAME_EXCL)) != 0 {
                if errno == EEXIST { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if renamex_np(video.path, movie.path, UInt32(RENAME_EXCL)) == 0 { return (image, movie) }
            let code = errno
            try FileManager.default.removeItem(at: image)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        throw CocoaError(.fileWriteFileExists)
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
        guard let safe = DownloadPathPolicy.sanitize(relativeFileName) else {
            throw YunXError.invalidArgument("下载路径无效")
        }
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        var targetDir = baseDir.resolvingSymlinksInPath()
        for segment in safe.relativeDirectory.split(separator: "/") {
            targetDir = targetDir.appendingPathComponent(String(segment), isDirectory: true).resolvingSymlinksInPath()
            guard DownloadPathPolicy.isContained(base: baseDir, candidate: targetDir) else {
                throw YunXError.invalidArgument("目标目录超出下载目录")
            }
            try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        }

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
