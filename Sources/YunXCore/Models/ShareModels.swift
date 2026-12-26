// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (ShareModels.kt / ShareExpire.kt)

import Foundation

public struct ParsedShare: Equatable, Sendable {
    public let shareId: String
    public let pwd: String?
    public let platform: SharePlatform

    public init(shareId: String, pwd: String?, platform: SharePlatform) {
        self.shareId = shareId
        self.pwd = pwd
        self.platform = platform
    }
}

public struct FileThumbnail: Equatable, Codable, Sendable {
    public let url: String
    public let headers: [String: String]

    public init(url: String, headers: [String: String] = [:]) {
        self.url = url
        self.headers = headers
    }

    /// 仅接受 https:// 缩略图；若传入 authHost/authHeaders，仅在域名完全一致时携带认证头
    public static func make(
        url: String?,
        headers: [String: String] = [:],
        authHost: String? = nil,
        authHeaders: [String: String]? = nil
    ) -> FileThumbnail? {
        guard let raw = url?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw.lowercased().hasPrefix("https://"),
              let parsed = URL(string: raw),
              let host = parsed.host else {
            return nil
        }
        if let authHost, let authHeaders, host.caseInsensitiveCompare(authHost) == .orderedSame {
            return FileThumbnail(url: raw, headers: authHeaders)
        }
        return FileThumbnail(url: raw, headers: headers)
    }
}

public struct ShareSession: Equatable, Sendable {
    public let platform: SharePlatform
    public let shareId: String
    public let stoken: String
    public let title: String
    public let passcode: String
    public let isGuest: Bool
    public let extras: [String: String]

    public init(
        platform: SharePlatform,
        shareId: String,
        stoken: String = "",
        title: String = "",
        passcode: String = "",
        isGuest: Bool = true,
        extras: [String: String] = [:]
    ) {
        self.platform = platform
        self.shareId = shareId
        self.stoken = stoken
        self.title = title
        self.passcode = passcode
        self.isGuest = isGuest
        self.extras = extras
    }
}

public struct ShareFile: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { "\(fid)|\(fidToken)|\(fname)|\(isdir)" }
    public let fid: String
    public let fname: String
    public let fsize: Int64
    public let isdir: Bool
    public let pdirFid: String
    public let fidToken: String
    public let modifyTime: String
    public let thumbnail: FileThumbnail?

    public init(
        fid: String,
        fname: String,
        fsize: Int64 = 0,
        isdir: Bool = false,
        pdirFid: String = "",
        fidToken: String = "",
        modifyTime: String = "",
        thumbnail: FileThumbnail? = nil
    ) {
        self.fid = fid
        self.fname = fname
        self.fsize = fsize
        self.isdir = isdir
        self.pdirFid = pdirFid
        self.fidToken = fidToken
        self.modifyTime = modifyTime
        self.thumbnail = thumbnail
    }

    public static func == (lhs: ShareFile, rhs: ShareFile) -> Bool {
        lhs.fid == rhs.fid &&
        lhs.fname == rhs.fname &&
        lhs.fsize == rhs.fsize &&
        lhs.isdir == rhs.isdir &&
        lhs.pdirFid == rhs.pdirFid &&
        lhs.fidToken == rhs.fidToken &&
        lhs.modifyTime == rhs.modifyTime &&
        lhs.thumbnail == rhs.thumbnail
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(fid)
        hasher.combine(fname)
        hasher.combine(isdir)
        hasher.combine(fidToken)
    }
}

public struct ShareInfo: Equatable, Sendable {
    public let shareUrl: String
    public let passcode: String
    public let pwdId: String
    public let title: String
    public let expiredType: Int
    public let warning: String?

    public init(
        shareUrl: String,
        passcode: String = "",
        pwdId: String = "",
        title: String = "",
        expiredType: Int = ShareExpire.unknown,
        warning: String? = nil
    ) {
        self.shareUrl = shareUrl
        self.passcode = passcode
        self.pwdId = pwdId
        self.title = title
        self.expiredType = expiredType
        self.warning = warning
    }
}

public struct QuotaInfo: Equatable, Sendable {
    public let used: Int64
    public let total: Int64
    public let usedInTrash: Int64

    public init(used: Int64, total: Int64, usedInTrash: Int64 = 0) {
        self.used = used
        self.total = total
        self.usedInTrash = usedInTrash
    }
}

public struct DownloadLink: Equatable, Sendable {
    public let fid: String
    public let filename: String
    public let downloadUrl: String
    public let size: Int64
    public let cleanupDirFid: String?
    public let isHls: Bool
    public let guestCookie: String
    public let headers: [String: String]
    public let tempTransferId: Int64?
    public let baiduPlan: BaiduP2PPlan?

    public init(
        fid: String,
        filename: String,
        downloadUrl: String,
        size: Int64 = 0,
        cleanupDirFid: String? = nil,
        isHls: Bool = false,
        guestCookie: String = "",
        headers: [String: String] = [:],
        tempTransferId: Int64? = nil,
        baiduPlan: BaiduP2PPlan? = nil
    ) {
        self.fid = fid
        self.filename = filename
        self.downloadUrl = downloadUrl
        self.size = size
        self.cleanupDirFid = cleanupDirFid
        self.isHls = isHls
        self.guestCookie = guestCookie
        self.headers = headers
        self.tempTransferId = tempTransferId
        self.baiduPlan = baiduPlan
    }

    public func withTempTransferId(_ id: Int64?) -> DownloadLink {
        DownloadLink(
            fid: fid,
            filename: filename,
            downloadUrl: downloadUrl,
            size: size,
            cleanupDirFid: cleanupDirFid,
            isHls: isHls,
            guestCookie: guestCookie,
            headers: headers,
            tempTransferId: id,
            baiduPlan: baiduPlan
        )
    }
}

public struct PlayLink: Equatable, Sendable {
    public let url: String
    public let resolution: String
    public let format: String
    public let isHls: Bool

    public init(url: String, resolution: String, format: String, isHls: Bool) {
        self.url = url
        self.resolution = resolution
        self.format = format
        self.isHls = isHls
    }
}

public enum PasscodeMode: Sendable {
    case none
    case optional
    case required
    case requiredOrAuto
    case serverGenerated
    case unsupported
}

/// 分享有效期编码与平台转换（对应上游 ShareExpire.kt）
public enum ShareExpire {
    public static let unknown = 0
    public static let forever = 1
    public static let oneDay = 2
    public static let sevenDays = 3
    public static let thirtyDays = 4

    // 115 专属档位（与通用码不重叠）
    public static let pan115Forever = 101
    public static let pan115OneDay = 102
    public static let pan115ThreeDays = 103
    public static let pan115SevenDays = 104
    public static let pan115FifteenDays = 105

    public static let defaultOptions: [Int] = [forever, oneDay, sevenDays, thirtyDays]
    public static let pan115Options: [Int] = [
        pan115Forever, pan115OneDay, pan115ThreeDays, pan115SevenDays, pan115FifteenDays
    ]

    public static func displayTitle(for code: Int) -> String {
        switch code {
        case forever, pan115Forever: return "永久有效"
        case oneDay, pan115OneDay: return "1 天"
        case pan115ThreeDays: return "3 天"
        case sevenDays, pan115SevenDays: return "7 天"
        case pan115FifteenDays: return "15 天"
        case thirtyDays: return "30 天"
        default: return "未知有效期"
        }
    }

    public static func daysOrNull(_ code: Int) throws -> Int? {
        switch code {
        case forever: return nil
        case oneDay: return 1
        case sevenDays: return 7
        case thirtyDays: return 30
        default: throw YunXError.invalidArgument("不支持的有效期档位: \(code)")
        }
    }

    public static func quarkOrUcExpiredType(_ code: Int) throws -> Int {
        switch code {
        case forever, oneDay, sevenDays, thirtyDays: return code
        default: throw YunXError.invalidArgument("不支持的有效期档位: \(code)")
        }
    }

    public static func baiduPeriod(_ code: Int) throws -> Int {
        try daysOrNull(code) ?? 0
    }

    public static func xunleiDays(_ code: Int) throws -> String {
        if let days = try daysOrNull(code) {
            return String(days)
        }
        return "-1"
    }

    public static func pan123ExpirationISO(_ code: Int, now: Date = Date()) throws -> String {
        guard let days = try daysOrNull(code) else {
            return "2099-12-12T08:00:00+08:00"
        }
        let target = now.addingTimeInterval(TimeInterval(days) * 86_400)
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: target)
    }

    public static func pan115Duration(_ code: Int) throws -> String {
        switch code {
        case pan115Forever: return "-1"
        case pan115OneDay: return "1"
        case pan115ThreeDays: return "3"
        case pan115SevenDays: return "7"
        case pan115FifteenDays: return "15"
        default: throw YunXError.invalidArgument("不支持的 115 有效期档位: \(code)")
        }
    }

    public static func pan115CodeOf(_ duration: String) -> Int {
        switch duration.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "-1": return pan115Forever
        case "1": return pan115OneDay
        case "3": return pan115ThreeDays
        case "7": return pan115SevenDays
        case "15": return pan115FifteenDays
        default: return unknown
        }
    }

    public static func pan115CodeOfText(_ text: String) -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("长期") || trimmed.contains("永久") {
            return pan115Forever
        }
        let digits = String(trimmed.prefix { $0.isNumber })
        return pan115CodeOf(digits)
    }
}

public enum YunXError: LocalizedError, Sendable {
    case invalidArgument(String)
    case unsupported(String)
    case authExpired(String)
    case loginRequired(String)
    case passcodeRequired(String)
    case wrongPasscode(String)
    case network(String)
    case server(code: String, message: String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidArgument(let msg),
             .unsupported(let msg),
             .authExpired(let msg),
             .loginRequired(let msg),
             .passcodeRequired(let msg),
             .wrongPasscode(let msg),
             .network(let msg):
            return msg
        case .server(let code, let message):
            return code.isEmpty ? message : "[\(code)] \(message)"
        case .cancelled:
            return "操作已取消"
        }
    }
}
