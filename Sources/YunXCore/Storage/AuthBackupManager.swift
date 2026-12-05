// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (AuthBackupManager.kt)

import Foundation

public enum AuthImportConflictStrategy: String, CaseIterable, Sendable {
    case overwritePrimary = "overwrite_primary"
    case addAsSecondary = "add_secondary"
    case skipConflicts = "skip_conflicts"

    public var title: String {
        switch self {
        case .overwritePrimary: return "覆盖当前主账号"
        case .addAsSecondary: return "添加为辅助账号"
        case .skipConflicts: return "跳过已有账号"
        }
    }
}

public struct ImportedCloudEntry: Identifiable, Equatable, Sendable {
    public var id: String { "\(platform.rawValue):\(slotId)" }
    public let platform: CloudPlatform
    public let slotId: String
    public let nickname: String
    public let credentials: CloudAccountCredentials
    public let updatedAt: Int64
    public let hasConflict: Bool
    public let existingNickname: String?
}

public struct ImportedVideoEntry: Identifiable, Equatable, Sendable {
    public var id: String { "\(platform.rawValue):\(slotId)" }
    public let platform: VideoPlatform
    public let slotId: String
    public let nickname: String
    public let cookie: String
    public let isPrimary: Bool
    public let remark: String
    public let updatedAt: Int64
    public let hasConflict: Bool
    public let existingNickname: String?
}

public struct AuthBackupPreview: Equatable, Sendable {
    public let version: Int
    public let exportedAt: Int64
    public let wasEncrypted: Bool
    public let cloudEntries: [ImportedCloudEntry]
    public let videoEntries: [ImportedVideoEntry]
    public let githubToken: String?
    public let hasGitHubConflict: Bool
    public let skippedEntries: [String]

    public var totalRecognizedCount: Int {
        cloudEntries.count + videoEntries.count + (githubToken == nil ? 0 : 1)
    }
}

public struct AuthImportResult: Equatable, Sendable {
    public let importedCloudCount: Int
    public let importedVideoCount: Int
    public let importedGitHubToken: Bool
    public let skippedCount: Int

    public var totalImported: Int {
        importedCloudCount + importedVideoCount + (importedGitHubToken ? 1 : 0)
    }
}

/// 单向导入 Android `.yunx`（V1 / V2 加密与明文 JSON）并支持导出 V2 加密备份
public final class AuthBackupManager: Sendable {
    public static let appTag = "yunx_auth_backup"
    public static let version = 1
    private static let videoPrefix = "video:"

    private let accountStore: AccountStore

    public init(accountStore: AccountStore) {
        self.accountStore = accountStore
    }

    public func inspectBackup(rawContent: String, password: String? = nil) throws -> AuthBackupPreview {
        let encrypted = AuthCrypto.isEncrypted(rawContent)
        let jsonText: String
        if encrypted {
            guard let password, !password.isEmpty else {
                throw YunXError.passcodeRequired("该备份已加密，请输入备份口令")
            }
            jsonText = try AuthCrypto.decrypt(rawContent, password: password)
        } else {
            jsonText = rawContent
        }
        return try parseBackupJson(jsonText, wasEncrypted: encrypted)
    }

    public func parseBackupJson(_ jsonText: String, wasEncrypted: Bool = false) throws -> AuthBackupPreview {
        guard let data = jsonText.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw YunXError.invalidArgument("备份文件不是有效的 JSON 对象")
        }
        guard let app = root["app"] as? String, app == Self.appTag else {
            throw YunXError.invalidArgument("不是 YunX 认证备份文件（app 标识不匹配）")
        }
        let ver = (root["version"] as? Int) ?? Self.version
        let exportedAt = (root["exportedAt"] as? NSNumber)?.int64Value ?? 0
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        guard let accounts = root["accounts"] as? [[String: Any]] else {
            return AuthBackupPreview(
                version: ver,
                exportedAt: exportedAt,
                wasEncrypted: wasEncrypted,
                cloudEntries: [],
                videoEntries: [],
                githubToken: nil,
                hasGitHubConflict: false,
                skippedEntries: []
            )
        }

        var cloudEntries = [ImportedCloudEntry]()
        var videoEntries = [ImportedVideoEntry]()
        var skipped = [String]()

        for item in accounts {
            let platformRaw = (item["platform"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if platformRaw.isEmpty { continue }
            let updatedAt = (item["updatedAt"] as? NSNumber)?.int64Value ?? nowMs
            let nickname = item["nickname"] as? String ?? ""

            if platformRaw.hasPrefix(Self.videoPrefix) {
                let videoName = String(platformRaw.dropFirst(Self.videoPrefix.count))
                guard let vp = VideoPlatform.from(name: videoName) else {
                    skipped.append(platformRaw)
                    continue
                }
                let cookie = item["cookie"] as? String ?? ""
                guard !cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                let slotId = nonBlank(item["id"] as? String) ?? vp.rawValue
                let isPrimary = (item["isPrimary"] as? Bool) ?? false
                let remark = item["remark"] as? String ?? ""
                let existing = try accountStore.listVideoAccounts(for: vp)
                let existingMatch = existing.first { $0.id == slotId } ?? existing.first
                videoEntries.append(ImportedVideoEntry(
                    platform: vp,
                    slotId: slotId,
                    nickname: nickname,
                    cookie: cookie,
                    isPrimary: isPrimary,
                    remark: remark,
                    updatedAt: updatedAt,
                    hasConflict: !existing.isEmpty,
                    existingNickname: existingMatch?.nickname
                ))
                continue
            }

            guard let cp = CloudPlatform.from(raw: platformRaw) else {
                skipped.append(platformRaw)
                continue
            }
            let creds = extractCloudCredentials(for: cp, from: item)
            guard creds.isLoggedIn(for: cp) else {
                continue
            }
            let slotId = nonBlank(item["id"] as? String) ?? cp.rawValue
            let existing = try accountStore.listCloudAccounts(for: cp)
            let existingMatch = existing.first { $0.id == slotId } ?? existing.first
            cloudEntries.append(ImportedCloudEntry(
                platform: cp,
                slotId: slotId,
                nickname: nickname,
                credentials: creds,
                updatedAt: updatedAt,
                hasConflict: !existing.isEmpty,
                existingNickname: existingMatch?.metadata.nickname
            ))
        }

        let ghToken = nonBlank(root["githubToken"] as? String)
        let hasGhConflict = ghToken != nil && accountStore.githubToken() != nil

        return AuthBackupPreview(
            version: ver,
            exportedAt: exportedAt,
            wasEncrypted: wasEncrypted,
            cloudEntries: cloudEntries,
            videoEntries: videoEntries,
            githubToken: ghToken,
            hasGitHubConflict: hasGhConflict,
            skippedEntries: skipped
        )
    }

    @discardableResult
    public func applyImport(
        preview: AuthBackupPreview,
        strategy: AuthImportConflictStrategy = .overwritePrimary
    ) throws -> AuthImportResult {
        var cloudCount = 0
        var videoCount = 0
        var skippedCount = preview.skippedEntries.count
        var ghImported = false

        for entry in preview.cloudEntries {
            let existing = try accountStore.listCloudAccounts(for: entry.platform)
            let hasPrimary = existing.contains { $0.metadata.isPrimary }
            if entry.hasConflict && strategy == .skipConflicts {
                skippedCount += 1
                continue
            }
            let useNewAccount = entry.hasConflict && strategy == .addAsSecondary
            let explicitId = useNewAccount ? nil : (existing.first?.id ?? entry.slotId)
            let forcePrimary = useNewAccount ? false : (!hasPrimary || strategy == .overwritePrimary)
            try accountStore.saveCloudAccount(
                platform: entry.platform,
                credentials: entry.credentials,
                nickname: entry.nickname,
                accountLabel: entry.credentials.account,
                newAccount: useNewAccount,
                explicitId: explicitId,
                forcePrimary: forcePrimary,
                updatedAt: entry.updatedAt
            )
            cloudCount += 1
        }

        for entry in preview.videoEntries {
            let existing = try accountStore.listVideoAccounts(for: entry.platform)
            let hasPrimary = existing.contains { $0.isPrimary }
            if entry.hasConflict && strategy == .skipConflicts {
                skippedCount += 1
                continue
            }
            let useNewAccount = entry.hasConflict && strategy == .addAsSecondary
            let explicitId = useNewAccount ? nil : entry.slotId
            let forcePrimary = useNewAccount ? false : (!hasPrimary || entry.isPrimary || strategy == .overwritePrimary)
            try accountStore.saveVideoAccount(
                platform: entry.platform,
                cookie: entry.cookie,
                nickname: entry.nickname,
                newAccount: useNewAccount,
                explicitId: explicitId,
                forcePrimary: forcePrimary,
                remark: entry.remark,
                updatedAt: entry.updatedAt
            )
            videoCount += 1
        }

        if let ghToken = preview.githubToken {
            if preview.hasGitHubConflict && strategy == .skipConflicts {
                skippedCount += 1
            } else {
                try accountStore.setGitHubToken(ghToken)
                ghImported = true
            }
        }

        return AuthImportResult(
            importedCloudCount: cloudCount,
            importedVideoCount: videoCount,
            importedGitHubToken: ghImported,
            skippedCount: skippedCount
        )
    }

    public func exportJson(onlyLoggedIn: Bool = true) throws -> String {
        var accountsArray = [[String: Any]]()
        for cp in CloudPlatform.allCases {
            guard let active = try accountStore.activeCloudAccount(for: cp) else { continue }
            if onlyLoggedIn && !active.credentials.isLoggedIn(for: cp) { continue }
            accountsArray.append(serializeCloudAccount(active))
        }
        for vp in try accountStore.listVideoAccounts() {
            if vp.cookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            accountsArray.append([
                "platform": "\(Self.videoPrefix)\(vp.platform.rawValue)",
                "id": vp.id,
                "cookie": vp.cookie,
                "nickname": vp.nickname,
                "isPrimary": vp.isPrimary,
                "remark": vp.remark,
                "updatedAt": vp.updatedAt
            ])
        }
        var root: [String: Any] = [
            "app": Self.appTag,
            "version": Self.version,
            "exportedAt": Int64(Date().timeIntervalSince1970 * 1000),
            "accounts": accountsArray
        ]
        if let token = accountStore.githubToken(), !token.isEmpty {
            root["githubToken"] = token
        }
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public func exportEncrypted(password: String, onlyLoggedIn: Bool = true) throws -> String {
        let json = try exportJson(onlyLoggedIn: onlyLoggedIn)
        return try AuthCrypto.encrypt(json, password: password)
    }

    private func extractCloudCredentials(for platform: CloudPlatform, from item: [String: Any]) -> CloudAccountCredentials {
        let s: (String) -> String = { key in (item[key] as? String) ?? "" }
        switch platform {
        case .quark, .uc, .baidu, .pan115, .lanzou:
            return CloudAccountCredentials(cookie: s("cookie"))
        case .c139:
            return CloudAccountCredentials(cookie: s("cookie"), authorization: s("authorization"))
        case .xunlei:
            return CloudAccountCredentials(
                accessToken: s("accessToken"),
                refreshToken: s("refreshToken"),
                deviceId: s("deviceId"),
                captchaToken: s("captchaToken"),
                authType: s("authType")
            )
        case .pan123:
            return CloudAccountCredentials(accessToken: s("accessToken"), account: s("account"))
        case .guangya:
            return CloudAccountCredentials(
                accessToken: s("accessToken"),
                refreshToken: s("refreshToken"),
                deviceId: s("deviceId"),
                deviceSign: s("deviceSign"),
                account: s("account")
            )
        case .ilanzou:
            return CloudAccountCredentials(
                account: s("account"),
                password: s("password"),
                appToken: s("appToken"),
                uuid: s("uuid"),
                userId: s("userId")
            )
        }
    }

    private func serializeCloudAccount(_ record: CloudAccountRecord) -> [String: Any] {
        let m = record.metadata
        let c = record.credentials
        var dict: [String: Any] = [
            "platform": m.platform.rawValue,
            "nickname": m.nickname,
            "updatedAt": m.updatedAt
        ]
        switch m.platform {
        case .quark, .uc, .baidu, .pan115, .lanzou:
            dict["cookie"] = c.cookie
        case .c139:
            dict["cookie"] = c.cookie
            dict["authorization"] = c.authorization
        case .xunlei:
            dict["accessToken"] = c.accessToken
            dict["refreshToken"] = c.refreshToken
            dict["deviceId"] = c.deviceId
            dict["captchaToken"] = c.captchaToken
            dict["authType"] = c.authType
        case .pan123:
            dict["accessToken"] = c.accessToken
            dict["account"] = c.account
        case .guangya:
            dict["accessToken"] = c.accessToken
            dict["refreshToken"] = c.refreshToken
            dict["deviceId"] = c.deviceId
            dict["deviceSign"] = c.deviceSign
            dict["account"] = c.account
        case .ilanzou:
            dict["appToken"] = c.appToken
            dict["uuid"] = c.uuid
            dict["account"] = c.account
            dict["password"] = c.password
            dict["userId"] = c.userId
        }
        return dict
    }

    private func nonBlank(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
