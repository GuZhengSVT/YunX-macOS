// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (SettingsRepository.kt)

import Foundation

public enum AppAppearanceMode: Int, CaseIterable, Sendable {
    case system = 0
    case light = 1
    case dark = 2

    public var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

/// 所有应用设置项的唯一真源
public final class SettingsStore: @unchecked Sendable {
    public static let defaultDownloadThreads = 32
    public static let maxDownloadThreads = 512
    public static let xunleiDownloadThreads = 8
    public static let defaultMaxConcurrentDownloads = 3
    public static let defaultDownloadRetryCount = 3
    public static let defaultProxyPort = 7890
    public static let defaultGitHubMirrorPrefix = "https://cdn.gh-proxy.org/"
    public static let threadOptions = [1, 2, 4, 8, 16, 32, 64, 128, 256, 512]

    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public static func defaultDownloadDirectoryURL() -> URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        return downloads.appendingPathComponent("YunX", isDirectory: true)
    }

    private var customDirectory: URL? {
        let path = defaults.string(forKey: "download_dir_path")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
    }

    public var downloadDirectoryURL: URL {
        customDirectory ?? Self.defaultDownloadDirectoryURL()
    }

    public var sortMediaByType: Bool {
        get { defaults.bool(forKey: "sort_media_by_type") }
        set { defaults.set(newValue, forKey: "sort_media_by_type") }
    }

    public var usesCustomDirectory: Bool { customDirectory != nil }

    private func mediaDirectory(_ kind: PreviewKind) -> URL? {
        let folder: FileManager.SearchPathDirectory
        switch kind {
        case .image: folder = .picturesDirectory
        case .video: folder = .moviesDirectory
        case .audio: folder = .musicDirectory
        case .text: return nil
        }
        return FileManager.default.urls(for: folder, in: .userDomainMask).first?
            .appendingPathComponent("YunX", isDirectory: true)
    }

    public func downloadDirectory(for name: String, paired: Bool = false) -> URL {
        if let customDirectory { return customDirectory }
        guard sortMediaByType, !paired, let kind = PreviewTypes.kind(of: name),
              let folder = mediaDirectory(kind) else { return Self.defaultDownloadDirectoryURL() }
        return folder
    }

    public var activeDownloadDirectories: [URL] {
        if let customDirectory { return [customDirectory] }
        let media: [PreviewKind] = [.image, .video, .audio]
        return [Self.defaultDownloadDirectoryURL()] + (sortMediaByType ? media.compactMap(mediaDirectory) : [])
    }

    public func setDownloadDirectory(_ url: URL?, bookmarkData: Data? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if let url {
            defaults.set(url.path, forKey: "download_dir_path")
            if let bookmarkData {
                defaults.set(bookmarkData, forKey: "download_dir_bookmark")
            }
        } else {
            defaults.removeObject(forKey: "download_dir_path")
            defaults.removeObject(forKey: "download_dir_bookmark")
        }
    }

    public var gopeedHTTPEnabled: Bool {
        get { defaults.bool(forKey: "gopeed_http") }
        set { defaults.set(newValue, forKey: "gopeed_http") }
    }

    public var defaultDownloadThreads: Int {
        get {
            let v = defaults.object(forKey: "download_threads") as? Int ?? Self.defaultDownloadThreads
            return min(max(v, 1), Self.maxDownloadThreads)
        }
        set {
            defaults.set(min(max(newValue, 1), Self.maxDownloadThreads), forKey: "download_threads")
        }
    }

    public func downloadThreads(for platform: String) -> Int {
        let clean = platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if clean == DownloadPlatform.xunlei {
            return Self.xunleiDownloadThreads
        }
        if clean.isEmpty || clean == DownloadPlatform.generic || clean == DownloadPlatform.video {
            return defaultDownloadThreads
        }
        let key = "download_threads_\(clean)"
        let stored = defaults.object(forKey: key) as? Int
        return min(max(stored ?? defaultDownloadThreads, 1), Self.maxDownloadThreads)
    }

    public func setDownloadThreads(_ count: Int, for platform: String) {
        let clean = platform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if clean == DownloadPlatform.xunlei { return } // 迅雷固定上限 8
        let clamped = min(max(count, 1), Self.maxDownloadThreads)
        if clean.isEmpty || clean == DownloadPlatform.generic || clean == DownloadPlatform.video {
            defaults.set(clamped, forKey: "download_threads")
        } else {
            defaults.set(clamped, forKey: "download_threads_\(clean)")
        }
    }

    public var maxConcurrentDownloads: Int {
        get {
            let v = defaults.object(forKey: "max_concurrent_downloads") as? Int ?? Self.defaultMaxConcurrentDownloads
            return min(max(v, 1), 10)
        }
        set {
            defaults.set(min(max(newValue, 1), 10), forKey: "max_concurrent_downloads")
        }
    }

    public var downloadSpeedLimitBps: Int64 {
        get { max(0, Int64(defaults.object(forKey: "download_speed_limit") as? Int64 ?? 0)) }
        set { defaults.set(max(0, newValue), forKey: "download_speed_limit") }
    }

    public var downloadRetryCount: Int {
        get {
            let v = defaults.object(forKey: "download_retry_count") as? Int ?? Self.defaultDownloadRetryCount
            return min(max(v, 0), 10)
        }
        set {
            defaults.set(min(max(newValue, 0), 10), forKey: "download_retry_count")
        }
    }

    public var quarkNoSaveDownload: Bool {
        get { defaults.object(forKey: "quark_no_save_download") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "quark_no_save_download") }
    }

    public var batchDownloadFolderEnabled: Bool {
        get { defaults.object(forKey: "batch_download_folder_enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "batch_download_folder_enabled") }
    }

    public var mediaNamingDetailed: Bool {
        get { defaults.object(forKey: "media_naming_detailed") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "media_naming_detailed") }
    }

    public var videoImageInfiniteScroll: Bool {
        get { defaults.object(forKey: "video_image_infinite_scroll") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "video_image_infinite_scroll") }
    }

    public var fileNameMultiLine: Bool {
        get { defaults.bool(forKey: "file_name_multi_line") }
        set { defaults.set(newValue, forKey: "file_name_multi_line") }
    }

    public var cloudThumbnails: Bool {
        get { defaults.object(forKey: "cloud_thumbnails") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "cloud_thumbnails") }
    }

    public var keepDownloadWhenLocked: Bool {
        get { defaults.bool(forKey: "keep_download_when_locked") }
        set { defaults.set(newValue, forKey: "keep_download_when_locked") }
    }

    public var showMenuDownloadSpeed: Bool {
        get { defaults.object(forKey: "show_menu_download_speed") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "show_menu_download_speed") }
    }

    public var downloadNotificationsEnabled: Bool {
        get { defaults.bool(forKey: "download_notifications") }
        set { defaults.set(newValue, forKey: "download_notifications") }
    }

    public var vivoMotionPair: Bool {
        get { defaults.bool(forKey: "vivo_motion_pair") }
        set { defaults.set(newValue, forKey: "vivo_motion_pair") }
    }

    public var baiduP2P: BaiduP2PSettings {
        get {
            var value = BaiduP2PSettings()
            value.enabled = defaults.string(forKey: "baidu_download_mode") == "p2p"
            value.workers = defaults.object(forKey: "baidu_p2p_workers") as? Int ?? value.workers
            value.slowSeconds = defaults.object(forKey: "baidu_p2p_slow_seconds") as? Int ?? value.slowSeconds
            value.slowKiBps = defaults.object(forKey: "baidu_p2p_slow_kbps") as? Int ?? value.slowKiBps
            value.minimumRemainingKiB = defaults.object(forKey: "baidu_p2p_min_remain_kb") as? Int ?? value.minimumRemainingKiB
            return value.clamped()
        }
        set {
            let value = newValue.clamped()
            defaults.set(value.enabled ? "p2p" : "cdn", forKey: "baidu_download_mode")
            defaults.set(value.workers, forKey: "baidu_p2p_workers")
            defaults.set(value.slowSeconds, forKey: "baidu_p2p_slow_seconds")
            defaults.set(value.slowKiBps, forKey: "baidu_p2p_slow_kbps")
            defaults.set(value.minimumRemainingKiB, forKey: "baidu_p2p_min_remain_kb")
        }
    }

    public var resolveHistoryEnabled: Bool {
        get { defaults.object(forKey: "resolve_history_enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "resolve_history_enabled") }
    }

    public var clipboardSuggestEnabled: Bool {
        get { defaults.object(forKey: "clipboard_suggest_enabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "clipboard_suggest_enabled") }
    }

    public var acceptPrereleaseUpdate: Bool {
        get { defaults.object(forKey: "accept_prerelease_update") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "accept_prerelease_update") }
    }

    public var githubMirrorPrefix: String? {
        get {
            let raw = defaults.string(forKey: "github_mirror_prefix")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return raw.isEmpty ? nil : raw
        }
        set {
            let clean = newValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if clean.isEmpty {
                defaults.removeObject(forKey: "github_mirror_prefix")
            } else {
                defaults.set(clean.hasSuffix("/") ? clean : clean + "/", forKey: "github_mirror_prefix")
            }
        }
    }

    public var effectiveGitHubMirrorPrefix: String {
        githubMirrorPrefix ?? Self.defaultGitHubMirrorPrefix
    }

    public var proxyEnabled: Bool {
        get { defaults.object(forKey: "proxy_enabled") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "proxy_enabled") }
    }

    public var proxyHost: String {
        get { defaults.string(forKey: "proxy_host") ?? "" }
        set { defaults.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "proxy_host") }
    }

    public var proxyPort: Int {
        get {
            let p = defaults.object(forKey: "proxy_port") as? Int ?? Self.defaultProxyPort
            return (1...65535).contains(p) ? p : Self.defaultProxyPort
        }
        set {
            defaults.set((1...65535).contains(newValue) ? newValue : Self.defaultProxyPort, forKey: "proxy_port")
        }
    }

    public var appearanceMode: AppAppearanceMode {
        get { AppAppearanceMode(rawValue: defaults.integer(forKey: "dark_mode")) ?? .system }
        set { defaults.set(newValue.rawValue, forKey: "dark_mode") }
    }

    public var hideUnloggedDrives: Bool {
        get { defaults.object(forKey: "hide_unlogged_drives") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "hide_unlogged_drives") }
    }

    public var driveAccountOrder: [CloudPlatform] {
        get {
            let raw = defaults.string(forKey: "drive_account_order") ?? ""
            let listed = raw.split(separator: ",").compactMap { CloudPlatform.from(raw: String($0)) }
            var seen = Set<CloudPlatform>()
            var out = [CloudPlatform]()
            for p in listed where !seen.contains(p) {
                seen.insert(p)
                out.append(p)
            }
            for p in CloudPlatform.allCases where !seen.contains(p) {
                out.append(p)
            }
            return out
        }
        set {
            defaults.set(newValue.map(\.rawValue).joined(separator: ","), forKey: "drive_account_order")
        }
    }

    public var multiAccountDownload: Bool {
        get { defaults.object(forKey: "multi_account_download") as? Bool ?? false }
        set {
            defaults.set(newValue, forKey: "multi_account_download")
            if !newValue {
                defaults.set(false, forKey: "multi_source_download")
            }
        }
    }

    public var multiSourceDownload: Bool {
        get { multiAccountDownload && (defaults.object(forKey: "multi_source_download") as? Bool ?? false) }
        set {
            defaults.set(newValue && multiAccountDownload, forKey: "multi_source_download")
        }
    }

    public var baiduLimitHintDismissed: Bool {
        get { defaults.object(forKey: "baidu_limit_hint_dismissed") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "baidu_limit_hint_dismissed") }
    }

    public var fullFileSha256: Bool {
        get { defaults.bool(forKey: "full_file_sha256") }
        set { defaults.set(newValue, forKey: "full_file_sha256") }
    }

    public var diagnosticMode: Bool {
        get { defaults.object(forKey: "diagnostic_mode") as? Bool ?? false }
        set { defaults.set(newValue, forKey: "diagnostic_mode") }
    }
}
