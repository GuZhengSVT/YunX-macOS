// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (MultiAccountEntity.kt / *AccountEntity.kt)

import Foundation

public struct CloudAccountMetadata: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public let platform: CloudPlatform
    public var nickname: String
    public var accountLabel: String
    public var authType: String
    public var updatedAt: Int64
    public var isPrimary: Bool
    public var remark: String

    public init(
        id: String,
        platform: CloudPlatform,
        nickname: String = "",
        accountLabel: String = "",
        authType: String = "",
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        isPrimary: Bool = false,
        remark: String = ""
    ) {
        self.id = id
        self.platform = platform
        self.nickname = nickname
        self.accountLabel = accountLabel
        self.authType = authType
        self.updatedAt = updatedAt
        self.isPrimary = isPrimary
        self.remark = remark
    }
}

/// 10 家网盘凭证统一载荷（敏感字段单独存 Keychain，按 platform + id 索引）
public struct CloudAccountCredentials: Equatable, Codable, Sendable {
    public var cookie: String
    public var accessToken: String
    public var refreshToken: String
    public var deviceId: String
    public var deviceSign: String
    public var captchaToken: String
    public var authorization: String
    public var account: String
    public var password: String
    public var appToken: String
    public var uuid: String
    public var userId: String
    public var authType: String

    public init(
        cookie: String = "",
        accessToken: String = "",
        refreshToken: String = "",
        deviceId: String = "",
        deviceSign: String = "",
        captchaToken: String = "",
        authorization: String = "",
        account: String = "",
        password: String = "",
        appToken: String = "",
        uuid: String = "",
        userId: String = "",
        authType: String = ""
    ) {
        self.cookie = cookie
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.deviceId = deviceId
        self.deviceSign = deviceSign
        self.captchaToken = captchaToken
        self.authorization = authorization
        self.account = account
        self.password = password
        self.appToken = appToken
        self.uuid = uuid
        self.userId = userId
        self.authType = authType
    }

    public func isLoggedIn(for platform: CloudPlatform) -> Bool {
        switch platform {
        case .baidu:
            return BaiduCookie.isComplete(cookie)
        case .quark, .uc, .c139, .pan115, .lanzou:
            return !cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .xunlei, .pan123, .guangya:
            return !accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .ilanzou:
            return !appToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// 供解析与下载使用的主凭证字符串（如 cookie / accessToken / appToken）
    public func primarySecret(for platform: CloudPlatform) -> String {
        switch platform {
        case .quark, .uc, .baidu, .c139, .pan115, .lanzou:
            return cookie
        case .xunlei, .pan123, .guangya:
            return accessToken
        case .ilanzou:
            return appToken
        }
    }
}

public struct CloudAccountRecord: Identifiable, Equatable, Sendable {
    public var id: String { metadata.id }
    public var metadata: CloudAccountMetadata
    public var credentials: CloudAccountCredentials

    public init(metadata: CloudAccountMetadata, credentials: CloudAccountCredentials) {
        self.metadata = metadata
        self.credentials = credentials
    }
}

public struct VideoAccountRecord: Identifiable, Equatable, Codable, Sendable {
    public let id: String
    public let platform: VideoPlatform
    public var cookie: String
    public var nickname: String
    public var updatedAt: Int64
    public var isPrimary: Bool
    public var remark: String

    public init(
        id: String,
        platform: VideoPlatform,
        cookie: String,
        nickname: String = "",
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        isPrimary: Bool = false,
        remark: String = ""
    ) {
        self.id = id
        self.platform = platform
        self.cookie = cookie
        self.nickname = nickname
        self.updatedAt = updatedAt
        self.isPrimary = isPrimary
        self.remark = remark
    }
}

public struct AccountSlot: Equatable, Sendable {
    public let id: String
    public let isPrimary: Bool
    public let remark: String
}

/// 与上游 MultiAccountEntity.kt resolveAccountSlot 一致的账号槽位分配规则
public enum MultiAccountSlotPolicy {
    public static func newAccountId(platform: String, nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> String {
        "\(platform)-\(String(nowMs, radix: 36))"
    }

    public static func resolveAccountSlot(
        platform: String,
        existingId: String?,
        existingIsPrimary: Bool = false,
        existingRemark: String = "",
        newAccount: Bool,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> AccountSlot {
        guard let existingId else {
            return AccountSlot(id: platform, isPrimary: true, remark: "")
        }
        if newAccount {
            return AccountSlot(id: newAccountId(platform: platform, nowMs: nowMs), isPrimary: false, remark: "")
        }
        return AccountSlot(id: existingId, isPrimary: existingIsPrimary, remark: existingRemark)
    }
}
