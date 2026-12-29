// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4

import Foundation

/// 10 家云盘平台标识
public enum CloudPlatform: String, CaseIterable, Codable, Sendable, Identifiable {
    case quark
    case uc
    case xunlei
    case baidu
    case c139
    case pan123
    case pan115
    case guangya
    case ilanzou
    case lanzou

    public var id: String { rawValue }

    /// 与 Android SharePlatform.name 一致的大写标识
    public var upperName: String { rawValue.uppercased() }

    public var displayName: String {
        switch self {
        case .quark: return "夸克网盘"
        case .uc: return "UC 网盘"
        case .xunlei: return "迅雷网盘"
        case .baidu: return "百度网盘"
        case .c139: return "139 网盘"
        case .pan123: return "123 云盘"
        case .pan115: return "115 网盘"
        case .guangya: return "光鸭云盘"
        case .ilanzou: return "蓝奏云优享版"
        case .lanzou: return "蓝奏云"
        }
    }

    public var shortName: String {
        switch self {
        case .quark: return "夸克"
        case .uc: return "UC"
        case .xunlei: return "迅雷"
        case .baidu: return "百度"
        case .c139: return "139"
        case .pan123: return "123"
        case .pan115: return "115"
        case .guangya: return "光鸭"
        case .ilanzou: return "优享"
        case .lanzou: return "蓝奏"
        }
    }

    public var rootFolderId: String {
        switch self {
        case .quark, .uc, .pan123, .pan115, .ilanzou:
            return "0"
        case .xunlei, .guangya:
            return ""
        case .baidu, .c139:
            return "/"
        case .lanzou:
            return "-1"
        }
    }

    public var downloadPlatform: String { rawValue }

    public static func from(raw: String) -> CloudPlatform? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return CloudPlatform(rawValue: lower)
    }
}

/// 分享链接识别平台（10 家网盘 + GitHub）
public enum SharePlatform: String, CaseIterable, Codable, Sendable, Identifiable {
    case quark = "QUARK"
    case uc = "UC"
    case xunlei = "XUNLEI"
    case baidu = "BAIDU"
    case c139 = "C139"
    case pan123 = "PAN123"
    case pan115 = "PAN115"
    case guangya = "GUANGYA"
    case ilanzou = "ILANZOU"
    case lanzou = "LANZOU"
    case github = "GITHUB"

    public var id: String { rawValue }

    public var displayName: String {
        if let cloud = cloudPlatform {
            return cloud.displayName
        }
        return "GitHub"
    }

    public var shortName: String {
        if let cloud = cloudPlatform {
            return cloud.shortName
        }
        return "GitHub"
    }

    public var cloudPlatform: CloudPlatform? {
        CloudPlatform(rawValue: rawValue.lowercased())
    }

    public var downloadPlatform: String {
        rawValue.lowercased()
    }
}

/// 视频与图集平台标识
public enum VideoPlatform: String, CaseIterable, Codable, Sendable, Identifiable {
    case douyin = "DOUYIN"
    case kuaishou = "KUAISHOU"
    case weibo = "WEIBO"
    case acfun = "ACFUN"
    case bilibili = "BILIBILI"
    case xhs = "XHS"
    case pixiv = "PIXIV"
    case wechatMP = "WECHAT_MP"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .douyin: return "抖音"
        case .kuaishou: return "快手"
        case .weibo: return "微博"
        case .acfun: return "AcFun"
        case .bilibili: return "哔哩哔哩"
        case .xhs: return "小红书"
        case .pixiv: return "Pixiv"
        case .wechatMP: return "微信公众号"
        }
    }

    public var namingTag: String {
        switch self {
        case .douyin: return "dy"
        case .kuaishou: return "ks"
        case .weibo: return "wb"
        case .acfun: return "acfun"
        case .bilibili: return "bili"
        case .xhs: return "xhs"
        case .pixiv: return "pixiv"
        case .wechatMP: return "wx"
        }
    }

    public var needsLogin: Bool {
        switch self {
        case .bilibili, .xhs, .pixiv: return true
        case .douyin, .kuaishou, .weibo, .acfun, .wechatMP: return false
        }
    }

    public var manualCookieOnly: Bool {
        self == .pixiv
    }

    public var loginURL: URL? {
        switch self {
        case .bilibili: return URL(string: "https://passport.bilibili.com/login")
        case .xhs: return URL(string: "https://www.xiaohongshu.com/login")
        default: return nil
        }
    }

    public var cookieDomain: String {
        switch self {
        case .bilibili: return "bilibili.com"
        case .xhs: return "xiaohongshu.com"
        case .pixiv: return "pixiv.net"
        default: return ""
        }
    }

    public var loginViewportWidth: Int? {
        self == .xhs ? 1280 : nil
    }

    public static func from(name: String) -> VideoPlatform? {
        VideoPlatform(rawValue: name.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
    }
}

/// 下载平台标识常量（与 Android DownloadPlatform.kt 保持一致）
public enum DownloadPlatform {
    public static let quark = "quark"
    public static let uc = "uc"
    public static let xunlei = "xunlei"
    public static let baidu = "baidu"
    public static let c139 = "c139"
    public static let pan123 = "pan123"
    public static let pan115 = "pan115"
    public static let guangya = "guangya"
    public static let ilanzou = "ilanzou"
    public static let lanzou = "lanzou"
    public static let magnet = "magnet"
    public static let github = "github"
    public static let generic = "generic"
    public static let video = "video"
}
