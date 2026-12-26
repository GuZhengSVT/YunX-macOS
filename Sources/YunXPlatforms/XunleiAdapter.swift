// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (XunleiApi.kt / XunleiConstants.kt / XunleiWebCredential.kt / XunleiKouling.kt)

import Foundation
import YunXCore
import YunXEngine

public struct XunleiLoginStep: Sendable {
    public let needSms: Bool
    public let sessionKey: String
    public let sessionId: String
    public let smsCreditKey: String
    public let smsToken: String
    public let nickname: String
    public let userId: String
    public let message: String
}

public final class XunleiAdapter: CloudDriveAdapter, @unchecked Sendable {
    public static let authBase = "https://xluser-ssl.xunlei.com"
    public static let panBase = "https://api-pan.xunlei.com"
    public static let appUserAgent =
        "ANDROID-com.xunlei.downloadprovider/8.31.0.9726 netWorkType/5G appid/40 " +
        "deviceName/Xiaomi_M2004j7ac deviceModel/M2004J7AC OSVersion/12 protocolVersion/301 " +
        "platformVersion/10 sdkVersion/512000 Oauth2Client/0.9 (Linux 4_14_186-perf-gddfs8vbb238b) (JAVA 0)"
    public static let webUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    public static let tempRootFolderName = "YunX临时转存"

    public let platform: CloudPlatform = .xunlei
    public let rootFolderId = ""
    public let supportsGuestBrowse = true
    public let supportsGuestDownload = false
    public let supportsSaveToCloud = true
    public let supportsCreateShare = true
    public let passcodeMode: PasscodeMode = .serverGenerated
    public let supportsMultiSourceDownload = false

    private struct TokenCacheEntry: Sendable {
        var accessToken: String
        var refreshToken: String
        var userId: String
        var captchaToken: String
        var captchaExpiresAtMs: Int64
    }

    private let httpClient: HTTPClient
    private let accountStore: AccountStore
    private let tempCoordinator: TempTransferCoordinator?
    private let cacheLock = LockedBox<[String: TokenCacheEntry]>([:])

    public init(
        httpClient: HTTPClient = .shared,
        accountStore: AccountStore,
        tempCoordinator: TempTransferCoordinator? = nil
    ) {
        self.httpClient = httpClient
        self.accountStore = accountStore
        self.tempCoordinator = tempCoordinator
    }

    public func deviceFingerprint() -> (deviceId: String, peerId: String, deviceSign: String) {
        let deviceId = accountStore.persistentDeviceId(key: "xunlei_device_id", byteCount: 16)
        let peerId = accountStore.persistentDeviceId(key: "xunlei_peer_id", byteCount: 16)
        let deviceSign = XunleiSigning.deviceSign(deviceId: deviceId)
        return (deviceId, peerId, deviceSign)
    }

    // MARK: - 凭证验证与刷新

    public func validateCredentials(_ creds: CloudAccountCredentials) async throws -> String {
        let at = creds.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !at.isEmpty else {
            throw YunXError.invalidArgument("迅雷凭据缺少 access_token")
        }
        let fp = deviceFingerprint()
        let deviceId = creds.deviceId.isEmpty ? fp.deviceId : creds.deviceId
        let tempAccount = CloudAccountRecord(
            metadata: CloudAccountMetadata(id: "verify_\(UUID().uuidString)", platform: .xunlei, authType: creds.authType),
            credentials: CloudAccountCredentials(
                accessToken: at,
                refreshToken: creds.refreshToken,
                deviceId: deviceId,
                deviceSign: creds.deviceSign.isEmpty ? fp.deviceSign : creds.deviceSign,
                captchaToken: creds.captchaToken,
                userId: creds.userId.isEmpty ? Self.jwtSub(at) : creds.userId,
                authType: creds.authType
            )
        )
        let obj = try await panCall(account: tempAccount, action: "GET:/drive/v1/about", anonymous: false) { captcha in
            try self.buildPanRequest(
                url: URL(string: "\(Self.panBase)/drive/v1/about")!,
                method: "GET",
                body: nil,
                accessToken: at,
                deviceId: deviceId,
                captchaToken: captcha
            )
        }
        let hasData = obj["data"] as? [String: Any] != nil
        let isAboutKind = (obj["kind"] as? String) == "drive#about"
        guard hasData || isAboutKind else {
            throw YunXError.authExpired("迅雷凭据校验失败，请重新登录")
        }
        let nick = (obj["nickname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return nick.isEmpty ? "迅雷用户" : nick
    }

    public func refreshIfNeeded(_ account: CloudAccountRecord) async throws -> CloudAccountRecord {
        let creds = account.credentials
        let fp = deviceFingerprint()
        let deviceId = creds.deviceId.isEmpty ? fp.deviceId : creds.deviceId
        let at = creds.accessToken
        let exp = Self.jwtExp(at)
        let nowSec = Int64(Date().timeIntervalSince1970)
        if exp > 0 && exp - nowSec < 300, !creds.refreshToken.isEmpty {
            if let (newAT, newRT) = await performRefreshToken(
                refreshToken: creds.refreshToken,
                deviceId: deviceId,
                authType: creds.authType
            ) {
                var updated = creds
                updated.accessToken = newAT
                if !newRT.isEmpty { updated.refreshToken = newRT }
                updated.deviceId = deviceId
                let sub = Self.jwtSub(newAT)
                if !sub.isEmpty { updated.userId = sub }
                if let saved = try? accountStore.saveCloudAccount(
                    platform: .xunlei,
                    credentials: updated,
                    nickname: account.metadata.nickname,
                    accountLabel: account.metadata.accountLabel,
                    explicitId: account.id
                ) {
                    updateCache(for: account.id, accessToken: newAT, refreshToken: updated.refreshToken, userId: updated.userId)
                    return saved
                }
            }
        }
        return account
    }

    // MARK: - 原生密码 / 短信登录流程（供 UI 登录面板调用）

    public func loginWithPassword(username: String, password: String, checkCode: String = "") async throws -> XunleiLoginStep {
        let fp = deviceFingerprint()
        var body = baseLoginBody(deviceId: fp.deviceId, peerId: fp.peerId, deviceSign: fp.deviceSign, clientVersion: "25.0.5.25", sdkVersion: "513006")
        body["userName"] = username
        body["passWord"] = password
        body["verifyKey"] = ""
        body["verifyCode"] = checkCode
        body["isMd5Pwd"] = "0"
        let resp = try await httpClient.postJson(
            URL(string: "\(Self.authBase)/xluser.core.login/v3/login")!,
            headers: [
                "User-Agent": "android-ok-http-client/xl-acc-sdk/version-5.1.3.513006",
                "Content-Type": "application/json"
            ],
            jsonObject: body
        )
        let obj = (try? resp.jsonObject()) ?? [:]
        return parseLoginStep(obj)
    }

    public func sendSms(mobile: String) async throws -> XunleiLoginStep {
        let fp = deviceFingerprint()
        var body = baseLoginBody(deviceId: fp.deviceId, peerId: fp.peerId, deviceSign: fp.deviceSign, clientVersion: XunleiSigning.appClientVersion, sdkVersion: "231500")
        body["mobile"] = mobile
        body["register"] = "0"
        let resp = try await httpClient.postJson(
            URL(string: "\(Self.authBase)/xluser.core.login/v3/sendsms")!,
            headers: [
                "User-Agent": "android-ok-http-client/xl-acc-sdk/version-5.0.12.512000",
                "Content-Type": "application/json"
            ],
            jsonObject: body
        )
        let obj = (try? resp.jsonObject()) ?? [:]
        return XunleiLoginStep(
            needSms: true,
            sessionKey: "",
            sessionId: "",
            smsCreditKey: PlatformHelpers.jsonString(obj["creditkey"]),
            smsToken: PlatformHelpers.jsonString(obj["token"]),
            nickname: "",
            userId: "",
            message: PlatformHelpers.jsonString(obj["errorDesc"]).nilIfEmpty ?? "短信验证码已发送"
        )
    }

    public func smsLogin(mobile: String, smsCode: String, creditKey: String, smsToken: String) async throws -> XunleiLoginStep {
        let fp = deviceFingerprint()
        var body = baseLoginBody(deviceId: fp.deviceId, peerId: fp.peerId, deviceSign: fp.deviceSign, clientVersion: XunleiSigning.appClientVersion, sdkVersion: "231500", creditKey: creditKey)
        body["mobile"] = mobile
        body["smsCode"] = smsCode
        body["token"] = smsToken
        body["register"] = "0"
        let resp = try await httpClient.postJson(
            URL(string: "\(Self.authBase)/xluser.core.login/v3/smslogin")!,
            headers: [
                "User-Agent": "android-ok-http-client/xl-acc-sdk/version-5.0.12.512000",
                "Content-Type": "application/json"
            ],
            jsonObject: body
        )
        let obj = (try? resp.jsonObject()) ?? [:]
        return parseLoginStep(obj)
    }

    public func exchangeToken(sessionId: String, username: String = "", userId: String = "") async throws -> CloudAccountCredentials {
        let fp = deviceFingerprint()
        let captcha = await initAppCaptcha(deviceId: fp.deviceId, action: "POST:/auth/signin/token", username: username, userId: userId, oldToken: "") ?? ""
        var headers: [String: String] = [
            "User-Agent": Self.appUserAgent,
            "Accept": "application/json;charset=UTF-8",
            "Content-Type": "application/json",
            "X-Client-Id": XunleiSigning.appClientId,
            "X-Device-Id": fp.deviceId,
            "X-Client-Version": XunleiSigning.appClientVersion
        ]
        if !captcha.isEmpty {
            headers["X-Captcha-Token"] = captcha
        }
        let resp = try await httpClient.postJson(
            URL(string: "\(Self.authBase)/v1/auth/signin/token")!,
            headers: headers,
            jsonObject: [
                "client_id": XunleiSigning.appClientId,
                "client_secret": XunleiSigning.appClientSecret,
                "provider": "access_end_point_token",
                "signin_token": sessionId
            ]
        )
        let obj = try resp.jsonObject()
        let at = PlatformHelpers.jsonString(obj["access_token"]).nilIfEmpty ?? PlatformHelpers.jsonString(obj["accessToken"])
        let rt = PlatformHelpers.jsonString(obj["refresh_token"]).nilIfEmpty ?? PlatformHelpers.jsonString(obj["refreshToken"])
        guard !at.isEmpty else {
            let msg = PlatformHelpers.jsonString(obj["error_description"]).nilIfEmpty
                ?? PlatformHelpers.jsonString(obj["message"]).nilIfEmpty
                ?? "换取迅雷访问令牌失败"
            throw YunXError.server(code: PlatformHelpers.jsonString(obj["error"]), message: msg)
        }
        let sub = Self.jwtSub(at)
        return CloudAccountCredentials(
            accessToken: at,
            refreshToken: rt,
            deviceId: fp.deviceId,
            deviceSign: fp.deviceSign,
            captchaToken: captcha,
            account: username,
            userId: sub.isEmpty ? userId : sub,
            authType: ""
        )
    }

    // MARK: - 迅雷中文口令解析

    public func resolveKouling(_ keyword: String) async throws -> String {
        let norm = XunleiKoulingDetector.normalize(keyword)
        guard let encoded = norm.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://api-shoulei-ssl.xunlei.com/xlppc.searcher.api/jump?word=\(encoded)") else {
            throw YunXError.invalidArgument("迅雷口令格式无效")
        }
        let resp = try await httpClient.get(url, headers: [
            "User-Agent": "Thunder/8.31.0.9726 (iPhone; iOS 17.0; Scale/3.00)",
            "Accept": "*/*",
            "Origin": "https://sl-m-ssl.xunlei.com",
            "Referer": "https://sl-m-ssl.xunlei.com/",
            "Accept-Language": "zh-CN"
        ])
        guard resp.isSuccessful else {
            if (500...599).contains(resp.statusCode) {
                throw YunXError.network("迅雷口令解析服务暂时不可用，请稍后重试")
            }
            throw YunXError.server(code: "HTTP \(resp.statusCode)", message: "迅雷口令解析失败 (HTTP \(resp.statusCode))")
        }
        let json = try resp.jsonObject()
        let koulingType = PlatformHelpers.jsonString((json["ext"] as? [String: Any])?["kouling_type"])
        guard koulingType == "share_page",
              let shareUrl = XunleiKoulingDetector.shareUrlFromLocation(PlatformHelpers.jsonString(json["location"])) else {
            throw YunXError.unsupported("未找到该迅雷口令对应的分享链接: \(keyword)")
        }
        return shareUrl
    }

    // MARK: - 分享浏览与下载

    public func createShareSession(shareId: String, passcode: String, account: CloudAccountRecord?) async throws -> ShareSession {
        let effectiveAccount = try await effectiveRefreshedAccount(account)
        let first = try await fetchSharePage(shareId: shareId, passcode: passcode, account: effectiveAccount, pageToken: "")
        return ShareSession(
            platform: .xunlei,
            shareId: shareId,
            stoken: first.passCodeToken,
            title: first.title.isEmpty ? "迅雷分享" : first.title,
            passcode: passcode,
            isGuest: effectiveAccount == nil
        )
    }

    public func listShareFiles(session: ShareSession, dirId: String, account: CloudAccountRecord?) async throws -> [ShareFile] {
        let effectiveAccount = try await effectiveRefreshedAccount(account)
        var all = [ShareFile]()
        var seen = Set<String>()
        var pageToken = ""
        for _ in 0..<100 {
            if dirId.isEmpty {
                let page = try await fetchSharePage(shareId: session.shareId, passcode: session.passcode, account: effectiveAccount, pageToken: pageToken)
                for f in page.files where !f.fid.isEmpty && seen.insert(f.fid).inserted {
                    all.append(f)
                }
                if page.nextPageToken.isEmpty || page.nextPageToken == pageToken { break }
                pageToken = page.nextPageToken
            } else {
                let page = try await fetchShareDetailPage(
                    shareId: session.shareId,
                    parentId: dirId,
                    passCodeToken: session.stoken,
                    account: effectiveAccount,
                    pageToken: pageToken
                )
                for f in page.files where !f.fid.isEmpty && seen.insert(f.fid).inserted {
                    all.append(f)
                }
                if page.nextPageToken.isEmpty || page.nextPageToken == pageToken { break }
                pageToken = page.nextPageToken
            }
        }
        return all
    }

    public func getShareDownloadLink(
        session: ShareSession,
        file: ShareFile,
        account: CloudAccountRecord?,
        preferNoSave: Bool
    ) async throws -> DownloadLink {
        guard let account else {
            throw YunXError.loginRequired("迅雷分享下载需要先登录迅雷账号")
        }
        let fresh = try await refreshIfNeeded(account)
        let fpStr = (try? accountStore.accountFingerprint(platform: .xunlei, id: fresh.id))
            ?? HashAndCipher.sha256Hex(fresh.credentials.accessToken)

        let tempRoot = try await ensureTempDir(account: fresh)
        let tempId = try tempCoordinator?.registerPreparing(
            platform: .xunlei,
            accountId: fresh.id,
            accountFingerprint: fpStr,
            operationId: UUID().uuidString,
            displayName: file.fname,
            ownership: .yunxTemp,
            cleanupTiming: .immediateAfterLink
        )

        let restoredId = try await restoreFromShare(
            shareId: session.shareId,
            passCodeToken: session.stoken,
            parentFolderId: tempRoot,
            fileIds: [file.fid],
            account: fresh
        )
        guard !restoredId.isEmpty else {
            if let tempId {
                try? tempCoordinator?.markImmediateCleanupOutcome(id: tempId, outcome: .alreadyGone)
            }
            throw YunXError.server(code: "RESTORE", message: "迅雷转存未返回新文件 ID")
        }
        if let tempId {
            try? tempCoordinator?.attachRemoteObject(id: tempId, remoteObjectId: restoredId, remoteParentId: tempRoot, usageState: .preparing)
        }

        // 取链后立即删除临时转存文件（带签名直链有效），失败由 TempTransferCoordinator 接管重试/核对
        let detailResult: Result<DownloadLink, Error>
        do {
            let link = try await getPersonalDownloadLink(
                file: ShareFile(fid: restoredId, fname: file.fname, fsize: file.fsize),
                account: fresh
            )
            detailResult = .success(link)
        } catch {
            detailResult = .failure(error)
        }

        let outcome = await cleanupTempObject(remoteObjectId: restoredId, account: fresh)
        if let tempId {
            try? tempCoordinator?.markImmediateCleanupOutcome(id: tempId, outcome: outcome)
        }

        let personalLink = try detailResult.get()
        return DownloadLink(
            fid: file.fid,
            filename: personalLink.filename.isEmpty ? file.fname : personalLink.filename,
            downloadUrl: personalLink.downloadUrl,
            size: personalLink.size > 0 ? personalLink.size : file.fsize,
            cleanupDirFid: nil,
            headers: personalLink.headers,
            tempTransferId: tempId
        )
    }

    public func cleanupTempObject(remoteObjectId: String, account: CloudAccountRecord) async -> RemoteCleanupOutcome {
        guard !remoteObjectId.isEmpty else { return .alreadyGone }
        do {
            try await batchDelete(ids: [remoteObjectId], account: account)
            return .deleted
        } catch let err as YunXError {
            switch err {
            case .authExpired(let msg), .loginRequired(let msg):
                return .authOrOwnershipMismatch(msg)
            case .server(_, let msg) where msg.contains("not found") || msg.contains("不存在"):
                return .alreadyGone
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
        _ = try await restoreFromShare(
            shareId: session.shareId,
            passCodeToken: session.stoken,
            parentFolderId: targetDirId,
            fileIds: files.map(\.fid),
            account: fresh
        )
    }

    // MARK: - 个人网盘管理

    public func listPersonalFiles(dirId: String, account: CloudAccountRecord) async throws -> [ShareFile] {
        let fresh = try await refreshIfNeeded(account)
        var all = [ShareFile]()
        var seen = Set<String>()
        var pageToken = ""
        let filters = "{\"trashed\":{\"eq\":false}}".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        for _ in 0..<100 {
            let encParent = dirId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? dirId
            let encCursor = pageToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pageToken
            let urlStr = "\(Self.panBase)/drive/v1/files?parent_id=\(encParent)&page_token=\(encCursor)&limit=100&with_audit=true&filters=\(filters)&thumbnail_size=SIZE_SMALL"
            let url = URL(string: urlStr)!
            let data = try await panCall(account: fresh, action: "GET:/drive/v1/files", anonymous: false) { captcha in
                try self.buildPanRequest(
                    url: url,
                    method: "GET",
                    body: nil,
                    accessToken: self.effectiveAccessToken(for: fresh),
                    deviceId: self.effectiveDeviceId(for: fresh),
                    captchaToken: captcha
                )
            }
            let payload = (data["data"] as? [String: Any]) ?? data
            let parsed = parseFileArray(payload["files"] as? [[String: Any]])
            for f in parsed where !f.fid.isEmpty && seen.insert(f.fid).inserted {
                all.append(f)
            }
            let next = PlatformHelpers.jsonString(payload["next_page_token"])
            if next.isEmpty || next == pageToken { break }
            pageToken = next
        }
        return all
    }

    public func getPersonalDownloadLink(file: ShareFile, account: CloudAccountRecord) async throws -> DownloadLink {
        let fresh = try await refreshIfNeeded(account)
        let urlStr = "\(Self.panBase)/drive/v1/files/\(file.fid)?_magic=2021&usage=PLAY&thumbnail_size=SIZE_LARGE&with=hdr10&with=subtitle_files&with=task&with=public_share_tag"
        let url = URL(string: urlStr)!
        let data = try await panCall(account: fresh, action: "GET:/drive/v1/files/\(file.fid)", anonymous: false) { captcha in
            try self.buildPanRequest(
                url: url,
                method: "GET",
                body: nil,
                accessToken: self.effectiveAccessToken(for: fresh),
                deviceId: self.effectiveDeviceId(for: fresh),
                captchaToken: captcha
            )
        }
        let payload = (data["data"] as? [String: Any]) ?? data
        let links = payload["links"] as? [String: Any]
        let octet = links?["application/octet-stream"] as? [String: Any]
        let dlUrl = PlatformHelpers.jsonString(octet?["url"]).nilIfEmpty ?? PlatformHelpers.jsonString(payload["web_content_link"])
        guard !dlUrl.isEmpty else {
            throw YunXError.server(code: "NOLINK", message: "迅雷未返回文件下载直链")
        }
        let size = PlatformHelpers.jsonInt64(payload["size"])
        return DownloadLink(
            fid: PlatformHelpers.jsonString(payload["id"]).nilIfEmpty ?? file.fid,
            filename: PlatformHelpers.jsonString(payload["name"]).nilIfEmpty ?? file.fname,
            downloadUrl: dlUrl,
            size: size > 0 ? size : file.fsize,
            headers: ["User-Agent": Self.appUserAgent]
        )
    }

    public func getQuota(account: CloudAccountRecord) async throws -> QuotaInfo {
        let fresh = try await refreshIfNeeded(account)
        let url = URL(string: "\(Self.panBase)/drive/v1/about")!
        let obj = try await panCall(account: fresh, action: "GET:/drive/v1/about", anonymous: false) { captcha in
            try self.buildPanRequest(
                url: url,
                method: "GET",
                body: nil,
                accessToken: self.effectiveAccessToken(for: fresh),
                deviceId: self.effectiveDeviceId(for: fresh),
                captchaToken: captcha
            )
        }
        let payload = (obj["data"] as? [String: Any]) ?? obj
        let quota = payload["quota"] as? [String: Any]
        return QuotaInfo(
            used: PlatformHelpers.jsonInt64(quota?["usage"]),
            total: PlatformHelpers.jsonInt64(quota?["limit"]),
            usedInTrash: PlatformHelpers.jsonInt64(quota?["usage_in_trash"])
        )
    }

    public func createFolder(name: String, parentId: String, account: CloudAccountRecord) async throws -> String {
        let fresh = try await refreshIfNeeded(account)
        let url = URL(string: "\(Self.panBase)/drive/v1/files")!
        let resp = try await panCall(account: fresh, action: "POST:/drive/v1/files", anonymous: false) { captcha in
            try self.buildPanRequest(
                url: url,
                method: "POST",
                body: [
                    "kind": "drive#folder",
                    "name": name,
                    "parent_id": parentId,
                    "space": ""
                ],
                accessToken: self.effectiveAccessToken(for: fresh),
                deviceId: self.effectiveDeviceId(for: fresh),
                captchaToken: captcha
            )
        }
        let payload = (resp["data"] as? [String: Any]) ?? resp
        let fid = PlatformHelpers.jsonString(payload["id"])
        guard !fid.isEmpty else {
            throw YunXError.server(code: "MKDIR", message: "迅雷新建文件夹失败")
        }
        return fid
    }

    public func rename(file: ShareFile, newName: String, account: CloudAccountRecord) async throws {
        let fresh = try await refreshIfNeeded(account)
        let url = URL(string: "\(Self.panBase)/drive/v1/files/\(file.fid)")!
        _ = try await panCall(account: fresh, action: "PATCH:/drive/v1/files/\(file.fid)", anonymous: false) { captcha in
            try self.buildPanRequest(
                url: url,
                method: "PATCH",
                body: ["name": newName],
                accessToken: self.effectiveAccessToken(for: fresh),
                deviceId: self.effectiveDeviceId(for: fresh),
                captchaToken: captcha
            )
        }
    }

    public func move(files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let fresh = try await refreshIfNeeded(account)
        let url = URL(string: "\(Self.panBase)/drive/v1/files:batchMove")!
        let resp = try await panCall(account: fresh, action: "POST:/drive/v1/files:batchMove", anonymous: false) { captcha in
            try self.buildPanRequest(
                url: url,
                method: "POST",
                body: [
                    "ids": files.map(\.fid),
                    "to": ["parent_id": targetDirId, "space": ""],
                    "space": ""
                ],
                accessToken: self.effectiveAccessToken(for: fresh),
                deviceId: self.effectiveDeviceId(for: fresh),
                captchaToken: captcha
            )
        }
        let payload = (resp["data"] as? [String: Any]) ?? resp
        let taskId = PlatformHelpers.jsonString(payload["task_id"])
        if !taskId.isEmpty {
            _ = try? await pollTask(taskId: taskId, account: fresh)
        }
    }

    public func delete(files: [ShareFile], account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let fresh = try await refreshIfNeeded(account)
        let url = URL(string: "\(Self.panBase)/drive/v1/files:batchTrash")!
        _ = try await panCall(account: fresh, action: "POST:/drive/v1/files:batchTrash", anonymous: false) { captcha in
            try self.buildPanRequest(
                url: url,
                method: "POST",
                body: [
                    "ids": files.map(\.fid),
                    "space": ""
                ],
                accessToken: self.effectiveAccessToken(for: fresh),
                deviceId: self.effectiveDeviceId(for: fresh),
                captchaToken: captcha
            )
        }
    }

    public func createShare(request: CloudShareCreateRequest, account: CloudAccountRecord) async throws -> ShareInfo {
        guard !request.files.isEmpty else {
            throw YunXError.invalidArgument("请选择要分享的文件")
        }
        let fresh = try await refreshIfNeeded(account)
        let days = try ShareExpire.xunleiDays(request.expiredType)
        var params: [String: Any] = [
            "subscribe_push": "false",
            "WithPassCodeInLink": "true",
            "with_pass_code_in_link": "true"
        ]
        if !request.passcode.isEmpty {
            params["pass_code"] = request.passcode
        }
        let url = URL(string: "\(Self.panBase)/drive/v1/share")!
        let resp = try await panCall(account: fresh, action: "POST:/drive/v1/share", anonymous: false) { captcha in
            try self.buildPanRequest(
                url: url,
                method: "POST",
                body: [
                    "file_ids": request.files.map(\.fid),
                    "share_to": "copy",
                    "params": params,
                    "title": request.title.isEmpty ? (request.files.first?.fname ?? "分享文件") : request.title,
                    "restore_limit": "-1",
                    "expiration_days": days
                ],
                accessToken: self.effectiveAccessToken(for: fresh),
                deviceId: self.effectiveDeviceId(for: fresh),
                captchaToken: captcha
            )
        }
        let payload = (resp["data"] as? [String: Any]) ?? resp
        let shareUrl = PlatformHelpers.jsonString(payload["share_url"])
        guard !shareUrl.isEmpty else {
            throw YunXError.server(code: "SHARE", message: "迅雷未返回分享链接")
        }
        return ShareInfo(
            shareUrl: shareUrl,
            passcode: PlatformHelpers.jsonString(payload["pass_code"]),
            pwdId: PlatformHelpers.jsonString(payload["share_id"]),
            title: PlatformHelpers.jsonString(payload["title"]).nilIfEmpty ?? request.title,
            expiredType: request.expiredType
        )
    }

    public func upload(file: UploadSource, io: UploadIo, parentId: String, account: CloudAccountRecord) async throws {
        guard file.size > 0 else {
            throw YunXError.invalidArgument("迅雷不支持上传空文件")
        }
        let fresh = try await refreshIfNeeded(account)
        io.progress(.preparing)

        let blockSize = UploadSigning.xunleiGcidBlockSize(fileSize: file.size)
        let count = max(Int64(1), (file.size + blockSize - 1) / blockSize)
        var blockDigests = [Data]()
        blockDigests.reserveCapacity(Int(count))
        for index in 0..<count {
            try io.checkAlive()
            let start = index * blockSize
            let end = min(file.size, start + blockSize)
            let d = try io.digestBytes(.sha1, start: start, end: end)
            blockDigests.append(d)
        }
        let gcid = UploadSigning.xunleiGcid(blockSha1Digests: blockDigests)

        let url = URL(string: "\(Self.panBase)/drive/v1/files")!
        let resp = try await panCall(account: fresh, action: "POST:/drive/v1/files", anonymous: false) { captcha in
            try self.buildPanRequest(
                url: url,
                method: "POST",
                body: [
                    "kind": "drive#file",
                    "parent_id": parentId,
                    "name": file.name,
                    "size": file.size,
                    "hash": gcid,
                    "upload_type": "UPLOAD_TYPE_RESUMABLE",
                    "space": ""
                ],
                accessToken: self.effectiveAccessToken(for: fresh),
                deviceId: self.effectiveDeviceId(for: fresh),
                captchaToken: captcha
            )
        }
        let payload = (resp["data"] as? [String: Any]) ?? resp
        if let resumable = payload["resumable"] as? [String: Any],
           let params = resumable["params"] as? [String: Any],
           !params.isEmpty {
            try await io.s3Multipart(
                endpoint: PlatformHelpers.jsonString(params["endpoint"]),
                bucket: PlatformHelpers.jsonString(params["bucket"]),
                objectKey: PlatformHelpers.jsonString(params["key"]),
                accessKey: PlatformHelpers.jsonString(params["access_key_id"]),
                secretKey: PlatformHelpers.jsonString(params["access_key_secret"]),
                region: "xunlei",
                securityToken: PlatformHelpers.jsonString(params["security_token"])
            )
        }
        io.progress(.finishing, sent: file.size)
    }

    public func downloadHeaders(link: DownloadLink, account: CloudAccountRecord?) -> [String: String] {
        // 迅雷直链只带 APP_UA，避免多余 Cookie / Referer 触发 CDN 降速或 403
        ["User-Agent": Self.appUserAgent]
    }

    // MARK: - 内部请求与 Token/Captcha 自动刷新

    private func fetchSharePage(
        shareId: String,
        passcode: String,
        account: CloudAccountRecord?,
        pageToken: String
    ) async throws -> (title: String, passCodeToken: String, files: [ShareFile], nextPageToken: String) {
        let encPass = passcode.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? passcode
        let encPage = pageToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pageToken
        let urlStr = "\(Self.panBase)/drive/v1/share?share_id=\(shareId)&pass_code=\(encPass)&limit=100&page_token=\(encPage)&thumbnail_size=SIZE_SMALL"
        let url = URL(string: urlStr)!
        let fp = deviceFingerprint()
        let resp = try await panCall(account: account, action: "GET:/drive/v1/share", anonymous: account == nil) { captcha in
            try self.buildPanRequest(
                url: url,
                method: "GET",
                body: nil,
                accessToken: account.map { self.effectiveAccessToken(for: $0) } ?? "",
                deviceId: account.map { self.effectiveDeviceId(for: $0) } ?? fp.deviceId,
                captchaToken: captcha
            )
        }
        let payload = (resp["data"] as? [String: Any]) ?? resp
        let shareStatus = PlatformHelpers.jsonString(payload["share_status"])
        switch shareStatus {
        case "PASS_CODE_EMPTY":
            throw YunXError.passcodeRequired("请输入迅雷分享提取码")
        case "PASS_CODE_NEED":
            throw YunXError.passcodeRequired("该迅雷分享需要提取码")
        case "PASS_CODE_ERROR":
            throw YunXError.wrongPasscode("迅雷提取码错误")
        default:
            break
        }
        return (
            title: PlatformHelpers.jsonString(payload["title"]),
            passCodeToken: PlatformHelpers.jsonString(payload["pass_code_token"]),
            files: parseFileArray(payload["files"] as? [[String: Any]]),
            nextPageToken: PlatformHelpers.jsonString(payload["next_page_token"])
        )
    }

    private func fetchShareDetailPage(
        shareId: String,
        parentId: String,
        passCodeToken: String,
        account: CloudAccountRecord?,
        pageToken: String
    ) async throws -> (files: [ShareFile], nextPageToken: String) {
        let encToken = passCodeToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? passCodeToken
        let encPage = pageToken.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? pageToken
        let urlStr = "\(Self.panBase)/drive/v1/share/detail?share_id=\(shareId)&parent_id=\(parentId)&pass_code_token=\(encToken)&limit=100&page_token=\(encPage)&thumbnail_size=SIZE_SMALL"
        let url = URL(string: urlStr)!
        let fp = deviceFingerprint()
        let resp = try await panCall(account: account, action: "GET:/drive/v1/share/detail", anonymous: account == nil) { captcha in
            try self.buildPanRequest(
                url: url,
                method: "GET",
                body: nil,
                accessToken: account.map { self.effectiveAccessToken(for: $0) } ?? "",
                deviceId: account.map { self.effectiveDeviceId(for: $0) } ?? fp.deviceId,
                captchaToken: captcha
            )
        }
        let payload = (resp["data"] as? [String: Any]) ?? resp
        return (
            files: parseFileArray(payload["files"] as? [[String: Any]]),
            nextPageToken: PlatformHelpers.jsonString(payload["next_page_token"])
        )
    }

    private func ensureTempDir(account: CloudAccountRecord) async throws -> String {
        let root = try await listPersonalFiles(dirId: "", account: account)
        if let existing = root.first(where: { $0.isdir && $0.fname == Self.tempRootFolderName }) {
            return existing.fid
        }
        return try await createFolder(name: Self.tempRootFolderName, parentId: "", account: account)
    }

    private func restoreFromShare(
        shareId: String,
        passCodeToken: String,
        parentFolderId: String,
        fileIds: [String],
        account: CloudAccountRecord
    ) async throws -> String {
        let url = URL(string: "\(Self.panBase)/drive/v1/share/restore")!
        let resp = try await panCall(account: account, action: "POST:/drive/v1/share/restore", anonymous: false) { captcha in
            try self.buildPanRequest(
                url: url,
                method: "POST",
                body: [
                    "share_id": shareId,
                    "pass_code_token": passCodeToken,
                    "parent_id": parentFolderId,
                    "ancestor_ids": [],
                    "file_ids": fileIds,
                    "specify_parent_id": true
                ],
                accessToken: self.effectiveAccessToken(for: account),
                deviceId: self.effectiveDeviceId(for: account),
                captchaToken: captcha
            )
        }
        let payload = (resp["data"] as? [String: Any]) ?? resp
        if let params = payload["params"] as? [String: Any],
           let traceStr = params["trace_file_ids"] as? String,
           let traceData = traceStr.data(using: .utf8),
           let traceMap = try? JSONSerialization.jsonObject(with: traceData) as? [String: Any] {
            for fid in fileIds {
                let mapped = PlatformHelpers.jsonString(traceMap[fid])
                if !mapped.isEmpty { return mapped }
            }
        }
        let directId = PlatformHelpers.jsonString(payload["file_id"])
        if !directId.isEmpty { return directId }
        let restoreTaskId = PlatformHelpers.jsonString(payload["restore_task_id"]).nilIfEmpty ?? PlatformHelpers.jsonString(payload["task_id"])
        if !restoreTaskId.isEmpty {
            _ = try? await pollTask(taskId: restoreTaskId, account: account)
        }
        return directId
    }

    private func batchDelete(ids: [String], account: CloudAccountRecord) async throws {
        let url = URL(string: "\(Self.panBase)/drive/v1/files:batchDelete")!
        _ = try await panCall(account: account, action: "POST:/drive/v1/files:batchDelete", anonymous: false) { captcha in
            try self.buildPanRequest(
                url: url,
                method: "POST",
                body: ["ids": ids, "space": ""],
                accessToken: self.effectiveAccessToken(for: account),
                deviceId: self.effectiveDeviceId(for: account),
                captchaToken: captcha
            )
        }
    }

    private func pollTask(taskId: String, account: CloudAccountRecord) async throws -> Bool {
        let url = URL(string: "\(Self.panBase)/drive/v1/tasks/\(taskId)?type=share")!
        for _ in 0..<15 {
            let resp = try await panCall(account: account, action: "GET:/drive/v1/tasks/\(taskId)", anonymous: false) { captcha in
                try self.buildPanRequest(
                    url: url,
                    method: "GET",
                    body: nil,
                    accessToken: self.effectiveAccessToken(for: account),
                    deviceId: self.effectiveDeviceId(for: account),
                    captchaToken: captcha
                )
            }
            let payload = (resp["data"] as? [String: Any]) ?? resp
            let status = PlatformHelpers.jsonString(payload["status"]).nilIfEmpty ?? PlatformHelpers.jsonString(payload["phase"])
            if status == "PHASE_TYPE_COMPLETE" || PlatformHelpers.jsonInt(payload["error_code"]) == 0 {
                return true
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return false
    }

    private func panCall(
        account: CloudAccountRecord?,
        action: String,
        anonymous: Bool,
        buildRequest: (String) throws -> URLRequest
    ) async throws -> [String: Any] {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let deviceId = account.map { effectiveDeviceId(for: $0) } ?? deviceFingerprint().deviceId
        var token: String
        if anonymous || account == nil {
            token = ""
        } else if let account {
            let cached = cacheLock.withLock { $0[account.id] }
            if let cached, !cached.captchaToken.isEmpty, cached.captchaExpiresAtMs > nowMs {
                token = cached.captchaToken
            } else {
                token = account.credentials.captchaToken
            }
        } else {
            token = ""
        }

        for attempt in 0..<2 {
            let req = try buildRequest(token)
            let resp = try await httpClient.execute(req)
            let obj = (try? resp.jsonObject()) ?? [:]
            let errStr = PlatformHelpers.jsonString(obj["error"])
            if resp.isSuccessful && errStr.isEmpty {
                return obj
            }

            if !anonymous, let account, attempt == 0 {
                let isUnauth = resp.statusCode == 401 || errStr == "unauthenticated"
                if isUnauth, !account.credentials.refreshToken.isEmpty {
                    let rt = cacheLock.withLock { $0[account.id]?.refreshToken } ?? account.credentials.refreshToken
                    if let (newAT, newRT) = await performRefreshToken(
                        refreshToken: rt,
                        deviceId: deviceId,
                        authType: account.credentials.authType
                    ) {
                        updateCache(for: account.id, accessToken: newAT, refreshToken: newRT.isEmpty ? rt : newRT, userId: Self.jwtSub(newAT))
                        persistUpdatedToken(account: account, accessToken: newAT, refreshToken: newRT.isEmpty ? rt : newRT)
                        if let newCap = await refreshCaptcha(for: account, deviceId: deviceId, action: action, oldToken: token) {
                            token = newCap
                        }
                        continue
                    }
                }
                if errStr == "captcha_invalid" {
                    let fullStr = resp.text
                    if fullStr.contains("client_id not match") {
                        throw YunXError.authExpired("迅雷认证通道 client_id 不匹配，请重新登录")
                    }
                    if let newCap = await refreshCaptcha(for: account, deviceId: deviceId, action: action, oldToken: token) {
                        token = newCap
                        continue
                    }
                }
            }

            let msg = PlatformHelpers.jsonString(obj["error_description"]).nilIfEmpty
                ?? PlatformHelpers.jsonString(obj["message"]).nilIfEmpty
                ?? errStr.nilIfEmpty
                ?? "迅雷请求失败 (HTTP \(resp.statusCode))"
            throw YunXError.server(code: errStr.nilIfEmpty ?? "HTTP_\(resp.statusCode)", message: msg)
        }
        throw YunXError.server(code: "CAPTCHA", message: "迅雷验证码刷新后仍失败")
    }

    private func buildPanRequest(
        url: URL,
        method: String,
        body: Any?,
        accessToken: String,
        deviceId: String,
        captchaToken: String
    ) throws -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(Self.webUserAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        req.setValue(XunleiSigning.appClientVersion, forHTTPHeaderField: "X-Client-Version")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://pan.xunlei.com", forHTTPHeaderField: "Origin")
        req.setValue("https://pan.xunlei.com/", forHTTPHeaderField: "Referer")
        if !accessToken.isEmpty {
            req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }
        if !captchaToken.isEmpty {
            req.setValue(captchaToken, forHTTPHeaderField: "X-Captcha-Token")
        }
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        } else if method != "GET" {
            req.httpBody = Data("{}".utf8)
        }
        return req
    }

    private func refreshCaptcha(
        for account: CloudAccountRecord,
        deviceId: String,
        action: String,
        oldToken: String
    ) async -> String? {
        let userId = cacheLock.withLock { $0[account.id]?.userId } ?? account.credentials.userId
        if account.credentials.authType == "webToken" {
            if let (tok, expMs) = await initWebCaptcha(deviceId: deviceId, action: action, userId: userId) {
                cacheLock.withLock { map in
                    var e = map[account.id] ?? TokenCacheEntry(accessToken: account.credentials.accessToken, refreshToken: account.credentials.refreshToken, userId: userId, captchaToken: tok, captchaExpiresAtMs: expMs)
                    e.captchaToken = tok
                    e.captchaExpiresAtMs = expMs
                    map[account.id] = e
                }
                return tok
            }
            // Web 签名被拒：尝试隐藏 WKWebView 刷新网页本地存储 captcha
            if let webTok = await fetchWebCaptchaViaWebView() {
                let expMs = Int64(Date().timeIntervalSince1970 * 1000) + 270_000
                cacheLock.withLock { map in
                    var e = map[account.id] ?? TokenCacheEntry(accessToken: account.credentials.accessToken, refreshToken: account.credentials.refreshToken, userId: userId, captchaToken: webTok, captchaExpiresAtMs: expMs)
                    e.captchaToken = webTok
                    e.captchaExpiresAtMs = expMs
                    map[account.id] = e
                }
                return webTok
            }
            return nil
        } else {
            if let tok = await initAppCaptcha(deviceId: deviceId, action: action, username: account.credentials.account, userId: userId, oldToken: oldToken) {
                let farFuture: Int64 = Int64.max / 2
                cacheLock.withLock { map in
                    var e = map[account.id] ?? TokenCacheEntry(accessToken: account.credentials.accessToken, refreshToken: account.credentials.refreshToken, userId: userId, captchaToken: tok, captchaExpiresAtMs: farFuture)
                    e.captchaToken = tok
                    e.captchaExpiresAtMs = farFuture
                    map[account.id] = e
                }
                return tok
            }
            return nil
        }
    }

    private func initAppCaptcha(deviceId: String, action: String, username: String, userId: String, oldToken: String) async -> String? {
        let tsMs = Int64(Date().timeIntervalSince1970 * 1000)
        let sign = XunleiSigning.appCaptchaSign(deviceId: deviceId, timestampMs: tsMs)
        guard let url = URL(string: "\(Self.authBase)/v1/shield/captcha/init") else { return nil }
        let body: [String: Any] = [
            "action": action,
            "captcha_token": oldToken,
            "client_id": XunleiSigning.appClientId,
            "device_id": deviceId,
            "meta": [
                "username": username,
                "client_version": XunleiSigning.appClientVersion,
                "package_name": XunleiSigning.appPackageName,
                "timestamp": String(tsMs),
                "captcha_sign": sign,
                "user_id": userId
            ],
            "redirect_uri": "xlaccsdk01://xunlei.com/callback?state=harbor"
        ]
        guard let resp = try? await httpClient.postJson(url, headers: [
            "User-Agent": Self.appUserAgent,
            "Accept": "application/json;charset=UTF-8",
            "Content-Type": "application/json",
            "X-Client-Id": XunleiSigning.appClientId,
            "X-Device-Id": deviceId,
            "X-Client-Version": XunleiSigning.appClientVersion
        ], jsonObject: body),
        let json = try? resp.jsonObject() else {
            return nil
        }
        return PlatformHelpers.jsonString(json["captcha_token"]).nilIfEmpty
    }

    private func initWebCaptcha(deviceId: String, action: String, userId: String) async -> (String, Int64)? {
        let tsMs = Int64(Date().timeIntervalSince1970 * 1000)
        let sign = XunleiSigning.webCaptchaSign(deviceId: deviceId, timestampMs: tsMs)
        guard let url = URL(string: "\(Self.authBase)/v1/shield/captcha/init") else { return nil }
        let body: [String: Any] = [
            "client_id": XunleiSigning.webClientId,
            "action": action,
            "device_id": deviceId,
            "meta": [
                "username": "",
                "phone_number": "",
                "email": "",
                "package_name": XunleiSigning.webSignHost,
                "client_version": XunleiSigning.webClientVersion,
                "captcha_sign": sign,
                "timestamp": String(tsMs),
                "user_id": userId
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("text/plain;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue("https://pan.xunlei.com", forHTTPHeaderField: "Origin")
        req.setValue("https://pan.xunlei.com/", forHTTPHeaderField: "Referer")
        req.setValue(Self.webUserAgent, forHTTPHeaderField: "User-Agent")
        req.httpBody = data

        guard let resp = try? await httpClient.execute(req),
              resp.isSuccessful,
              let json = try? resp.jsonObject() else {
            return nil
        }
        let token = PlatformHelpers.jsonString(json["captcha_token"])
        guard !token.isEmpty else { return nil }
        let ttl = max(1, PlatformHelpers.jsonInt64(json["expires_in"]) > 0 ? PlatformHelpers.jsonInt64(json["expires_in"]) : 300)
        let expMs = Int64(Date().timeIntervalSince1970 * 1000) + ttl * 1000 - 30_000
        return (token, expMs)
    }

    private func fetchWebCaptchaViaWebView() async -> String? {
        #if os(macOS)
        let script = """
        (function(){
          for (var i = 0; i < localStorage.length; i++) {
            var k = localStorage.key(i);
            if (k && k.indexOf('captcha_\(XunleiSigning.webClientId)') === 0) {
              var v = localStorage.getItem(k);
              if (v) return v;
            }
          }
          return null;
        })();
        """
        let res = try? await MainActor.run { HeadlessWebSession() }.loadAndExtract(
            url: URL(string: "https://pan.xunlei.com/")!,
            userAgent: Self.webUserAgent,
            readyCheckJs: "localStorage.length > 0 ? 'true' : 'false'",
            extractJs: script,
            timeoutSeconds: 8.0
        )
        if let raw = res?.evalOutput,
           !raw.isEmpty,
           let data = raw.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return PlatformHelpers.jsonString(obj["token"]).nilIfEmpty
        }
        #endif
        return nil
    }

    private func performRefreshToken(refreshToken: String, deviceId: String, authType: String) async -> (String, String)? {
        guard let url = URL(string: "\(Self.authBase)/v1/auth/token") else { return nil }
        let isWeb = authType == "webToken"
        let resp: HTTPResponse?
        if isWeb {
            resp = try? await httpClient.postJson(
                url,
                headers: [
                    "Content-Type": "application/json",
                    "X-Device-Id": deviceId,
                    "X-Client-Id": XunleiSigning.webClientId,
                    "Origin": "https://pan.xunlei.com",
                    "Referer": "https://pan.xunlei.com/",
                    "User-Agent": Self.webUserAgent,
                    "Sec-Ch-Ua": "\"Google Chrome\";v=\"131\", \"Chromium\";v=\"131\", \"Not_A Brand\";v=\"24\"",
                    "Sec-Ch-Ua-Mobile": "?0",
                    "Sec-Ch-Ua-Platform": "\"Windows\""
                ],
                jsonObject: [
                    "grant_type": "refresh_token",
                    "client_id": XunleiSigning.webClientId,
                    "refresh_token": refreshToken
                ]
            )
        } else {
            resp = try? await httpClient.postForm(
                url,
                headers: [
                    "Content-Type": "application/x-www-form-urlencoded",
                    "X-Device-Id": deviceId
                ],
                fields: [
                    ("grant_type", "refresh_token"),
                    ("client_id", XunleiSigning.appClientId),
                    ("client_secret", XunleiSigning.appClientSecret),
                    ("refresh_token", refreshToken)
                ]
            )
        }
        guard let resp, let json = try? resp.jsonObject() else { return nil }
        let at = PlatformHelpers.jsonString(json["access_token"]).nilIfEmpty ?? PlatformHelpers.jsonString(json["accessToken"])
        guard !at.isEmpty else { return nil }
        let rt = PlatformHelpers.jsonString(json["refresh_token"]).nilIfEmpty ?? PlatformHelpers.jsonString(json["refreshToken"])
        return (at, rt)
    }

    private func effectiveRefreshedAccount(_ account: CloudAccountRecord?) async throws -> CloudAccountRecord? {
        guard let account else { return nil }
        return try await refreshIfNeeded(account)
    }

    private func effectiveAccessToken(for account: CloudAccountRecord) -> String {
        cacheLock.withLock { $0[account.id]?.accessToken.nilIfEmpty } ?? account.credentials.accessToken
    }

    private func effectiveDeviceId(for account: CloudAccountRecord) -> String {
        account.credentials.deviceId.isEmpty ? deviceFingerprint().deviceId : account.credentials.deviceId
    }

    private func updateCache(for accountId: String, accessToken: String, refreshToken: String, userId: String) {
        cacheLock.withLock { map in
            var entry = map[accountId] ?? TokenCacheEntry(
                accessToken: accessToken,
                refreshToken: refreshToken,
                userId: userId,
                captchaToken: "",
                captchaExpiresAtMs: 0
            )
            entry.accessToken = accessToken
            entry.refreshToken = refreshToken
            if !userId.isEmpty { entry.userId = userId }
            map[accountId] = entry
        }
    }

    private func persistUpdatedToken(account: CloudAccountRecord, accessToken: String, refreshToken: String) {
        var creds = account.credentials
        creds.accessToken = accessToken
        creds.refreshToken = refreshToken
        let sub = Self.jwtSub(accessToken)
        if !sub.isEmpty { creds.userId = sub }
        _ = try? accountStore.saveCloudAccount(
            platform: .xunlei,
            credentials: creds,
            nickname: account.metadata.nickname,
            accountLabel: account.metadata.accountLabel,
            explicitId: account.id
        )
    }

    private func parseFileArray(_ items: [[String: Any]]?) -> [ShareFile] {
        guard let items else { return [] }
        let thumbHeaders = ["User-Agent": Self.appUserAgent]
        return items.compactMap { item in
            let fid = PlatformHelpers.jsonString(item["id"])
            guard !fid.isEmpty else { return nil }
            let thumb = FileThumbnail.make(url: item["thumbnail_link"] as? String, headers: thumbHeaders)
            return ShareFile(
                fid: fid,
                fname: PlatformHelpers.jsonString(item["name"]),
                fsize: PlatformHelpers.jsonInt64(item["size"]),
                isdir: PlatformHelpers.jsonString(item["kind"]) == "drive#folder",
                pdirFid: PlatformHelpers.jsonString(item["parent_id"]),
                fidToken: "",
                modifyTime: PlatformHelpers.jsonString(item["modified_time"]),
                thumbnail: thumb
            )
        }
    }

    private func baseLoginBody(
        deviceId: String,
        peerId: String,
        deviceSign: String,
        clientVersion: String,
        sdkVersion: String,
        creditKey: String = ""
    ) -> [String: Any] {
        [
            "protocolVersion": "301",
            "sequenceNo": String(Int.random(in: 10_000_000...99_999_999)),
            "platformVersion": "10",
            "isCompressed": "0",
            "appid": "40",
            "clientVersion": clientVersion,
            "peerID": peerId,
            "appName": "ANDROID-com.xunlei.downloadprovider",
            "sdkVersion": sdkVersion,
            "devicesign": deviceSign,
            "netWorkType": "WIFI",
            "providerName": "NONE",
            "deviceModel": "M2004J7AC",
            "deviceName": "Xiaomi_M2004j7ac",
            "OSVersion": "12",
            "creditkey": creditKey,
            "hl": "zh-CN"
        ]
    }

    private func parseLoginStep(_ json: [String: Any]) -> XunleiLoginStep {
        let errorCode = PlatformHelpers.jsonString(json["errorCode"])
        let errorStr = PlatformHelpers.jsonString(json["error"])
        if errorCode == "0" || errorStr == "success" {
            return XunleiLoginStep(
                needSms: false,
                sessionKey: PlatformHelpers.jsonString(json["loginKey"]),
                sessionId: PlatformHelpers.jsonString(json["sessionID"]),
                smsCreditKey: "",
                smsToken: "",
                nickname: PlatformHelpers.jsonString(json["nickName"]),
                userId: PlatformHelpers.jsonString(json["userID"]),
                message: "登录成功"
            )
        }
        let verifyType = PlatformHelpers.jsonString(json["verifyType"])
        let needSms = errorStr == "review_panel" || errorCode == "1007" || !verifyType.isEmpty
        return XunleiLoginStep(
            needSms: needSms,
            sessionKey: "",
            sessionId: "",
            smsCreditKey: PlatformHelpers.jsonString(json["creditkey"]),
            smsToken: PlatformHelpers.jsonString(json["token"]),
            nickname: "",
            userId: PlatformHelpers.jsonString(json["userID"]),
            message: PlatformHelpers.jsonString(json["errorDesc"]).nilIfEmpty ?? errorStr
        )
    }

    public static func jwtSub(_ token: String) -> String {
        guard let payload = decodeJwtPayload(token) else { return "" }
        return PlatformHelpers.jsonString(payload["sub"])
    }

    public static func jwtExp(_ token: String) -> Int64 {
        guard let payload = decodeJwtPayload(token) else { return 0 }
        return PlatformHelpers.jsonInt64(payload["exp"])
    }

    private static func decodeJwtPayload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64.append("=") }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
