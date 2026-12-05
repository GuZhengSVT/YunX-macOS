// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (UpdateChecker.kt)

import Foundation
import YunXCore
import YunXEngine

public struct AppUpdateRelease: Identifiable, Equatable, Sendable {
    public var id: String { tagName }
    public let tagName: String
    public let version: String
    public let title: String
    public let notes: String
    public let htmlUrl: String
    public let dmgAssetUrl: String
    public let isPrerelease: Bool
    public let publishedAt: String

    public init(
        tagName: String,
        version: String,
        title: String,
        notes: String,
        htmlUrl: String,
        dmgAssetUrl: String,
        isPrerelease: Bool,
        publishedAt: String
    ) {
        self.tagName = tagName
        self.version = version
        self.title = title
        self.notes = notes
        self.htmlUrl = htmlUrl
        self.dmgAssetUrl = dmgAssetUrl
        self.isPrerelease = isPrerelease
        self.publishedAt = publishedAt
    }
}

/// 应用版本更新检查器（基于 GitHub Releases）
public final class UpdateChecker: Sendable {
    public static let defaultRepoSlug = "GuZhengSVT/YunX-macOS"
    public static let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0"

    private let httpClient: HTTPClient
    private let settings: SettingsStore
    private let repoSlug: String

    public init(
        httpClient: HTTPClient = .shared,
        settings: SettingsStore,
        repoSlug: String = UpdateChecker.defaultRepoSlug
    ) {
        self.httpClient = httpClient
        self.settings = settings
        self.repoSlug = repoSlug
    }

    public func checkForUpdates(currentVersion: String = UpdateChecker.currentVersion) async throws -> AppUpdateRelease? {
        guard let url = URL(string: "https://api.github.com/repos/\(repoSlug)/releases?per_page=20") else {
            return nil
        }
        let resp = try await httpClient.get(url, headers: [
            "User-Agent": "YunX-macOS",
            "Accept": "application/vnd.github+json"
        ])
        guard resp.isSuccessful else {
            throw YunXError.server(code: "HTTP_\(resp.statusCode)", message: "检查更新失败 (HTTP \(resp.statusCode))")
        }
        let releases = try resp.jsonArray().compactMap { $0 as? [String: Any] }
        let includePrerelease = settings.acceptPrereleaseUpdate

        var best: AppUpdateRelease?
        for rel in releases {
            if PlatformHelpers.jsonBool(rel["draft"]) { continue }
            let isPre = PlatformHelpers.jsonBool(rel["prerelease"])
            if isPre && !includePrerelease { continue }

            let tagName = PlatformHelpers.jsonString(rel["tag_name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tagName.isEmpty else { continue }
            let normalized = Self.stripLeadingV(tagName)
            guard Self.compareSemVer(normalized, currentVersion) > 0 else { continue }

            let assets = rel["assets"] as? [[String: Any]] ?? []
            let dmgUrl = assets
                .first(where: { PlatformHelpers.jsonString($0["name"]).lowercased().hasSuffix(".dmg") })
                .map { PlatformHelpers.jsonString($0["browser_download_url"]) } ?? ""

            let candidate = AppUpdateRelease(
                tagName: tagName,
                version: normalized,
                title: PlatformHelpers.jsonString(rel["name"]).isEmpty ? tagName : PlatformHelpers.jsonString(rel["name"]),
                notes: PlatformHelpers.jsonString(rel["body"]),
                htmlUrl: PlatformHelpers.jsonString(rel["html_url"]),
                dmgAssetUrl: dmgUrl,
                isPrerelease: isPre,
                publishedAt: PlatformHelpers.jsonString(rel["published_at"])
            )

            if let existing = best {
                if Self.compareSemVer(candidate.version, existing.version) > 0 {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }
        return best
    }

    public static func stripLeadingV(_ version: String) -> String {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("v") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    public static func compareSemVer(_ lhsRaw: String, _ rhsRaw: String) -> Int {
        let (lhsNums, lhsPre) = splitVersion(lhsRaw)
        let (rhsNums, rhsPre) = splitVersion(rhsRaw)

        let count = max(lhsNums.count, rhsNums.count)
        for i in 0..<count {
            let l = i < lhsNums.count ? lhsNums[i] : 0
            let r = i < rhsNums.count ? rhsNums[i] : 0
            if l != r { return l < r ? -1 : 1 }
        }

        switch (lhsPre, rhsPre) {
        case (nil, nil):
            return 0
        case (nil, _):
            return 1 // 正式版大于同主版本的预发布版
        case (_, nil):
            return -1
        case (let l?, let r?):
            return comparePrerelease(l, r)
        }
    }

    private static func splitVersion(_ raw: String) -> ([Int], String?) {
        let clean = stripLeadingV(raw).split(separator: "+", maxSplits: 1).first.map(String.init) ?? ""
        let parts = clean.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let core = parts.first ?? ""
        let nums = core.split(separator: ".").compactMap { Int($0) }
        let pre = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
        return (nums, pre)
    }

    private static func comparePrerelease(_ lhs: String, _ rhs: String) -> Int {
        let lParts = lhs.split(separator: ".").map(String.init)
        let rParts = rhs.split(separator: ".").map(String.init)
        let count = max(lParts.count, rParts.count)
        for i in 0..<count {
            if i >= lParts.count { return -1 }
            if i >= rParts.count { return 1 }
            let lp = lParts[i]
            let rp = rParts[i]
            if let li = Int(lp), let ri = Int(rp) {
                if li != ri { return li < ri ? -1 : 1 }
            } else if lp != rp {
                return lp < rp ? -1 : 1
            }
        }
        return 0
    }
}
