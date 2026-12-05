// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (DownloadFileNames.kt)

import Foundation

public enum DownloadFileNames {
    private static let textExtensions: Set<String> = [
        "md", "markdown", "txt", "text", "json", "jsonl", "log", "ini", "cfg", "conf", "properties",
        "csv", "tsv", "yml", "yaml", "xml", "html", "htm", "css", "scss", "less",
        "js", "mjs", "cjs", "ts", "jsx", "tsx", "vue",
        "kt", "kts", "java", "py", "rb", "php", "go", "rs", "c", "h", "cc", "cpp", "hpp", "cs",
        "sh", "bash", "zsh", "bat", "ps1", "sql", "toml", "gradle", "pro", "gitignore", "lock"
    ]

    private static let redundantTxtRegex = RegexHelp.compile(#"^(.+)\.([A-Za-z][A-Za-z0-9]{0,7})\.txt$"#, caseInsensitive: true)
    private static let conflictSuffixRegex = RegexHelp.compile(#"^(.+?)[\s\u3000]*[（(](\d{1,3})[)）]$"#)

    public static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return raw }
        let step1 = stripRedundantTxt(trimmed)
        let step2 = restoreConflictSuffix(step1)
        return step2.isEmpty ? trimmed : step2
    }

    private static func stripRedundantTxt(_ name: String) -> String {
        guard let m = RegexHelp.firstMatch(redundantTxtRegex, in: name) else { return name }
        let stem = m[1]
        let innerExt = m[2]
        guard textExtensions.contains(innerExt.lowercased()) else { return name }
        return "\(stem).\(innerExt)"
    }

    private static func restoreConflictSuffix(_ name: String) -> String {
        guard let m = RegexHelp.firstMatch(conflictSuffixRegex, in: name) else { return name }
        let base = m[1].replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
        let index = m[2]
        guard let dot = base.lastIndex(of: "."), dot != base.startIndex else { return name }
        let next = base.index(after: dot)
        guard next < base.endIndex else { return name }
        let stem = String(base[..<dot])
        let ext = String(base[next...])
        if stem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return name }
        if ext.contains(where: { $0.isWhitespace || $0 == "(" || $0 == "（" }) { return name }
        return "\(stem) (\(index)).\(ext)"
    }
}
