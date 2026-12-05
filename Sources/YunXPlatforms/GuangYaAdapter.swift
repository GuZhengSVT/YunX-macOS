// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (GuangYaApi.kt / GuangYaConstants.kt)

import Foundation
import YunXCore
import YunXEngine

public struct GuangYaSmsChallenge: Sendable {
    public let verificationId: String
    public let isUser: Bool
    public let expiresIn: Int
}

public final class GuangYaAdapter: CloudDriveAdapter, @unchecked Sendable {
    public static let clientId = "aMe-8VSlkrbQXpUR"
    public static let apiBase = "https://api.guangyapan.com"
    public static let accountBase = "https://account.guangyapan.com"
    public static let webSite = "https://www.guangyapan.com"
    public static let webUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    public static let tempRootFolderPrefix = "AsterLink临时转存_"

    public let platform: CloudPlatform = .guangya
    public let rootFolderId = ""
    public let supportsGuestBrowse = true
    public let supportsGuestDownload = true
    public let supportsSaveToCloud = true
    public let supportsCreateShare = true
    public let passcodeMode: PasscodeMode = .optional
    public let supportsMultiSourceDownload = false

    private let httpClient: HTTPClient
    private let accountStore: AccountStore
    private let tempCoordinator: TempTransferCoordinator?

    public init(
        httpClient: HTTPClient = .shared,
        accountStore: AccountStore,
        tempCoordinator: TempTransferCoordinator? = nil
    ) {
        self.httpClient = httpClient
        self.accountStore = accountStore
        self.tempCoordinator = tempCoordinator
    }

    public func deviceFingerprint(explicitDeviceId: String = "", explicitDeviceSign: String = "") -> (deviceId: String, deviceSign: String) {
        let devId = explicitDeviceId.isEmpty
            ? accountStore.persistentDeviceId(key: "guangya_device_id", byteCount: 16)
            : explicitDeviceId
        let devSign: String
        if !explicitDeviceSign.isEmpty {
            devSign = explicitDeviceSign
        } else {
            let tail = accountStore.persistentDeviceId(key: "guangya_device_sign_tail", byteCount: 16)
            devSign = "wdi10.\(devId)\(tail)"
        }
        return (devId, devSign)
    }

    private static func newTraceparent() -> String {
        "\(HashAndCipher.randomHexLower(byteCount: 16))"
            .replacingOccurrences(of: "", with: "") // 保持可读结构
            .isEmpty ? "" : "00-\(HashAndCipher.randomHexLower(byteCount: 16))-\(HashAndCipher.randomHexLower(byteCount: 8))-01"
    }

    // MARK: - 登录流程（密码 & 短信）

    public func signInWithPassword(username: String, password: String) async throws -> CloudAccountCredentials {
        let normalized = Self.normalizeAccount(username)
        let fp = deviceFingerprint()
        let meta = Self.metaFor(normalized)
        var captchaToken = try await initCaptcha(device: fp, meta: meta, action: "POST:/v1/auth/signin").token
        for attempt in 0..<3 {
            var headers = accountHeaders(device: fp, token: nil)
            if let captchaToken, !captchaToken.isEmpty {
                headers["X-Captcha-Token"] = captchaToken
            }
            let resp = try await httpClient.postJson(
                URL(string: "\(Self.accountBase)/v1/auth/signin")!,
                headers: headers,
                jsonObject: [
                    "client_id": Self.clientId,
                    "username": normalized,
                    "password": password
                ]
            )
            let json = try resp.jsonObject()
            let code = PlatformHelpers.jsonString(json["code"])
            let err = PlatformHelpers.jsonString(json["error"])
            if code == "captcha_required" || err == "captcha_required" || code == "captcha_invalid" || err == "captcha_invalid" {
                if attempt >= 2 {
                    throw YunXError.server(code: "CAPTCHA", message: "光鸭人机验证多次失败，请稍后重试")
                }
                captchaToken = try await initCaptcha(device: fp, meta: meta, action: "POST:/v1/auth/signin").token
                continue
            }
            try ensureAccountSuccess(json, fallback: "光鸭云盘登录失败")
            return try parseTokens(json, accountName: normalized, device: fp)
        }
        throw YunXError.server(code: "SIGNIN", message: "光鸭登录失败")
    }

    public func sendSmsCode(phoneNumber: String) async throws -> GuangYaSmsChallenge {
        let fp = deviceFingerprint()
        let meta: [String: Any] = ["phone_number": phoneNumber]
        var cap = try await initCaptcha(device: fp, meta: meta, action: "POST:/v1/auth/verification")
        if let capUrl = cap.url, !capUrl.isEmpty {
            throw YunXError.unsupported("光鸭本次发码要求网页人机验证，请使用网页登录")
        }
        for attempt in 0..<3 {
            var headers = accountHeaders(device: fp, token: nil)
            headers["X-Captcha-Token"] = cap.token ?? ""
            let resp = try await httpClient.postJson(
                URL(string: "\(Self.accountBase)/v1/auth/verification")!,
                headers: headers,
                jsonObject: [
                    "client_id": Self.clientId,
                    "phone_number": phoneNumber,
                    "target": "ANY"
                ]
            )
            let json = try resp.jsonObject()
            let code = PlatformHelpers.jsonString(json["code"])
            let err = PlatformHelpers.jsonString(json["error"])
            if code == "captcha_required" || err == "captcha_required" || code == "captcha_invalid" || err == "captcha_invalid" {
                if attempt >= 2 { throw YunXError.server(code: "CAPTCHA", message: "光鸭发码人机验证失败") }
                cap = try await initCaptcha(device: fp, meta: meta, action: "POST:/v1/auth/verification")
                if let capUrl = cap.url, !capUrl.isEmpty {
                    throw YunXError.unsupported("光鸭本次发码要求网页人机验证，请使用网页登录")
                }
                continue
            }
            try ensureAccountSuccess(json, fallback: "光鸭发送短信失败")
            let data = (json["data"] as? [String: Any]) ?? json
            let verId = PlatformHelpers.jsonString(data["verification_id"])
            guard !verId.isEmpty else {
                throw YunXError.server(code: "SMS", message: "发送短信过于频繁或未返回 verification_id")
            }
            return GuangYaSmsChallenge(
                verificationId: verId,
                isUser: PlatformHelpers.jsonBool(data["is_user"]),
                expiresIn: max(1, min(1800, PlatformHelpers.jsonInt(data["expires_in"] ?? 600)))
            )
        }
        throw YunXError.server(code: "SMS", message: "发送短信失败")
    }

    public func verifyAndSmsLogin(
        phoneNumber: String,
        verificationId: String,
        smsCode: String,
        isUser: Bool
    ) async throws -> CloudAccountCredentials {
        let fp = deviceFingerprint()
        let verResp = try await httpClient.postJson(
            URL(string: "\(Self.accountBase)/v1/auth/verification/verify")!,
            headers: accountHeaders(device: fp, token: nil),
            jsonObject: [
                "client_id": Self.clientId,
                "verification_id": verificationId,
                "verification_code": smsCode
            ]
        )
        let verJson = try verResp.jsonObject()
        try ensureAccountSuccess(verJson, fallback: "短信验证码错误")
        let verData = (verJson["data"] as? [String: Any]) ?? verJson
        let verificationToken = PlatformHelpers.jsonString(verData["verification_token"])
        guard !verificationToken.isEmpty else {
            throw YunXError.server(code: "SMS", message: "未返回 verification_token")
        }

        if isUser {
            let resp = try await httpClient.postJson(
                URL(string: "\(Self.accountBase)/v1/auth/signin")!,
                headers: accountHeaders(device: fp, token: nil),
                jsonObject: [
                    "client_id": Self.clientId,
                    "username": phoneNumber,
                    "verification_code": smsCode,
                    "verification_token": verificationToken
                ]
            )
            let json = try resp.jsonObject()
            try ensureAccountSuccess(json, fallback: "短信登录失败")
            return try parseTokens(json, accountName: phoneNumber, device: fp)
        } else {
            let masked = phoneNumber.count >= 7
                ? "\(phoneNumber.prefix(3))****\(phoneNumber.suffix(4))"
                : "光鸭用户"
            let resp = try await httpClient.postJson(
                URL(string: "\(Self.accountBase)/v1/auth/signup")!,
                headers: accountHeaders(device: fp, token: nil),
                jsonObject: [
                    "client_id": Self.clientId,
                    "phone_number": phoneNumber,
                    "name": masked,
                    "verification_code": smsCode,
                    "verification_token": verificationToken
                ]
            )
            let json = try resp.jsonObject()
            try ensureAccountSuccess(json, fallback: "短信注册登录失败")
            return try parseTokens(json, accountName: phoneNumber, device: fp)
        }
    }

    // MARK: - 凭证验证与刷新

    public func validateCredentials(_ creds: CloudAccountCredentials) async throws -> String {
        let token = creds.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw YunXError.invalidArgument("光鸭云盘凭据缺少 access_token")
        }
        let fp = deviceFingerprint(explicitDeviceId: creds.deviceId, explicitDeviceSign: creds.deviceSign)
        let resp = try await httpClient.get(
            URL(string: "\(Self.accountBase)/v1/user/me")!,
            headers: accountHeaders(device: fp, token: token)
        )
        let json = try resp.jsonObject()
        guard resp.isSuccessful && isSuccess(json) else {
            throw YunXError.authExpired("光鸭云盘登录态已失效")
        }
        let nick = PlatformHelpers.jsonString(json["nickname"]).nilIfEmpty
            ?? PlatformHelpers.jsonString(json["nick_name"]).nilIfEmpty
            ?? PlatformHelpers.jsonString(json["name"]).nilIfEmpty
            ?? PlatformHelpers.jsonString(json["username"]).nilIfEmpty
            ?? "光鸭用户"
        return nick
    }

    public func refreshIfNeeded(_ account: CloudAccountRecord) async throws -> CloudAccountRecord {
        let creds = account.credentials
        guard !creds.refreshToken.isEmpty else { return account }
        let fp = deviceFingerprint(explicitDeviceId: creds.deviceId, explicitDeviceSign: creds.deviceSign)
        var headers = accountHeaders(device: fp, token: nil)
        headers["X-Action"] = "401"
        // 轻量 JWT exp 检查，提前 < 300s 刷新
        let exp = XunleiAdapter.jwtExp(creds.accessToken)
        let nowSec = Int64(Date().timeIntervalSince1970)
        if exp > 0 && exp - nowSec >= 300 {
            return account
        }
        if exp == 0 {
            // 若无法解析 JWT，先探活 /v1/user/me
            if let meResp = try? await httpClient.get(
                URL(string: "\(Self.accountBase)/v1/user/me")!,
                headers: accountHeaders(device: fp, token: creds.accessToken)
            ), meResp.isSuccessful, let meObj = try? meResp.jsonObject(), isSuccess(meObj) {
                return account
            }
        }
        guard let resp = try? await httpClient.postJson(
            URL(string: "\(Self.accountBase)/v1/auth/token")!,
            headers: headers,
            jsonObject: [
                "client_id": Self.clientId,
                "grant_type": "refresh_token",
                "refresh_token": creds.refreshToken
            ]
        ),
        let json = try? resp.jsonObject(),
        isSuccess(json),
        let newCreds = try? parseTokens(json, accountName: creds.account, device: fp) else {
            return account
        }
        var updated = creds
        updated.accessToken = newCreds.accessToken
        if !newCreds.refreshToken.isEmpty { updated.refreshToken = newCreds.refreshToken }
        updated.deviceId = fp.deviceId
        updated.deviceSign = fp.deviceSign
        if let saved = try? accountStore.saveCloudAccount(
            platform: .guangya,
            credentials: updated,
            nickname: account.metadata.nickname,
            accountLabel: account.metadata.accountLabel,
            explicitId: account.id
        ) {
            return saved
        }
        return account
    }

    // MARK: - 分享浏览与下载

    public func createShareSession(shareId: String, passcode: String, account: CloudAccountRecord?) async throws -> ShareSession {
        let tokenResp = try await businessPost(
            url: URL(string: "\(Self.apiBase)/userres/v1/get_share_access_token")!,
            bodyObj: ["shareId": shareId, "code": passcode],
            deviceId: account?.credentials.deviceId,
            token: nil
        )
        try checkBusiness(tokenResp, fallback: "获取光鸭分享访问令牌失败")
        let tokenData = (tokenResp["data"] as? [String: Any]) ?? tokenResp
        let shareToken = PlatformHelpers.jsonString(tokenData["accessToken"]).nilIfEmpty
            ?? PlatformHelpers.jsonString(tokenData["access_token"])
        guard !shareToken.isEmpty else {
            throw YunXError.server(code: "SHARE", message: "光鸭分享链接无效")
        }

        var title = "光鸭分享"
        if let sumResp = try? await businessPost(
            url: URL(string: "\(Self.apiBase)/userres/v1/get_share_summary")!,
            bodyObj: ["shareId": shareId],
            deviceId: account?.credentials.deviceId,
            token: nil
        ), isSuccess(sumResp) {
            let sd = (sumResp["data"] as? [String: Any]) ?? sumResp
            title = PlatformHelpers.jsonString(sd["title"]).nilIfEmpty
                ?? PlatformHelpers.jsonString(sd["shareName"]).nilIfEmpty
                ?? "光鸭分享"
        }

        return ShareSession(
            platform: .guangya,
            shareId: shareId,
            stoken: shareToken,
            title: title,
            passcode: passcode,
            isGuest: account == nil
        )
    }

    public func listShareFiles(session: ShareSession, dirId: String, account: CloudAccountRecord?) async throws -> [ShareFile] {
        var all = [ShareFile]()
        var seen = Set<String>()
        var cursor: String? = nil
        for _ in 0..<200 {
            var bodyObj: [String: Any] = [
                "parentId": dirId,
                "pageSize": 100,
                "orderBy": 0,
                "sortType": 0,
                "accessToken": session.stoken
            ]
            if let cursor, !cursor.isEmpty {
                bodyObj["cursor"] = Int64(cursor) ?? cursor
            }
            let json = try await businessPost(
                url: URL(string: "\(Self.apiBase)/userres/v1/get_share_page_files_list")!,
                bodyObj: bodyObj,
                deviceId: account?.credentials.deviceId,
                token: nil
            )
            try checkBusiness(json, fallback: "获取光鸭分享目录失败")
            guard let data = (json["data"] as? [String: Any]) ?? (json.isEmpty ? nil : json) else { break }
            let list = parseFileList(extractListArray(data))
            var fresh = 0
            for f in list where !f.fid.isEmpty && seen.insert(f.fid).inserted {
                all.append(f)
                fresh += 1
            }
            let next = PlatformHelpers.jsonString(data["cursor"])
            let hasMore: Bool
            if data["hasMore"] != nil {
                hasMore = PlatformHelpers.jsonBool(data["hasMore"])
            } else if data["total"] != nil {
                let total = PlatformHelpers.jsonInt64(data["total"])
                let offset = Int64(next) ?? Int64(all.count)
                hasMore = total > 0 && offset < total
            } else {
                hasMore = list.count >= 100 && !next.isEmpty
            }
            if !hasMore || fresh == 0 { break }
            cursor = next
        }
        return all
    }

    public func getShareDownloadLink(
        session: ShareSession,
        file: ShareFile,
        account: CloudAccountRecord?,
        preferNoSave: Bool
    ) async throws -> DownloadLink {
        let json = try await businessPost(
            url: URL(string: "\(Self.apiBase)/userres/v1/get_share_download_url")!,
            bodyObj: [
                "fileId": file.fid,
                "accessToken": session.stoken
            ],
            deviceId: account?.credentials.deviceId,
            token: nil
        )
        let code = PlatformHelpers.jsonString(json["code"])
        if code == "207" {
            guard let account else {
                throw YunXError.loginRequired("光鸭分享者限制了免登录下载，请先登录账号 (207)")
            }
            let fresh = try await refreshIfNeeded(account)
            return try await downloadRestrictedViaTempTransfer(session: session, file: file, account: fresh)
        }
        try checkBusiness(json, fallback: "获取光鸭分享直链失败")
        let data = (json["data"] as? [String: Any]) ?? json
        let dlUrl = extractDownloadURL(data)
        guard !dlUrl.isEmpty else {
            throw YunXError.server(code: "NOLINK", message: "光鸭未返回可用下载地址")
        }
        let sz = Int64(PlatformHelpers.jsonString(data["size"])) ?? file.fsize
        return DownloadLink(
            fid: file.fid,
            filename: file.fname,
            downloadUrl: dlUrl,
            size: sz > 0 ? sz : file.fsize,
            headers: [
                "User-Agent": Self.webUserAgent,
                "Referer": "\(Self.webSite)/"
            ]
        )
    }

    public func cleanupTempObject(remoteObjectId: String, account: CloudAccountRecord) async -> RemoteCleanupOutcome {
        guard !remoteObjectId.isEmpty else { return .alreadyGone }
        do {
            try await delete(files: [ShareFile(fid: remoteObjectId, fname: "", isdir: true)], account: account)
            return .deleted
        } catch let err as YunXError {
            switch err {
            case .authExpired(let msg), .loginRequired(let msg):
                return .authOrOwnershipMismatch(msg)
            default:
                return .retryableFailure(err.localizedDescription)
            }
        } catch {
            return .retryableFailure(error.localizedDescription)
        }
    }

    public func saveFromShare(session: ShareSession, files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let fresh = try await refreshIfNeeded(account)
        let json = try await businessPost(
            url: URL(string: "\(Self.apiBase)/userres/v1/restore_share")!,
            bodyObj: [
                "accessToken": session.stoken,
                "fileIds": files.map(\.fid),
                "parentId": targetDirId
            ],
            deviceId: fresh.credentials.deviceId,
            token: fresh.credentials.accessToken
        )
        try checkBusiness(json, fallback: "光鸭转存分享失败")
        let taskId = PlatformHelpers.jsonString((json["data"] as? [String: Any])?["taskId"])
        if !taskId.isEmpty {
            try await waitTask(token: fresh.credentials.accessToken, deviceId: fresh.credentials.deviceId, taskId: taskId)
        }
    }

    // MARK: - 个人网盘管理

    public func listPersonalFiles(dirId: String, account: CloudAccountRecord) async throws -> [ShareFile] {
        let fresh = try await refreshIfNeeded(account)
        var all = [ShareFile]()
        var seen = Set<String>()
        for page in 0..<200 {
            let json = try await businessPost(
                url: URL(string: "\(Self.apiBase)/userres/v1/file/get_file_list")!,
                bodyObj: [
                    "parentId": dirId,
                    "pageSize": 100,
                    "orderBy": 0,
                    "sortType": 0,
                    "page": page
                ],
                deviceId: fresh.credentials.deviceId,
                token: fresh.credentials.accessToken
            )
            try checkBusiness(json, fallback: "获取光鸭个人目录失败")
            guard let data = (json["data"] as? [String: Any]) ?? (json.isEmpty ? nil : json) else { break }
            let list = parseFileList(extractListArray(data))
            if list.isEmpty { break }
            var added = 0
            for f in list where !f.fid.isEmpty && seen.insert(f.fid).inserted {
                all.append(f)
                added += 1
            }
            if added == 0 { break }
            let total = PlatformHelpers.jsonInt64(data["total"])
            if total > 0 && Int64(all.count) >= total { break }
            if total <= 0 && list.count < 100 { break }
        }
        return all
    }

    public func getPersonalDownloadLink(file: ShareFile, account: CloudAccountRecord) async throws -> DownloadLink {
        let fresh = try await refreshIfNeeded(account)
        let json = try await businessPost(
            url: URL(string: "\(Self.apiBase)/userres/v1/get_res_download_url")!,
            bodyObj: ["fileId": file.fid],
            deviceId: fresh.credentials.deviceId,
            token: fresh.credentials.accessToken
        )
        try checkBusiness(json, fallback: "获取光鸭个人直链失败")
        let data = (json["data"] as? [String: Any]) ?? json
        let dlUrl = extractDownloadURL(data)
        guard !dlUrl.isEmpty else {
            throw YunXError.server(code: "NOLINK", message: "光鸭未返回下载地址")
        }
        let sz = Int64(PlatformHelpers.jsonString(data["size"])) ?? file.fsize
        return DownloadLink(
            fid: file.fid,
            filename: file.fname,
            downloadUrl: dlUrl,
            size: sz > 0 ? sz : file.fsize,
            headers: [
                "User-Agent": Self.webUserAgent,
                "Referer": "\(Self.webSite)/"
            ]
        )
    }

    public func getQuota(account: CloudAccountRecord) async throws -> QuotaInfo {
        let fresh = try await refreshIfNeeded(account)
        let json = try await businessPost(
            url: URL(string: "\(Self.apiBase)/assets/v1/get_assets")!,
            bodyObj: [:],
            deviceId: fresh.credentials.deviceId,
            token: fresh.credentials.accessToken
        )
        try checkBusiness(json, fallback: "获取光鸭空间失败")
        let data = (json["data"] as? [String: Any]) ?? json
        let total = PlatformHelpers.jsonInt64(data["totalSpaceSize"])
        let used = PlatformHelpers.jsonInt64(data["usedSpaceSize"])
        return QuotaInfo(used: used, total: total)
    }

    public func createFolder(name: String, parentId: String, account: CloudAccountRecord) async throws -> String {
        let fresh = try await refreshIfNeeded(account)
        let json = try await businessPost(
            url: URL(string: "\(Self.apiBase)/userres/v1/file/create_dir")!,
            bodyObj: [
                "parentId": parentId,
                "dirName": name,
                "failIfNameExist": true
            ],
            deviceId: fresh.credentials.deviceId,
            token: fresh.credentials.accessToken
        )
        try checkBusiness(json, fallback: "光鸭新建文件夹失败")
        let data = (json["data"] as? [String: Any]) ?? json
        let fid = PlatformHelpers.jsonString(data["fileId"]).nilIfEmpty ?? PlatformHelpers.jsonString(data["id"])
        guard !fid.isEmpty else {
            throw YunXError.server(code: "MKDIR", message: "光鸭未返回新建目录 fileId")
        }
        return fid
    }

    public func rename(file: ShareFile, newName: String, account: CloudAccountRecord) async throws {
        let fresh = try await refreshIfNeeded(account)
        let json = try await businessPost(
            url: URL(string: "\(Self.apiBase)/userres/v1/file/rename")!,
            bodyObj: ["fileId": file.fid, "newName": newName],
            deviceId: fresh.credentials.deviceId,
            token: fresh.credentials.accessToken
        )
        try checkBusiness(json, fallback: "光鸭重命名失败")
        let taskId = PlatformHelpers.jsonString((json["data"] as? [String: Any])?["taskId"])
        if !taskId.isEmpty {
            try await waitTask(token: fresh.credentials.accessToken, deviceId: fresh.credentials.deviceId, taskId: taskId)
        }
    }

    public func move(files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let fresh = try await refreshIfNeeded(account)
        let json = try await businessPost(
            url: URL(string: "\(Self.apiBase)/userres/v1/file/move_file")!,
            bodyObj: ["fileIds": files.map(\.fid), "parentId": targetDirId],
            deviceId: fresh.credentials.deviceId,
            token: fresh.credentials.accessToken
        )
        try checkBusiness(json, fallback: "光鸭移动文件失败")
        let taskId = PlatformHelpers.jsonString((json["data"] as? [String: Any])?["taskId"])
        if !taskId.isEmpty {
            try await waitTask(token: fresh.credentials.accessToken, deviceId: fresh.credentials.deviceId, taskId: taskId)
        }
    }

    public func delete(files: [ShareFile], account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let fresh = try await refreshIfNeeded(account)
        let json = try await businessPost(
            url: URL(string: "\(Self.apiBase)/userres/v1/file/delete_file")!,
            bodyObj: ["fileIds": files.map(\.fid)],
            deviceId: fresh.credentials.deviceId,
            token: fresh.credentials.accessToken
        )
        try checkBusiness(json, fallback: "光鸭删除文件失败")
        let taskId = PlatformHelpers.jsonString((json["data"] as? [String: Any])?["taskId"])
        if !taskId.isEmpty {
            try await waitTask(token: fresh.credentials.accessToken, deviceId: fresh.credentials.deviceId, taskId: taskId)
        }
    }

    public func createShare(request: CloudShareCreateRequest, account: CloudAccountRecord) async throws -> ShareInfo {
        guard !request.files.isEmpty else {
            throw YunXError.invalidArgument("请选择要分享的文件")
        }
        let fresh = try await refreshIfNeeded(account)
        let expireDays = try ShareExpire.daysOrNull(request.expiredType) ?? 0
        let code = request.passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = request.title.isEmpty ? (request.files.first?.fname ?? "分享文件") : request.title
        let json = try await businessPost(
            url: URL(string: "\(Self.apiBase)/userres/v1/share_file")!,
            bodyObj: [
                "fileIds": request.files.map(\.fid),
                "title": title,
                "validateDuration": expireDays,
                "shareType": code.isEmpty ? 0 : 1,
                "code": code,
                "autoFillCode": false,
                "trafficLimit": "0",
                "maxRestoreCount": 0,
                "downloadType": 1
            ],
            deviceId: fresh.credentials.deviceId,
            token: fresh.credentials.accessToken
        )
        try checkBusiness(json, fallback: "光鸭创建分享失败")
        let data = (json["data"] as? [String: Any]) ?? json
        let shareId = PlatformHelpers.jsonString(data["shareId"]).nilIfEmpty ?? PlatformHelpers.jsonString(data["id"])
        let shareUrl = PlatformHelpers.jsonString(data["shareUrl"]).nilIfEmpty ?? "\(Self.webSite)/s/\(shareId)"
        guard !shareUrl.isEmpty else {
            throw YunXError.server(code: "SHARE", message: "光鸭未返回分享链接")
        }
        let realCode = PlatformHelpers.jsonString(data["code"]).nilIfEmpty ?? code
        return ShareInfo(shareUrl: shareUrl, passcode: realCode, pwdId: shareId, title: title, expiredType: request.expiredType)
    }

    public func upload(file: UploadSource, io: UploadIo, parentId: String, account: CloudAccountRecord) async throws {
        let fresh = try await refreshIfNeeded(account)
        io.progress(.preparing)
        let md5 = try io.digest(.md5)
        let json = try await businessPost(
            url: URL(string: "\(Self.apiBase)/nd.bizuserres.s/v1/get_res_center_token")!,
            bodyObj: [
                "capacity": 2,
                "name": file.name,
                "parentId": parentId,
                "res": ["fileSize": file.size, "md5": md5]
            ],
            deviceId: fresh.credentials.deviceId,
            token: fresh.credentials.accessToken
        )
        let code = PlatformHelpers.jsonString(json["code"])
        if code != "156" {
            try checkBusiness(json, fallback: "光鸭获取上传凭证失败")
        }
        let data = (json["data"] as? [String: Any]) ?? json
        let taskId = PlatformHelpers.jsonString(data["taskId"])
        guard !taskId.isEmpty else {
            throw YunXError.server(code: "UPLOAD", message: "光鸭未返回上传 taskId")
        }
        if code != "156" {
            let creds = data["creds"] as? [String: Any]
            func credField(_ k: String) -> String {
                PlatformHelpers.jsonString(data[k]).nilIfEmpty ?? PlatformHelpers.jsonString(creds?[k])
            }
            try await io.ossMultipart(
                endpoint: PlatformHelpers.jsonString(data["fullEndPoint"]).nilIfEmpty ?? PlatformHelpers.jsonString(data["endPoint"]),
                bucket: PlatformHelpers.jsonString(data["bucketName"]),
                objectKey: PlatformHelpers.jsonString(data["objectPath"]),
                accessKey: credField("accessKeyID").nilIfEmpty ?? credField("accessKeyId"),
                secretKey: credField("secretAccessKey"),
                securityToken: credField("sessionToken")
            )
        }
        io.progress(.finishing, sent: file.size)
        for _ in 0..<180 {
            try io.checkAlive()
            let stJson = try await businessPost(
                url: URL(string: "\(Self.apiBase)/nd.bizuserres.s/v1/file/get_info_by_task_id")!,
                bodyObj: ["taskId": taskId],
                deviceId: fresh.credentials.deviceId,
                token: fresh.credentials.accessToken
            )
            let fileId = PlatformHelpers.jsonString((stJson["data"] as? [String: Any])?["fileId"])
            if !fileId.isEmpty { return }
            let stCode = PlatformHelpers.jsonString(stJson["code"])
            let pending: Set<String> = ["145", "146", "147", "155", "163"]
            if !stCode.isEmpty && stCode != "0" && !pending.contains(stCode) {
                try checkBusiness(stJson, fallback: "光鸭上传结果查询失败")
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw YunXError.server(code: "UPLOAD_TIMEOUT", message: "光鸭上传后服务端校验超时")
    }

    public func downloadHeaders(link: DownloadLink, account: CloudAccountRecord?) -> [String: String] {
        [
            "User-Agent": Self.webUserAgent,
            "Referer": "\(Self.webSite)/"
        ]
    }

    // MARK: - 内部实现

    private func downloadRestrictedViaTempTransfer(
        session: ShareSession,
        file: ShareFile,
        account: CloudAccountRecord
    ) async throws -> DownloadLink {
        let fp = (try? accountStore.accountFingerprint(platform: .guangya, id: account.id))
            ?? HashAndCipher.sha256Hex(account.credentials.accessToken)
        let tempId = try tempCoordinator?.registerPreparing(
            platform: .guangya,
            accountId: account.id,
            accountFingerprint: fp,
            operationId: UUID().uuidString,
            displayName: file.fname,
            ownership: .yunxTemp,
            cleanupTiming: .afterDownload
        )
        let dirName = "\(Self.tempRootFolderPrefix)\(UUID().uuidString.prefix(8))"
        let tempDirId = try await createFolder(name: dirName, parentId: "", account: account)

        if let tempId {
            try? tempCoordinator?.attachRemoteObject(id: tempId, remoteObjectId: tempDirId, remoteParentId: "", usageState: .preparing)
        }

        do {
            try await saveFromShare(session: session, files: [file], targetDirId: tempDirId, account: account)
            var copied: ShareFile?
            for _ in 0..<8 {
                let items = try await listPersonalFiles(dirId: tempDirId, account: account)
                if let hit = items.first(where: { !$0.isdir && ($0.fname == file.fname || items.count == 1) }) {
                    copied = hit
                    break
                }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            guard let targetFile = copied else {
                throw YunXError.server(code: "RESTORE", message: "光鸭受限分享转存后未找到文件")
            }
            let personalLink = try await getPersonalDownloadLink(file: targetFile, account: account)
            return DownloadLink(
                fid: file.fid,
                filename: file.fname,
                downloadUrl: personalLink.downloadUrl,
                size: personalLink.size > 0 ? personalLink.size : file.fsize,
                cleanupDirFid: tempDirId,
                headers: personalLink.headers,
                tempTransferId: tempId
            )
        } catch {
            _ = await cleanupTempObject(remoteObjectId: tempDirId, account: account)
            if let tempId {
                try? tempCoordinator?.markImmediateCleanupOutcome(id: tempId, outcome: .deleted)
            }
            throw error
        }
    }

    private func waitTask(token: String, deviceId: String, taskId: String) async throws {
        try await Task.sleep(nanoseconds: 750_000_000)
        for _ in 0..<80 {
            let json = try await businessPost(
                url: URL(string: "\(Self.apiBase)/userres/v1/get_task_status")!,
                bodyObj: ["taskId": taskId],
                deviceId: deviceId,
                token: token
            )
            try checkBusiness(json, fallback: "光鸭任务查询失败")
            guard let data = json["data"] as? [String: Any] else {
                try await Task.sleep(nanoseconds: 750_000_000)
                continue
            }
            let status = PlatformHelpers.jsonInt(data["status"])
            let detail = data["detail"] as? [String: Any]
            let detailCode = PlatformHelpers.jsonInt(detail?["code"])
            if status == 2 && detailCode == 0 { return }
            if status == 3 || (status == 2 && detailCode != 0) {
                throw YunXError.server(code: String(detailCode), message: PlatformHelpers.jsonString(detail?["msg"]).nilIfEmpty ?? "光鸭异步操作失败")
            }
            try await Task.sleep(nanoseconds: 750_000_000)
        }
        throw YunXError.server(code: "TASK_TIMEOUT", message: "光鸭任务超时未完成")
    }

    private func initCaptcha(
        device: (deviceId: String, deviceSign: String),
        meta: [String: Any],
        action: String
    ) async throws -> (token: String?, url: String?) {
        let resp = try await httpClient.postJson(
            URL(string: "\(Self.accountBase)/v1/shield/captcha/init")!,
            headers: accountHeaders(device: device, token: nil),
            jsonObject: [
                "client_id": Self.clientId,
                "action": action,
                "device_id": device.deviceId,
                "captcha_token": "",
                "meta": meta
            ]
        )
        let json = try resp.jsonObject()
        return (
            token: PlatformHelpers.jsonString(json["captcha_token"]).nilIfEmpty,
            url: PlatformHelpers.jsonString(json["url"]).nilIfEmpty
        )
    }

    private func parseTokens(
        _ json: [String: Any],
        accountName: String,
        device: (deviceId: String, deviceSign: String)
    ) throws -> CloudAccountCredentials {
        let data = (json["data"] as? [String: Any]) ?? json
        let access = PlatformHelpers.jsonString(data["access_token"]).nilIfEmpty ?? PlatformHelpers.jsonString(data["accessToken"])
        guard !access.isEmpty else {
            throw YunXError.server(code: "TOKEN", message: "光鸭登录响应缺少 access_token")
        }
        let refresh = PlatformHelpers.jsonString(data["refresh_token"]).nilIfEmpty ?? PlatformHelpers.jsonString(data["refreshToken"])
        return CloudAccountCredentials(
            accessToken: access,
            refreshToken: refresh,
            deviceId: device.deviceId,
            deviceSign: device.deviceSign,
            account: accountName
        )
    }

    private func businessPost(
        url: URL,
        bodyObj: [String: Any],
        deviceId: String?,
        token: String?
    ) async throws -> [String: Any] {
        let did = deviceId?.nilIfEmpty ?? deviceFingerprint().deviceId
        var headers: [String: String] = [
            "Accept": "application/json, text/plain, */*",
            "Content-Type": "application/json",
            "User-Agent": Self.webUserAgent,
            "Origin": Self.webSite,
            "Referer": "\(Self.webSite)/",
            "dt": "4",
            "traceparent": Self.newTraceparent(),
            "did": did
        ]
        if let token, !token.isEmpty {
            headers["Authorization"] = "Bearer \(token)"
        }
        let resp = try await httpClient.postJson(url, headers: headers, jsonObject: bodyObj)
        return try resp.jsonObject()
    }

    private func accountHeaders(device: (deviceId: String, deviceSign: String), token: String?) -> [String: String] {
        var devId = device.deviceId
        if let dot = device.deviceSign.firstIndex(of: ".") {
            let after = String(device.deviceSign[device.deviceSign.index(after: dot)...])
            if after.count >= 32 { devId = String(after.prefix(32)) }
        }
        let encDevId = devId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? devId
        let encDevSign = device.deviceSign.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? device.deviceSign
        var headers: [String: String] = [
            "X-Client-Id": Self.clientId,
            "X-Client-Version": "0.0.1",
            "X-Device-Id": encDevId,
            "X-Device-Model": "chrome%2F131.0.0.0",
            "X-Device-Name": "PC-Chrome",
            "X-Device-Sign": encDevSign,
            "X-Os-Version": "Win32",
            "X-Platform-Version": "1",
            "X-Protocol-Version": "301",
            "X-Sdk-Version": "9.1.3",
            "Accept": "application/json, text/plain, */*",
            "Origin": Self.webSite,
            "Referer": "\(Self.webSite)/",
            "Accept-Language": "zh-CN",
            "User-Agent": Self.webUserAgent
        ]
        if let token, !token.isEmpty {
            headers["Authorization"] = "Bearer \(token)"
        }
        return headers
    }

    private func extractListArray(_ data: [String: Any]) -> [[String: Any]] {
        for key in ["list", "items", "files", "records", "content"] {
            if let arr = data[key] as? [[String: Any]] { return arr }
        }
        return []
    }

    private func parseFileList(_ arr: [[String: Any]]) -> [ShareFile] {
        let thumbHeaders = ["User-Agent": Self.webUserAgent, "Referer": "\(Self.webSite)/"]
        return arr.compactMap { item in
            let fid = firstNonEmpty([item["fileId"], item["file_id"], item["id"], item["resId"], item["resourceId"]])
            guard !fid.isEmpty else { return nil }
            let name = firstNonEmpty([item["fileName"], item["name"], item["filename"], item["dirName"], item["title"]])
            let size = Int64(firstNonEmpty([item["fileSize"], item["size"], item["file_size"]])) ?? 0
            let resType = PlatformHelpers.jsonString(item["resType"])
            let dirType = PlatformHelpers.jsonString(item["dirType"])
            let isDir: Bool
            if resType == "2" {
                isDir = true
            } else if resType == "1" {
                isDir = false
            } else {
                let t = PlatformHelpers.jsonString(item["type"]).lowercased()
                let ft = PlatformHelpers.jsonString(item["fileType"]).lowercased()
                let dirNames: Set<String> = ["folder", "dir", "directory", "0"]
                isDir = PlatformHelpers.jsonBool(item["isDir"])
                    || PlatformHelpers.jsonBool(item["isdir"])
                    || PlatformHelpers.jsonBool(item["dir"])
                    || PlatformHelpers.jsonBool(item["isFolder"])
                    || PlatformHelpers.jsonBool(item["folder"])
                    || !PlatformHelpers.jsonString(item["dirName"]).isEmpty
                    || dirNames.contains(t)
                    || dirNames.contains(ft)
                    || (!name.contains(".") && dirType == "1")
            }
            let thumb = FileThumbnail.make(url: item["thumbnail"] as? String, headers: thumbHeaders)
                ?? FileThumbnail.make(url: item["thumbnailUrl"] as? String, headers: thumbHeaders)
                ?? FileThumbnail.make(url: item["thumbnailURL"] as? String, headers: thumbHeaders)
                ?? FileThumbnail.make(url: item["cover"] as? String, headers: thumbHeaders)
            return ShareFile(
                fid: fid,
                fname: name,
                fsize: size,
                isdir: isDir,
                pdirFid: firstNonEmpty([item["parentId"], item["parentFileId"], item["parent_id"]]),
                fidToken: "",
                modifyTime: firstNonEmpty([item["updatedAt"], item["updateAt"], item["updated_at"], item["updateTime"], item["mtime"], item["createdAt"]]),
                thumbnail: thumb
            )
        }
    }

    private func extractDownloadURL(_ data: [String: Any]) -> String {
        firstNonEmpty([
            data["signedURL"], data["signedUrl"], data["downloadUrl"],
            data["download_url"], data["url"], data["cdnUrl"]
        ])
    }

    private func firstNonEmpty(_ values: [Any?]) -> String {
        for v in values {
            let s = PlatformHelpers.jsonString(v).trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { return s }
        }
        return ""
    }

    private func isSuccess(_ json: [String: Any]) -> Bool {
        if json["success"] != nil && !PlatformHelpers.jsonBool(json["success"]) { return false }
        if !PlatformHelpers.jsonString(json["error"]).isEmpty { return false }
        let code = PlatformHelpers.jsonString(json["code"])
        return code.isEmpty || code == "0"
    }

    private func ensureAccountSuccess(_ json: [String: Any], fallback: String) throws {
        if isSuccess(json) { return }
        let msg = firstNonEmpty([json["error_description"], json["msg"], json["message"], json["error"]])
        throw YunXError.server(code: PlatformHelpers.jsonString(json["code"]), message: msg.isEmpty ? fallback : msg)
    }

    private func checkBusiness(_ json: [String: Any], fallback: String) throws {
        if isSuccess(json) { return }
        let code = PlatformHelpers.jsonString(json["code"])
        switch code {
        case "209": throw YunXError.wrongPasscode("光鸭分享提取码错误 (209)")
        case "200", "201", "202": throw YunXError.server(code: code, message: "光鸭分享链接已失效或不存在 (\(code))")
        case "205", "206", "207", "504": throw YunXError.loginRequired("光鸭分享下载受限，需要登录或转存后下载 (\(code))")
        case "157": throw YunXError.server(code: code, message: "光鸭网盘空间不足 (157)")
        case "401": throw YunXError.authExpired("光鸭登录已过期 (401)")
        default:
            let msg = firstNonEmpty([json["msg"], json["message"], json["error_description"]])
            throw YunXError.server(code: code, message: msg.isEmpty ? fallback : msg)
        }
    }

    private static func normalizeAccount(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(of: #"^\+?86\s*1[3-9]\d{9}$"#, options: .regularExpression) != nil {
            return String(trimmed.suffix(11))
        }
        return trimmed
    }

    private static func metaFor(_ account: String) -> [String: Any] {
        if account.contains("@") {
            return ["email": account]
        }
        return ["phone_number": account]
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
