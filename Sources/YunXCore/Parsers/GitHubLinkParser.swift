// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (GitHubLinkParser.kt)

import Foundation

public enum GitHubLinkParser {
    private static let trailingChars = CharacterSet(charactersIn: "。，,；;)]}\"'")

    private static let rawRegex = RegexHelp.compile(#"raw\.githubusercontent\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/[^/]+/(.+)"#, caseInsensitive: true)
    private static let releaseDownloadRegex = RegexHelp.compile(#"github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/releases/download/[^/]+/(.+)"#, caseInsensitive: true)
    private static let githubRawRegex = RegexHelp.compile(#"github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/raw/[^/]+/(.+)"#, caseInsensitive: true)
    private static let repoRegex = RegexHelp.compile(#"github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)(?:/(.*))?"#, caseInsensitive: true)
    private static let accountRegex = RegexHelp.compile(#"github\.com/([A-Za-z0-9_.-]+)/?(?:[?#]|$)"#, caseInsensitive: true)

    private static let specialPaths: Set<String> = [
        "features", "topics", "trending", "collections", "events", "sponsors",
        "about", "pricing", "login", "signup", "join", "marketplace", "explore",
        "notifications", "settings", "new", "orgs", "sites", "customer-stories",
        "team", "enterprise", "readme", "contact", "security", "resources"
    ]

    public static func parse(_ text: String) -> GitHubLink? {
        guard let url = RegexHelp.extractFirstURL(from: text, trailing: trailingChars) else {
            return nil
        }

        if let m = RegexHelp.firstMatch(rawRegex, in: url), let name = fileNameOf(m[3]) {
            return .directFile(url: url, fileName: name)
        }
        if let m = RegexHelp.firstMatch(releaseDownloadRegex, in: url), let name = fileNameOf(m[3]) {
            return .directFile(url: url, fileName: name)
        }
        if let m = RegexHelp.firstMatch(githubRawRegex, in: url), let name = fileNameOf(m[3]) {
            return .directFile(url: url, fileName: name)
        }
        if let m = RegexHelp.firstMatch(repoRegex, in: url) {
            let owner = m[1]
            if specialPaths.contains(owner.lowercased()) { return nil }
            let repo = m[2]
            let subRaw = m[3].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let subClean = subRaw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let subPath = subClean.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : subClean
            return .repository(owner: owner, repo: repo, subPath: subPath)
        }
        if let m = RegexHelp.firstMatch(accountRegex, in: url) {
            let owner = m[1]
            if specialPaths.contains(owner.lowercased()) { return nil }
            return .account(owner: owner)
        }
        return nil
    }

    private static func fileNameOf(_ path: String) -> String? {
        let noQuery = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? path
        let clean = noQuery.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? noQuery
        let name = clean.split(separator: "/").last.map(String.init) ?? ""
        return name.isEmpty ? nil : name
    }
}
