// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import Foundation

/// 统一管理 10 家云盘账号、7 家视频平台账号、GitHub Token 及持久化设备指纹（元数据入 SQLite，密钥入 Keychain）
public final class AccountStore: @unchecked Sendable {
    public let database: YunXDatabase
    public let secretStore: SecretStore

    public init(database: YunXDatabase, secretStore: SecretStore) {
        self.database = database
        self.secretStore = secretStore
    }

    private func cloudSecretKey(platform: CloudPlatform, id: String) -> String {
        "cloud:\(platform.rawValue):\(id)"
    }

    private func videoSecretKey(platform: VideoPlatform, id: String) -> String {
        "video:\(platform.rawValue):\(id)"
    }

    // MARK: - Cloud Accounts

    public func listCloudAccounts(for platform: CloudPlatform) throws -> [CloudAccountRecord] {
        let rows = try database.db.query(
            "SELECT * FROM cloud_account WHERE platform = ? ORDER BY is_primary DESC, updated_at DESC;",
            params: [.text(platform.rawValue)]
        )
        return rows.map { row in
            let id = row.string("id")
            let meta = CloudAccountMetadata(
                id: id,
                platform: platform,
                nickname: row.string("nickname"),
                accountLabel: row.string("account_label"),
                authType: row.string("auth_type"),
                updatedAt: row.int64("updated_at"),
                isPrimary: row.bool("is_primary"),
                remark: row.string("remark")
            )
            let creds = (try? secretStore.readCodable(CloudAccountCredentials.self, forKey: cloudSecretKey(platform: platform, id: id))) ?? CloudAccountCredentials()
            return CloudAccountRecord(metadata: meta, credentials: creds)
        }
    }

    public func availableCloudAccounts(for platform: CloudPlatform) throws -> [CloudAccountRecord] {
        let accounts = try listCloudAccounts(for: platform)
        guard platform == .baidu else { return accounts }
        return accounts.compactMap { account in
            var account = account
            guard account.credentials.isLoggedIn(for: .baidu) else { return nil }
            account.credentials.cookie = BaiduCookie.sanitize(account.credentials.cookie)
            return account
        }
    }

    public func activeCloudAccount(for platform: CloudPlatform) throws -> CloudAccountRecord? {
        try availableCloudAccounts(for: platform).first
    }

    public func cloudAccount(platform: CloudPlatform, id: String) throws -> CloudAccountRecord? {
        try listCloudAccounts(for: platform).first { $0.id == id }
    }

    @discardableResult
    public func saveCloudAccount(
        platform: CloudPlatform,
        credentials: CloudAccountCredentials,
        nickname: String,
        accountLabel: String = "",
        newAccount: Bool = false,
        explicitId: String? = nil,
        forcePrimary: Bool? = nil,
        remark: String? = nil,
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> CloudAccountRecord {
        var credentials = credentials
        if platform == .baidu {
            credentials.cookie = BaiduCookie.sanitize(credentials.cookie)
            guard credentials.isLoggedIn(for: platform) else {
                throw YunXError.invalidArgument("百度登录信息不完整，需要 BDUSS 和网盘域的 STOKEN")
            }
        }
        let existingList = try listCloudAccounts(for: platform)
        let primaryExisting = existingList.first

        let slot: AccountSlot
        if let explicitId {
            let match = existingList.first { $0.id == explicitId }
            let defaultPrimary = existingList.isEmpty ? true : (match?.metadata.isPrimary ?? false)
            slot = AccountSlot(
                id: explicitId,
                isPrimary: forcePrimary ?? defaultPrimary,
                remark: remark ?? match?.metadata.remark ?? ""
            )
        } else {
            let resolved = MultiAccountSlotPolicy.resolveAccountSlot(
                platform: platform.rawValue,
                existingId: primaryExisting?.id,
                existingIsPrimary: primaryExisting?.metadata.isPrimary ?? false,
                existingRemark: primaryExisting?.metadata.remark ?? "",
                newAccount: newAccount,
                nowMs: updatedAt
            )
            slot = AccountSlot(
                id: resolved.id,
                isPrimary: forcePrimary ?? resolved.isPrimary,
                remark: remark ?? resolved.remark
            )
        }

        let meta = CloudAccountMetadata(
            id: slot.id,
            platform: platform,
            nickname: nickname,
            accountLabel: accountLabel.isEmpty ? credentials.account : accountLabel,
            authType: credentials.authType,
            updatedAt: updatedAt,
            isPrimary: slot.isPrimary,
            remark: slot.remark
        )

        try secretStore.writeCodable(credentials, forKey: cloudSecretKey(platform: platform, id: slot.id))
        try database.db.inTransaction {
            if meta.isPrimary {
                try database.db.execute(
                    "UPDATE cloud_account SET is_primary = 0 WHERE platform = ?;",
                    params: [.text(platform.rawValue)]
                )
            }
            try database.db.execute(
                """
                INSERT INTO cloud_account (id, platform, nickname, account_label, auth_type, updated_at, is_primary, remark)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(platform, id) DO UPDATE SET
                    nickname = excluded.nickname,
                    account_label = excluded.account_label,
                    auth_type = excluded.auth_type,
                    updated_at = excluded.updated_at,
                    is_primary = excluded.is_primary,
                    remark = excluded.remark;
                """,
                params: [
                    .text(meta.id),
                    .text(platform.rawValue),
                    .text(meta.nickname),
                    .text(meta.accountLabel),
                    .text(meta.authType),
                    .int(meta.updatedAt),
                    .int(meta.isPrimary ? 1 : 0),
                    .text(meta.remark)
                ]
            )
        }
        return CloudAccountRecord(metadata: meta, credentials: credentials)
    }

    public func setPrimaryCloudAccount(platform: CloudPlatform, id: String) throws {
        try database.db.execute(
            "UPDATE cloud_account SET is_primary = CASE WHEN id = ? THEN 1 ELSE 0 END WHERE platform = ?;",
            params: [.text(id), .text(platform.rawValue)]
        )
    }

    public func updateCloudRemark(platform: CloudPlatform, id: String, remark: String) throws {
        try database.db.execute(
            "UPDATE cloud_account SET remark = ? WHERE platform = ? AND id = ?;",
            params: [.text(remark), .text(platform.rawValue), .text(id)]
        )
    }

    public func deleteCloudAccount(platform: CloudPlatform, id: String) throws {
        try secretStore.delete(key: cloudSecretKey(platform: platform, id: id))
        try database.db.execute(
            "DELETE FROM cloud_account WHERE platform = ? AND id = ?;",
            params: [.text(platform.rawValue), .text(id)]
        )
        let remaining = try listCloudAccounts(for: platform)
        if !remaining.isEmpty && !remaining.contains(where: { $0.metadata.isPrimary }) {
            try setPrimaryCloudAccount(platform: platform, id: remaining[0].id)
        }
    }

    /// 供 TempTransferCoordinator 校验远端临时项所属账号是否仍然有效
    public func accountFingerprint(platform: CloudPlatform, id: String) throws -> String? {
        guard let record = try cloudAccount(platform: platform, id: id),
              record.credentials.isLoggedIn(for: platform) else {
            return nil
        }
        return HashAndCipher.sha256Hex(record.credentials.primarySecret(for: platform))
    }

    // MARK: - Video Accounts

    public func listVideoAccounts(for platform: VideoPlatform? = nil) throws -> [VideoAccountRecord] {
        let rows: [SQLiteRow]
        if let platform {
            rows = try database.db.query(
                "SELECT * FROM video_account WHERE platform = ? ORDER BY is_primary DESC, updated_at DESC;",
                params: [.text(platform.rawValue)]
            )
        } else {
            rows = try database.db.query("SELECT * FROM video_account ORDER BY platform ASC, is_primary DESC, updated_at DESC;")
        }
        return rows.compactMap { row in
            guard let p = VideoPlatform.from(name: row.string("platform")) else { return nil }
            let id = row.string("id")
            let cookie = (try? secretStore.readString(forKey: videoSecretKey(platform: p, id: id))) ?? ""
            return VideoAccountRecord(
                id: id,
                platform: p,
                cookie: cookie,
                nickname: row.string("nickname"),
                updatedAt: row.int64("updated_at"),
                isPrimary: row.bool("is_primary"),
                remark: row.string("remark")
            )
        }
    }

    public func activeVideoAccount(for platform: VideoPlatform) throws -> VideoAccountRecord? {
        try listVideoAccounts(for: platform).first
    }

    @discardableResult
    public func saveVideoAccount(
        platform: VideoPlatform,
        cookie: String,
        nickname: String,
        newAccount: Bool = false,
        explicitId: String? = nil,
        forcePrimary: Bool? = nil,
        remark: String? = nil,
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) throws -> VideoAccountRecord {
        let existingList = try listVideoAccounts(for: platform)
        let primary = existingList.first
        let slot: AccountSlot
        if let explicitId {
            let match = existingList.first { $0.id == explicitId }
            let defaultPrimary = existingList.isEmpty ? true : (match?.isPrimary ?? false)
            slot = AccountSlot(
                id: explicitId,
                isPrimary: forcePrimary ?? defaultPrimary,
                remark: remark ?? match?.remark ?? ""
            )
        } else {
            let resolved = MultiAccountSlotPolicy.resolveAccountSlot(
                platform: platform.rawValue,
                existingId: primary?.id,
                existingIsPrimary: primary?.isPrimary ?? false,
                existingRemark: primary?.remark ?? "",
                newAccount: newAccount,
                nowMs: updatedAt
            )
            slot = AccountSlot(
                id: resolved.id,
                isPrimary: forcePrimary ?? resolved.isPrimary,
                remark: remark ?? resolved.remark
            )
        }

        try secretStore.writeString(cookie, forKey: videoSecretKey(platform: platform, id: slot.id))
        try database.db.inTransaction {
            if slot.isPrimary {
                try database.db.execute(
                    "UPDATE video_account SET is_primary = 0 WHERE platform = ?;",
                    params: [.text(platform.rawValue)]
                )
            }
            try database.db.execute(
                """
                INSERT INTO video_account (id, platform, nickname, updated_at, is_primary, remark)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(platform, id) DO UPDATE SET
                    nickname = excluded.nickname,
                    updated_at = excluded.updated_at,
                    is_primary = excluded.is_primary,
                    remark = excluded.remark;
                """,
                params: [
                    .text(slot.id),
                    .text(platform.rawValue),
                    .text(nickname),
                    .int(updatedAt),
                    .int(slot.isPrimary ? 1 : 0),
                    .text(slot.remark)
                ]
            )
        }
        return VideoAccountRecord(
            id: slot.id,
            platform: platform,
            cookie: cookie,
            nickname: nickname,
            updatedAt: updatedAt,
            isPrimary: slot.isPrimary,
            remark: slot.remark
        )
    }

    public func setPrimaryVideoAccount(platform: VideoPlatform, id: String) throws {
        try database.db.execute(
            "UPDATE video_account SET is_primary = CASE WHEN id = ? THEN 1 ELSE 0 END WHERE platform = ?;",
            params: [.text(id), .text(platform.rawValue)]
        )
    }

    public func updateVideoRemark(platform: VideoPlatform, id: String, remark: String) throws {
        try database.db.execute(
            "UPDATE video_account SET remark = ? WHERE platform = ? AND id = ?;",
            params: [.text(remark), .text(platform.rawValue), .text(id)]
        )
    }

    public func deleteVideoAccount(platform: VideoPlatform, id: String) throws {
        try secretStore.delete(key: videoSecretKey(platform: platform, id: id))
        try database.db.execute(
            "DELETE FROM video_account WHERE platform = ? AND id = ?;",
            params: [.text(platform.rawValue), .text(id)]
        )
        let remaining = try listVideoAccounts(for: platform)
        if !remaining.isEmpty && !remaining.contains(where: { $0.isPrimary }) {
            try setPrimaryVideoAccount(platform: platform, id: remaining[0].id)
        }
    }

    // MARK: - GitHub Token

    public func githubToken() -> String? {
        guard let raw = try? secretStore.readString(forKey: "github:token") else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public func setGitHubToken(_ token: String?) throws {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            try secretStore.delete(key: "github:token")
        } else {
            try secretStore.writeString(trimmed, forKey: "github:token")
        }
    }

    // MARK: - Persistent Device Identifiers

    public func persistentDeviceId(key: String, byteCount: Int = 16) -> String {
        let fullKey = "device:\(key)"
        if let existing = try? secretStore.readString(forKey: fullKey), !existing.isEmpty {
            return existing
        }
        let generated = HashAndCipher.randomHexLower(byteCount: byteCount)
        try? secretStore.writeString(generated, forKey: fullKey)
        return generated
    }
}
