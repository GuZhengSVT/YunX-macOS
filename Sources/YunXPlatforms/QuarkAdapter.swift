// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (QuarkApi.kt / QuarkConstants.kt / QuarkResolveRepository.kt)

import Foundation
import YunXCore
import YunXEngine

public final class QuarkAdapter: CloudDriveAdapter, @unchecked Sendable {
    public static let webUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36 QuarkPC/6.0.8.649"
    public static let apiUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.12-a038f7b798 Safari/537.36 Channel/pckk_other_ch"
    public static let apiBase = "https://drive-pc.quark.cn"
    public static let origin = "https://pan.quark.cn"
    public static let referer = "https://pan.quark.cn/"
    public static let tempRootFolderName = "YunX临时转存"
    private static let puusRefreshIntervalMs: Int64 = 90 * 60 * 1000

    public let platform: CloudPlatform = .quark
    public let rootFolderId = "0"
    public let supportsGuestBrowse = true
    public let supportsGuestDownload = true
    public let supportsSaveToCloud = true
    public let supportsCreateShare = true
    public let passcodeMode: PasscodeMode = .optional
    public let supportsMultiSourceDownload = true

    private let httpClient: HTTPClient
    private let accountStore: AccountStore
    private let tempCoordinator: TempTransferCoordinator?
    private let guestPugs = LockedBox<String>("")

    public init(httpClient: HTTPClient = .shared, accountStore: AccountStore, tempCoordinator: TempTransferCoordinator? = nil) {
        self.httpClient = httpClient
        self.accountStore = accountStore
        self.tempCoordinator = tempCoordinator
    }

    public static func isValidCookieShape(_ cookie: String) -> Bool {
        cookie.contains("__pus=") && cookie.contains("__puus=")
    }

    public func validateCredentials(_ creds: CloudAccountCredentials) async throws -> String {
        let cookie = creds.cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidCookieShape(cookie) else {
            throw YunXError.invalidArgument("夸克 Cookie 缺少 __pus 或 __puus")
        }
        let url = URL(string: "https://pan.quark.cn/account/info")!
        let resp = try await httpClient.get(url, headers: [
            "Cookie": cookie,
            "User-Agent": Self.apiUserAgent,
            "Referer": Self.referer
        ], allowRedirects: false, timeout: 15)
        guard resp.isSuccessful else {
            throw YunXError.network("夸克网盘账号验证请求失败（HTTP \(resp.statusCode)），请稍后重试")
        }
        let obj = try resp.jsonObject()
        guard PlatformHelpers.jsonBool(obj["success"]) else {
            throw YunXError.authExpired("夸克 Cookie 已失效，请重新登录")
        }
        let data = obj["data"] as? [String: Any]
        return (data?["nickname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "夸克用户"
    }

    public func refreshIfNeeded(_ account: CloudAccountRecord) async throws -> CloudAccountRecord {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        guard nowMs - account.metadata.updatedAt >= Self.puusRefreshIntervalMs else {
            return account
        }
        let stripped = PlatformHelpers.removeCookie(named: "__puus", from: account.credentials.cookie)
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/config?pr=ucpro&fr=pc")!
        let resp = try await httpClient.get(url, headers: [
            "Cookie": stripped,
            "User-Agent": Self.apiUserAgent,
            "Referer": Self.referer
        ])
        let merged = PlatformHelpers.mergeCookies(
            existing: account.credentials.cookie,
            setCookies: resp.setCookies,
            filterKeys: ["__puus", "__pus"]
        )
        guard merged != account.credentials.cookie else { return account }
        var newCreds = account.credentials
        newCreds.cookie = merged
        return try accountStore.saveCloudAccount(
            platform: .quark,
            credentials: newCreds,
            nickname: account.metadata.nickname,
            explicitId: account.id,
            forcePrimary: account.metadata.isPrimary,
            remark: account.metadata.remark
        )
    }

    private func mergePassiveCookies(from resp: HTTPResponse, account: CloudAccountRecord?) {
        guard let account else { return }
        let merged = PlatformHelpers.mergeCookies(
            existing: account.credentials.cookie,
            setCookies: resp.setCookies,
            filterKeys: ["__puus", "__pus"]
        )
        guard merged != account.credentials.cookie else { return }
        var creds = account.credentials
        creds.cookie = merged
        _ = try? accountStore.saveCloudAccount(
            platform: .quark,
            credentials: creds,
            nickname: account.metadata.nickname,
            explicitId: account.id,
            forcePrimary: account.metadata.isPrimary,
            remark: account.metadata.remark
        )
    }

    // MARK: - Share Browsing & Link Resolution

    public func createShareSession(shareId: String, passcode: String, account: CloudAccountRecord?) async throws -> ShareSession {
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/share/sharepage/token?pr=ucpro&fr=pc")!
        var headers = baseHeaders(cookie: account?.credentials.cookie ?? "")
        headers["Origin"] = Self.origin
        headers["Referer"] = Self.referer
        let resp = try await httpClient.postJson(url, headers: headers, jsonObject: [
            "pwd_id": shareId,
            "passcode": passcode,
            "support_visit_limit_private_share": true
        ])
        mergePassiveCookies(from: resp, account: account)
        let data = try parseEnvelopeData(resp)
        let stoken = PlatformHelpers.jsonString(data["stoken"])
        let title = PlatformHelpers.jsonString(data["title"])
        return ShareSession(
            platform: .quark,
            shareId: shareId,
            stoken: stoken,
            title: title,
            passcode: passcode,
            isGuest: account == nil
        )
    }

    public func listShareFiles(session: ShareSession, dirId: String, account: CloudAccountRecord?) async throws -> [ShareFile] {
        let pdir = dirId.isEmpty ? "0" : dirId
        var out = [ShareFile]()
        var page = 1
        while page <= 100 {
            var comps = URLComponents(string: "\(Self.apiBase)/1/clouddrive/share/sharepage/detail")!
            comps.queryItems = [
                URLQueryItem(name: "pr", value: "ucpro"),
                URLQueryItem(name: "fr", value: "pc"),
                URLQueryItem(name: "pwd_id", value: session.shareId),
                URLQueryItem(name: "stoken", value: session.stoken),
                URLQueryItem(name: "pdir_fid", value: pdir),
                URLQueryItem(name: "ver", value: "2"),
                URLQueryItem(name: "force", value: "0"),
                URLQueryItem(name: "_page", value: String(page)),
                URLQueryItem(name: "_size", value: "100"),
                URLQueryItem(name: "_fetch_banner", value: "0"),
                URLQueryItem(name: "_fetch_share", value: "0"),
                URLQueryItem(name: "fetch_relate_conversation", value: "0"),
                URLQueryItem(name: "_fetch_total", value: "1"),
                URLQueryItem(name: "_sort", value: "file_type:asc,file_name:asc")
            ]
            var headers = baseHeaders(cookie: account?.credentials.cookie ?? "")
            headers["Origin"] = Self.origin
            headers["Referer"] = Self.referer
            let resp = try await httpClient.get(comps.url!, headers: headers)
            mergePassiveCookies(from: resp, account: account)
            let data = try parseEnvelopeData(resp)
            let list = (data["list"] as? [[String: Any]]) ?? []
            for item in list {
                out.append(mapFile(item, pdirFallback: pdir))
            }
            if list.count < 100 { break }
            page += 1
        }
        return out
    }

    public func getShareDownloadLink(
        session: ShareSession,
        file: ShareFile,
        account: CloudAccountRecord?,
        preferNoSave: Bool
    ) async throws -> DownloadLink {
        if let account {
            let fresh = try await refreshIfNeeded(account)
            if preferNoSave {
                if let direct = try? await requestShareDownloadNoSave(session: session, file: file, account: fresh) {
                    return direct
                }
            }
            return try await downloadViaTempTransfer(session: session, file: file, account: fresh)
        } else {
            return try await getGuestShareDownloadLink(session: session, file: file)
        }
    }

    private func getGuestShareDownloadLink(session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/file/download?pr=ucpro&fr=pc&sys=win32&ve=3.23.2")!
        let existingPugs = guestPugs.get()
        var headers = baseHeaders(cookie: existingPugs)
        headers["Origin"] = Self.origin
        headers["Referer"] = Self.referer
        let resp = try await httpClient.postJson(url, headers: headers, jsonObject: [
            "fids": [file.fid],
            "fids_token": [file.fidToken],
            "pwd_id": session.shareId,
            "stoken": session.stoken,
            "speedup_session": "",
            "token": ""
        ])
        let pugsFromResp = PlatformHelpers.mergeCookies(existing: "", setCookies: resp.setCookies, filterKeys: ["__pugs"])
        if !pugsFromResp.isEmpty {
            guestPugs.set(pugsFromResp)
        }
        let effectivePugs = !pugsFromResp.isEmpty ? pugsFromResp : existingPugs

        let obj = try resp.jsonObject()
        let code = PlatformHelpers.jsonInt(obj["code"])
        let status = PlatformHelpers.jsonInt(obj["status"])
        if code == 23018 {
            throw YunXError.loginRequired("游客下载超出夸克小文件限制（约 50MB），请登录夸克账号")
        }
        if code == 31001 {
            throw YunXError.loginRequired("需要登录夸克账号后下载")
        }
        guard (status == 200 || code == 0),
              let arr = obj["data"] as? [[String: Any]],
              let first = arr.first,
              let dlUrl = first["download_url"] as? String, !dlUrl.isEmpty else {
            throw YunXError.server(code: String(code), message: (obj["message"] as? String) ?? "游客获取夸克直链失败")
        }
        let size = PlatformHelpers.jsonInt64(first["size"])
        return DownloadLink(
            fid: file.fid,
            filename: file.fname,
            downloadUrl: dlUrl,
            size: size > 0 ? size : file.fsize,
            guestCookie: effectivePugs,
            headers: [
                "Cookie": effectivePugs,
                "User-Agent": Self.apiUserAgent,
                "Referer": Self.referer
            ]
        )
    }

    private func requestShareDownloadNoSave(session: ShareSession, file: ShareFile, account: CloudAccountRecord) async throws -> DownloadLink {
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/file/download?pr=ucpro&fr=pc&sys=win32&ve=3.23.2")!
        var headers = baseHeaders(cookie: account.credentials.cookie)
        headers["Origin"] = Self.origin
        headers["Referer"] = Self.referer
        let resp = try await httpClient.postJson(url, headers: headers, jsonObject: [
            "fids": [file.fid],
            "fids_token": [file.fidToken],
            "pwd_id": session.shareId,
            "stoken": session.stoken,
            "speedup_session": "",
            "token": ""
        ])
        mergePassiveCookies(from: resp, account: account)
        let obj = try resp.jsonObject()
        let code = PlatformHelpers.jsonInt(obj["code"])
        let status = PlatformHelpers.jsonInt(obj["status"])
        guard (status == 200 || code == 0),
              let arr = obj["data"] as? [[String: Any]],
              let first = arr.first,
              let dlUrl = first["download_url"] as? String, !dlUrl.isEmpty else {
            throw YunXError.server(code: String(code), message: (obj["message"] as? String) ?? "免转存取链失败")
        }
        let refreshed = (try? accountStore.cloudAccount(platform: .quark, id: account.id)) ?? account
        return DownloadLink(
            fid: file.fid,
            filename: file.fname,
            downloadUrl: dlUrl,
            size: PlatformHelpers.jsonInt64(first["size"]) > 0 ? PlatformHelpers.jsonInt64(first["size"]) : file.fsize,
            headers: [
                "Cookie": refreshed.credentials.cookie,
                "User-Agent": Self.apiUserAgent,
                "Referer": Self.referer
            ]
        )
    }

    private func downloadViaTempTransfer(session: ShareSession, file: ShareFile, account: CloudAccountRecord) async throws -> DownloadLink {
        let fp = (try? accountStore.accountFingerprint(platform: .quark, id: account.id)) ?? HashAndCipher.sha256Hex(account.credentials.cookie)
        let tempId = try tempCoordinator?.registerPreparing(
            platform: .quark,
            accountId: account.id,
            accountFingerprint: fp,
            operationId: UUID().uuidString,
            displayName: file.fname,
            ownership: .yunxTemp,
            cleanupTiming: .afterDownload
        )

        let rootTempId = try await ensureTempRootDir(account: account)
        let subName = PlatformHelpers.uniqueTempFolderName()
        let subDirFid = try await createFolder(name: subName, parentId: rootTempId, account: account)

        if let tempId {
            try? tempCoordinator?.attachRemoteObject(id: tempId, remoteObjectId: subDirFid, remoteParentId: rootTempId, usageState: .preparing)
        }

        do {
            let savedFids = try await performSave(
                session: session,
                files: [file],
                toDirId: subDirFid,
                account: account
            )
            guard let savedFid = savedFids.first else {
                throw YunXError.server(code: "SAVE", message: "临时转存未返回文件 ID")
            }
            let personalLink = try await getPersonalDownloadLink(
                file: ShareFile(fid: savedFid, fname: file.fname, fsize: file.fsize),
                account: account
            )
            return DownloadLink(
                fid: file.fid,
                filename: file.fname,
                downloadUrl: personalLink.downloadUrl,
                size: personalLink.size > 0 ? personalLink.size : file.fsize,
                cleanupDirFid: subDirFid,
                headers: personalLink.headers,
                tempTransferId: tempId
            )
        } catch {
            // 尚未产出直链即失败：立即删除刚刚创建的临时目录
            _ = await cleanupTempObject(remoteObjectId: subDirFid, account: account)
            if let tempId {
                try? tempCoordinator?.markImmediateCleanupOutcome(id: tempId, outcome: .deleted)
            }
            throw error
        }
    }

    private func ensureTempRootDir(account: CloudAccountRecord) async throws -> String {
        let rootFiles = try await listPersonalFiles(dirId: "0", account: account)
        if let existing = rootFiles.first(where: { $0.isdir && $0.fname == Self.tempRootFolderName }) {
            return existing.fid
        }
        return try await createFolder(name: Self.tempRootFolderName, parentId: "0", account: account)
    }

    private func performSave(
        session: ShareSession,
        files: [ShareFile],
        toDirId: String,
        account: CloudAccountRecord
    ) async throws -> [String] {
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/share/sharepage/save?pr=ucpro&fr=pc")!
        let pdir = files.first?.pdirFid ?? "0"
        let resp = try await httpClient.postJson(url, headers: baseHeaders(cookie: account.credentials.cookie), jsonObject: [
            "pwd_id": session.shareId,
            "stoken": session.stoken,
            "pdir_fid": pdir,
            "to_pdir_fid": toDirId,
            "fid_list": files.map(\.fid),
            "fid_token_list": files.map(\.fidToken),
            "scene": "link"
        ])
        mergePassiveCookies(from: resp, account: account)
        let data = try parseEnvelopeData(resp)
        let taskId = PlatformHelpers.jsonString(data["task_id"])
        if taskId.isEmpty {
            let saveAs = data["save_as"] as? [String: Any]
            return (saveAs?["save_as_top_fids"] as? [String]) ?? []
        }
        let taskData = try await pollTask(taskId: taskId, account: account, maxPolls: 15)
        let saveAs = taskData["save_as"] as? [String: Any]
        return (saveAs?["save_as_top_fids"] as? [String]) ?? []
    }

    private func pollTask(taskId: String, account: CloudAccountRecord, maxPolls: Int) async throws -> [String: Any] {
        for retry in 0..<maxPolls {
            let url = URL(string: "\(Self.apiBase)/1/clouddrive/task?pr=ucpro&fr=pc&task_id=\(UploadSigning.escapeRFC3986(taskId))&retry_index=\(retry)")!
            let resp = try await httpClient.get(url, headers: baseHeaders(cookie: account.credentials.cookie))
            mergePassiveCookies(from: resp, account: account)
            let data = try parseEnvelopeData(resp)
            let status = PlatformHelpers.jsonInt(data["status"])
            let taskStatus = PlatformHelpers.jsonInt(data["task_status"])
            let finishedAt = PlatformHelpers.jsonInt64(data["finished_at"])
            if finishedAt > 0 || status == 2 || taskStatus == 2 {
                return data
            }
            if status == 3 || taskStatus == 3 {
                throw YunXError.server(code: "TASK", message: PlatformHelpers.jsonString(data["message"]).nilIfEmpty ?? "夸克异步任务失败")
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw YunXError.network("夸克任务轮询超时")
    }

    public func cleanupTempObject(remoteObjectId: String, account: CloudAccountRecord) async -> RemoteCleanupOutcome {
        do {
            try await delete(files: [ShareFile(fid: remoteObjectId, fname: "")], account: account)
            return .deleted
        } catch let err as YunXError {
            switch err {
            case .authExpired:
                return .authOrOwnershipMismatch(err.localizedDescription)
            case .server(let code, let msg):
                if code == "21001" || msg.contains("不存在") {
                    return .alreadyGone
                }
                return .retryableFailure(msg)
            default:
                return .retryableFailure(err.localizedDescription)
            }
        } catch {
            return .retryableFailure(error.localizedDescription)
        }
    }

    public func saveFromShare(session: ShareSession, files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        let fresh = try await refreshIfNeeded(account)
        let target = targetDirId.isEmpty ? "0" : targetDirId
        _ = try await performSave(session: session, files: files, toDirId: target, account: fresh)
    }

    // MARK: - Personal Cloud Drive

    public func listPersonalFiles(dirId: String, account: CloudAccountRecord) async throws -> [ShareFile] {
        let fresh = try await refreshIfNeeded(account)
        let pdir = dirId.isEmpty ? "0" : dirId
        var out = [ShareFile]()
        var page = 1
        while page <= 100 {
            var comps = URLComponents(string: "\(Self.apiBase)/1/clouddrive/file/sort")!
            comps.queryItems = [
                URLQueryItem(name: "pr", value: "ucpro"),
                URLQueryItem(name: "fr", value: "pc"),
                URLQueryItem(name: "uc_param_str", value: ""),
                URLQueryItem(name: "pdir_fid", value: pdir),
                URLQueryItem(name: "_page", value: String(page)),
                URLQueryItem(name: "_size", value: "100"),
                URLQueryItem(name: "_fetch_total", value: "1"),
                URLQueryItem(name: "_fetch_sub_dirs", value: "0"),
                URLQueryItem(name: "_sort", value: "file_type:asc,updated_at:desc"),
                URLQueryItem(name: "fetch_all_file", value: "1"),
                URLQueryItem(name: "fetch_risk_file_name", value: "1")
            ]
            var headers = baseHeaders(cookie: fresh.credentials.cookie)
            headers["Origin"] = Self.origin
            headers["Referer"] = Self.referer
            let resp = try await httpClient.get(comps.url!, headers: headers)
            mergePassiveCookies(from: resp, account: fresh)
            let data = try parseEnvelopeData(resp)
            let list = (data["list"] as? [[String: Any]]) ?? []
            for item in list {
                out.append(mapFile(item, pdirFallback: pdir, accountCookie: fresh.credentials.cookie))
            }
            if list.count < 100 { break }
            page += 1
        }
        return out
    }

    public func getPersonalDownloadLink(file: ShareFile, account: CloudAccountRecord) async throws -> DownloadLink {
        let fresh = try await refreshIfNeeded(account)
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/file/download?pr=ucpro&fr=pc&sys=win32&ve=3.23.2")!
        let resp = try await httpClient.postJson(url, headers: baseHeaders(cookie: fresh.credentials.cookie), jsonObject: [
            "fids": [file.fid]
        ])
        mergePassiveCookies(from: resp, account: fresh)
        let obj = try resp.jsonObject()
        let code = PlatformHelpers.jsonInt(obj["code"])
        let status = PlatformHelpers.jsonInt(obj["status"])
        guard (status == 200 || code == 0),
              let arr = obj["data"] as? [[String: Any]],
              let first = arr.first,
              let dlUrl = first["download_url"] as? String, !dlUrl.isEmpty else {
            throw YunXError.server(code: String(code), message: (obj["message"] as? String) ?? "获取下载直链失败")
        }
        let latest = (try? accountStore.cloudAccount(platform: .quark, id: fresh.id)) ?? fresh
        return DownloadLink(
            fid: file.fid,
            filename: file.fname,
            downloadUrl: dlUrl,
            size: PlatformHelpers.jsonInt64(first["size"]) > 0 ? PlatformHelpers.jsonInt64(first["size"]) : file.fsize,
            headers: [
                "Cookie": latest.credentials.cookie,
                "User-Agent": Self.apiUserAgent,
                "Referer": Self.referer
            ]
        )
    }

    public func getQuota(account: CloudAccountRecord) async throws -> QuotaInfo {
        let fresh = try await refreshIfNeeded(account)
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/member?pr=ucpro&fr=pc&fetch_subscribe=true&_ch=home")!
        let resp = try await httpClient.get(url, headers: baseHeaders(cookie: fresh.credentials.cookie))
        mergePassiveCookies(from: resp, account: fresh)
        let data = try parseEnvelopeData(resp)
        return QuotaInfo(
            used: PlatformHelpers.jsonInt64(data["use_capacity"]),
            total: PlatformHelpers.jsonInt64(data["total_capacity"])
        )
    }

    public func createFolder(name: String, parentId: String, account: CloudAccountRecord) async throws -> String {
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/file?pr=ucpro&fr=pc")!
        let resp = try await httpClient.postJson(url, headers: baseHeaders(cookie: account.credentials.cookie), jsonObject: [
            "pdir_fid": parentId.isEmpty ? "0" : parentId,
            "file_name": name,
            "dir_path": "",
            "dir_init_lock": false
        ])
        mergePassiveCookies(from: resp, account: account)
        let data = try parseEnvelopeData(resp)
        let fid = PlatformHelpers.jsonString(data["fid"])
        guard !fid.isEmpty else { throw YunXError.server(code: "MKDIR", message: "创建文件夹未返回 fid") }
        return fid
    }

    public func rename(file: ShareFile, newName: String, account: CloudAccountRecord) async throws {
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/file/rename?pr=ucpro&fr=pc&uc_param_str=")!
        let resp = try await httpClient.postJson(url, headers: baseHeaders(cookie: account.credentials.cookie), jsonObject: [
            "fid": file.fid,
            "file_name": newName
        ])
        mergePassiveCookies(from: resp, account: account)
        _ = try parseEnvelope(resp)
    }

    public func move(files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/file/move?pr=ucpro&fr=pc&uc_param_str=")!
        let resp = try await httpClient.postJson(url, headers: baseHeaders(cookie: account.credentials.cookie), jsonObject: [
            "action_type": 1,
            "to_pdir_fid": targetDirId.isEmpty ? "0" : targetDirId,
            "filelist": files.map(\.fid),
            "exclude_fids": [String]()
        ])
        mergePassiveCookies(from: resp, account: account)
        let data = try parseEnvelopeData(resp)
        let taskId = PlatformHelpers.jsonString(data["task_id"])
        if !taskId.isEmpty {
            _ = try await pollTask(taskId: taskId, account: account, maxPolls: 15)
        }
    }

    public func delete(files: [ShareFile], account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/file/delete?pr=ucpro&fr=pc&uc_param_str=")!
        let resp = try await httpClient.postJson(url, headers: baseHeaders(cookie: account.credentials.cookie), jsonObject: [
            "action_type": 2,
            "filelist": files.map(\.fid),
            "exclude_fids": [String]()
        ])
        mergePassiveCookies(from: resp, account: account)
        let data = try parseEnvelopeData(resp)
        let taskId = PlatformHelpers.jsonString(data["task_id"])
        if !taskId.isEmpty {
            _ = try await pollTask(taskId: taskId, account: account, maxPolls: 15)
        }
    }

    public func createShare(request: CloudShareCreateRequest, account: CloudAccountRecord) async throws -> ShareInfo {
        let expiredType = try ShareExpire.quarkOrUcExpiredType(request.expiredType)
        let hasPwd = !request.passcode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var body: [String: Any] = [
            "fid_list": request.files.map(\.fid),
            "title": request.title,
            "url_type": hasPwd ? 2 : 1,
            "expired_type": expiredType,
            "support_error_code": ["41060"]
        ]
        if hasPwd {
            body["passcode"] = request.passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let shareURL = URL(string: "\(Self.apiBase)/1/clouddrive/share?pr=ucpro&fr=pc&uc_param_str=")!
        let resp = try await httpClient.postJson(shareURL, headers: baseHeaders(cookie: account.credentials.cookie), jsonObject: body)
        let data = try parseEnvelopeData(resp)
        let taskId = PlatformHelpers.jsonString(data["task_id"])
        let taskData = try await pollTask(taskId: taskId, account: account, maxPolls: 15)
        let shareId = PlatformHelpers.jsonString(taskData["share_id"])
        let pwdURL = URL(string: "\(Self.apiBase)/1/clouddrive/share/password?pr=ucpro&fr=pc&uc_param_str=")!
        let pwdResp = try await httpClient.postJson(pwdURL, headers: baseHeaders(cookie: account.credentials.cookie), jsonObject: ["share_id": shareId])
        let pwdData = try parseEnvelopeData(pwdResp)
        return ShareInfo(
            shareUrl: PlatformHelpers.jsonString(pwdData["share_url"]),
            passcode: PlatformHelpers.jsonString(pwdData["passcode"]),
            pwdId: PlatformHelpers.jsonString(pwdData["pwd_id"]),
            title: PlatformHelpers.jsonString(pwdData["title"]),
            expiredType: PlatformHelpers.jsonInt(pwdData["expired_type"])
        )
    }

    public func upload(file: UploadSource, io: UploadIo, parentId: String, account: CloudAccountRecord) async throws {
        let fresh = try await refreshIfNeeded(account)
        try await QuarkUCUploadShared.upload(
            apiBase: Self.apiBase,
            productParam: "ucpro",
            origin: Self.origin,
            referer: Self.referer,
            apiUserAgent: Self.apiUserAgent,
            cookie: fresh.credentials.cookie,
            parentId: parentId.isEmpty ? "0" : parentId,
            file: file,
            io: io,
            httpClient: httpClient
        )
    }

    public func downloadHeaders(link: DownloadLink, account: CloudAccountRecord?) -> [String: String] {
        if !link.headers.isEmpty { return link.headers }
        if !link.guestCookie.isEmpty {
            return ["Cookie": link.guestCookie, "User-Agent": Self.apiUserAgent, "Referer": Self.referer]
        }
        return [
            "Cookie": account?.credentials.cookie ?? "",
            "User-Agent": Self.apiUserAgent,
            "Referer": Self.referer
        ]
    }

    // MARK: - Helpers

    private func baseHeaders(cookie: String) -> [String: String] {
        var h: [String: String] = [
            "User-Agent": Self.apiUserAgent,
            "Accept": "application/json, text/plain, */*",
            "Origin": Self.origin,
            "Referer": Self.referer
        ]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    @discardableResult
    private func parseEnvelope(_ resp: HTTPResponse) throws -> [String: Any] {
        let obj = try resp.jsonObject()
        let code = PlatformHelpers.jsonInt(obj["code"])
        let status = PlatformHelpers.jsonInt(obj["status"])
        if resp.statusCode == 401 || code == 31001 || code == 14001 {
            throw YunXError.authExpired((obj["message"] as? String) ?? "夸克登录状态已失效")
        }
        guard (status == 200 || status == 0) && code == 0 && resp.isSuccessful else {
            let msg = (obj["message"] as? String) ?? "夸克请求失败"
            throw YunXError.server(code: String(code), message: msg)
        }
        return obj
    }

    private func parseEnvelopeData(_ resp: HTTPResponse) throws -> [String: Any] {
        let obj = try parseEnvelope(resp)
        return (obj["data"] as? [String: Any]) ?? [:]
    }

    private func mapFile(_ item: [String: Any], pdirFallback: String, accountCookie: String = "") -> ShareFile {
        let fid = PlatformHelpers.jsonString(item["fid"])
        let fname = (item["file_name"] as? String) ?? (item["fname"] as? String) ?? ""
        let fsize = PlatformHelpers.jsonInt64(item["size"] ?? item["fsize"])
        let isdir = PlatformHelpers.jsonBool(item["dir"] ?? item["isdir"])
        let pdir = (item["pdir_fid"] as? String) ?? pdirFallback
        let token = (item["share_fid_token"] as? String) ?? (item["fid_token"] as? String) ?? ""
        let updated = PlatformHelpers.jsonString(item["updated_at"])
        let thumbURL = (item["thumbnail"] as? String) ?? (item["preview_url"] as? String)
        let thumb = FileThumbnail.make(
            url: thumbURL,
            headers: ["User-Agent": Self.apiUserAgent, "Referer": Self.referer],
            authHost: "drive-pc.quark.cn",
            authHeaders: accountCookie.isEmpty ? nil : ["Cookie": accountCookie, "User-Agent": Self.apiUserAgent, "Referer": Self.referer]
        )
        return ShareFile(fid: fid, fname: fname, fsize: fsize, isdir: isdir, pdirFid: pdir, fidToken: token, modifyTime: updated, thumbnail: thumb)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
