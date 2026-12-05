import XCTest
@testable import YunXCore
import CryptoKit
import CommonCrypto

final class AuthBackupTests: XCTestCase {

    private func makeStore() throws -> (YunXDatabase, InMemorySecretStore, AccountStore) {
        let db = try YunXDatabase(path: ":memory:")
        let secrets = InMemorySecretStore()
        let store = AccountStore(database: db, secretStore: secrets)
        return (db, secrets, store)
    }

    /// 构造合成 Android V1 加密备份（YUNX_AUTH_V1 + 10,000 PBKDF2 + AES-GCM）
    private func encryptV1(plaintext: String, password: String) throws -> String {
        let salt = HashAndCipher.randomBytes(count: 16)
        let iv = HashAndCipher.randomBytes(count: 12)
        let keyData = try HashAndCipher.pbkdf2HmacSha256(
            password: password,
            salt: salt,
            iterations: AuthCrypto.iterationsV1,
            keyLength: AuthCrypto.keyLength
        )
        let sealed = try AES.GCM.seal(Data(plaintext.utf8), using: SymmetricKey(data: keyData), nonce: try AES.GCM.Nonce(data: iv))
        var out = Data()
        out.append(AuthCrypto.magicV1)
        out.append(salt)
        out.append(iv)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out.base64EncodedString()
    }

    func testV1AndV2RoundTripAndErrorHandling() throws {
        let sampleJson = """
        {
          "app": "yunx_auth_backup",
          "version": 1,
          "exportedAt": 1760000000000,
          "accounts": [
            {
              "platform": "quark",
              "cookie": "__pus=abc; __puus=xyz",
              "nickname": "测试夸克",
              "updatedAt": 1760000000123
            }
          ]
        }
        """
        let v1Encoded = try encryptV1(plaintext: sampleJson, password: "password123")
        XCTAssertTrue(AuthCrypto.isEncrypted(v1Encoded))
        let decryptedV1 = try AuthCrypto.decrypt(v1Encoded, password: "password123")
        XCTAssertEqual(decryptedV1, sampleJson)

        let v2Encoded = try AuthCrypto.encrypt(sampleJson, password: "password456")
        XCTAssertTrue(AuthCrypto.isEncrypted(v2Encoded))
        let rawV2 = Data(base64Encoded: v2Encoded)!
        XCTAssertTrue(rawV2.starts(with: AuthCrypto.magicV2))
        XCTAssertEqual(try AuthCrypto.decrypt(v2Encoded, password: "password456"), sampleJson)

        // 错误口令必须抛错
        XCTAssertThrowsError(try AuthCrypto.decrypt(v2Encoded, password: "wrongpass"))
        XCTAssertThrowsError(try AuthCrypto.decrypt(v1Encoded, password: "wrongpass"))

        // 损坏与截断数据必须抛错
        XCTAssertThrowsError(try AuthCrypto.decrypt("not-base64!!!", password: "password456"))
        XCTAssertFalse(AuthCrypto.isEncrypted("{\"app\":\"yunx_auth_backup\"}"))
        let truncated = Data(rawV2.prefix(30)).base64EncodedString()
        XCTAssertThrowsError(try AuthCrypto.decrypt(truncated, password: "password456"))
    }

    func testImportV1V2MultiAccountGitHubAndPreservesExistingOnFailure() throws {
        let (_, _, accountStore) = try makeStore()
        // 预先存在可用账号
        try accountStore.saveCloudAccount(
            platform: .quark,
            credentials: CloudAccountCredentials(cookie: "__pus=old; __puus=old"),
            nickname: "原有夸克"
        )
        try accountStore.setGitHubToken("ghp_existing_token")

        let backup = AuthBackupManager(accountStore: accountStore)

        // 失败的解密绝不能影响已有账号
        let v2Bad = try AuthCrypto.encrypt("{\"app\":\"yunx_auth_backup\"}", password: "goodpassword")
        XCTAssertThrowsError(try backup.inspectBackup(rawContent: v2Bad, password: "badpassword"))
        XCTAssertEqual(try accountStore.activeCloudAccount(for: .quark)?.metadata.nickname, "原有夸克")
        XCTAssertEqual(accountStore.githubToken(), "ghp_existing_token")

        // 完整 Android 格式备份（混合网盘、多视频账号、GitHub Token）
        let androidJson = """
        {
          "app": "yunx_auth_backup",
          "version": 1,
          "exportedAt": 1760000001000,
          "githubToken": "ghp_new_imported_token",
          "accounts": [
            {
              "platform": "quark",
              "cookie": "__pus=new; __puus=new",
              "nickname": "新夸克",
              "updatedAt": 1760000002000
            },
            {
              "platform": "xunlei",
              "accessToken": "xl_acc",
              "refreshToken": "xl_ref",
              "deviceId": "0123456789abcdef0123456789abcdef",
              "captchaToken": "cap_tok",
              "nickname": "迅雷号",
              "authType": "webToken",
              "updatedAt": 1760000002000
            },
            {
              "platform": "ilanzou",
              "appToken": "ilz_tok:123",
              "uuid": "uuid_1",
              "account": "13800000000",
              "password": "secret",
              "userId": "9988",
              "nickname": "优享号"
            },
            {
              "platform": "video:BILIBILI",
              "id": "BILIBILI",
              "cookie": "SESSDATA=abc; bili_jct=def",
              "nickname": "B站主号",
              "isPrimary": true,
              "remark": "主力",
              "updatedAt": 1760000002000
            },
            {
              "platform": "video:BILIBILI",
              "id": "BILIBILI-2",
              "cookie": "SESSDATA=ghi",
              "nickname": "B站小号",
              "isPrimary": false,
              "remark": "备用",
              "updatedAt": 1760000003000
            },
            {
              "platform": "video:PIXIV",
              "id": "PIXIV",
              "cookie": "PHPSESSID=12345_xyz",
              "nickname": "P站号",
              "isPrimary": true,
              "remark": ""
            }
          ]
        }
        """
        let encryptedV1 = try encryptV1(plaintext: androidJson, password: "backup_pass_1")
        let preview = try backup.inspectBackup(rawContent: encryptedV1, password: "backup_pass_1")
        XCTAssertTrue(preview.wasEncrypted)
        XCTAssertEqual(preview.cloudEntries.count, 3)
        XCTAssertEqual(preview.videoEntries.count, 3)
        XCTAssertEqual(preview.githubToken, "ghp_new_imported_token")
        XCTAssertTrue(preview.hasGitHubConflict)
        XCTAssertTrue(preview.cloudEntries.first(where: { $0.platform == .quark })?.hasConflict ?? false)

        // 按「添加为辅助账号」导入：原有夸克保持为主账号，新夸克作为第二账号
        let result = try backup.applyImport(preview: preview, strategy: .addAsSecondary)
        XCTAssertEqual(result.importedCloudCount, 3)
        XCTAssertEqual(result.importedVideoCount, 3)
        XCTAssertTrue(result.importedGitHubToken)

        let quarkAccounts = try accountStore.listCloudAccounts(for: .quark)
        XCTAssertEqual(quarkAccounts.count, 2)
        XCTAssertEqual(quarkAccounts.first?.metadata.nickname, "原有夸克")
        XCTAssertEqual(try accountStore.activeCloudAccount(for: .xunlei)?.credentials.authType, "webToken")
        XCTAssertEqual(try accountStore.activeCloudAccount(for: .ilanzou)?.credentials.userId, "9988")
        XCTAssertEqual(try accountStore.listVideoAccounts(for: .bilibili).count, 2)
        XCTAssertEqual(accountStore.githubToken(), "ghp_new_imported_token")

        // 导出再重新导入验证闭环
        let reexported = try backup.exportEncrypted(password: "mac_export_99")
        let roundTripPreview = try backup.inspectBackup(rawContent: reexported, password: "mac_export_99")
        XCTAssertEqual(roundTripPreview.cloudEntries.count, 3)
        XCTAssertEqual(roundTripPreview.videoEntries.count, 3)
        XCTAssertEqual(roundTripPreview.githubToken, "ghp_new_imported_token")
    }
}
