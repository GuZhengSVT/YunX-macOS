// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (DownloadPathPolicy.kt)

import Foundation

public struct SafeRelativePath: Equatable, Sendable {
    public let fileName: String
    public let relativeDirectory: String

    public init(fileName: String, relativeDirectory: String = "") {
        self.fileName = fileName
        self.relativeDirectory = relativeDirectory
    }
}

public enum DownloadPathPolicy {
    public static func sanitize(_ relativePath: String, fallbackName: String = "download") -> SafeRelativePath? {
        let normalized = relativePath.replacingOccurrences(of: "\\", with: "/")
        if normalized.hasPrefix("/") { return nil }
        let trailingSlash = normalized.hasSuffix("/")
        let rawSegments = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for raw in rawSegments {
            let seg = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if seg == "." || seg == ".." {
                return nil
            }
        }
        let cleanSegments = rawSegments.map { sanitizeName($0) }.filter { !$0.isEmpty }
        if cleanSegments.isEmpty {
            let safeFallback = sanitizeName(fallbackName)
            return SafeRelativePath(fileName: safeFallback.isEmpty ? "download" : safeFallback, relativeDirectory: "")
        }
        if trailingSlash {
            let safeFallback = sanitizeName(fallbackName)
            return SafeRelativePath(
                fileName: safeFallback.isEmpty ? "download" : safeFallback,
                relativeDirectory: cleanSegments.joined(separator: "/")
            )
        }
        let file = cleanSegments.last!
        let dir = cleanSegments.dropLast().joined(separator: "/")
        return SafeRelativePath(fileName: file, relativeDirectory: dir)
    }

    public static func sanitizeName(_ name: String) -> String {
        let replaced = name.replacingOccurrences(
            of: #"[\\/:*?"<>|\x00-\x1f]"#,
            with: "_",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        if replaced == "." || replaced == ".." { return "" }
        guard replaced.count > 120 else { return replaced }
        if let dot = replaced.lastIndex(of: "."), dot != replaced.startIndex {
            let base = String(replaced[..<dot])
            let ext = String(replaced[replaced.index(after: dot)...])
            if !ext.isEmpty {
                return "\(String(base.prefix(100))).\(String(ext.prefix(10)))"
            }
        }
        return String(replaced.prefix(120))
    }

    public static func isContained(base: URL, candidate: URL) -> Bool {
        let baseStd = base.standardizedFileURL.resolvingSymlinksInPath().path
        let candStd = candidate.standardizedFileURL.resolvingSymlinksInPath().path
        if candStd == baseStd { return false }
        let prefix = baseStd.hasSuffix("/") ? baseStd : baseStd + "/"
        return candStd.hasPrefix(prefix)
    }

    public static func cloudNameError(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "名称不能为空" }
        if trimmed == "." || trimmed == ".." { return "名称不能为 . 或 .." }
        if trimmed.count > 255 { return "名称不能超过 255 个字符" }
        if trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0 == "/" || $0 == "\\" }) {
            return "名称不能包含路径分隔符或控制字符"
        }
        return nil
    }
}
