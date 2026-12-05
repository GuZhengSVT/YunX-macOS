// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (PreviewLauncher.kt / CloudPreview.kt)

import Foundation

public enum PreviewKind: String, Sendable {
    case image
    case video
    case audio
    case text
}

public enum PreviewTypes {
    public static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "bmp", "heic", "heif", "avif"]
    public static let videoExtensions: Set<String> = ["mp4", "mkv", "mov", "avi", "flv", "webm", "ts", "m4v", "m3u8", "rmvb", "wmv", "3gp"]
    public static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "flac", "wav", "ogg", "opus", "wma", "ape"]
    public static let textExtensions: Set<String> = [
        "txt", "text", "log", "md", "markdown", "json", "xml", "csv", "tsv",
        "ini", "conf", "cfg", "yml", "yaml", "properties", "toml",
        "srt", "ass", "vtt", "html", "htm", "css", "js", "kt", "java", "py", "sh", "bat", "sql", "gradle", "pro"
    ]

    public static func kind(of fileName: String) -> PreviewKind? {
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard !ext.isEmpty else { return nil }
        if imageExtensions.contains(ext) { return .image }
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        if textExtensions.contains(ext) { return .text }
        return nil
    }

    public static func isMarkdown(_ fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return ext == "md" || ext == "markdown"
    }
}

public enum FormattingHelpers {
    public static func formatBytes(_ bytes: Int64) -> String {
        guard bytes >= 0 else { return "--" }
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var idx = 0
        while value >= 1024 && idx < units.count - 1 {
            value /= 1024
            idx += 1
        }
        if idx == 0 {
            return "\(bytes) B"
        }
        return String(format: "%.1f %@", value, units[idx])
    }

    public static func formatSpeed(_ bps: Int64) -> String {
        guard bps > 0 else { return "" }
        return "\(formatBytes(bps))/s"
    }

    public static func formatDuration(millis: Int64) -> String {
        guard millis > 0 else { return "" }
        let totalSec = millis / 1000
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        let s = totalSec % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }
}
