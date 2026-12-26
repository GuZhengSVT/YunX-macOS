// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (UCApi.kt / UCConstants.kt / UCResolveRepository.kt / UCCoudViewModel.kt)

import Foundation
import YunXCore
import YunXEngine

public final class UCAdapter: CloudDriveAdapter, @unchecked Sendable {
    public static let userAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    public static let cloudUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) uc-cloud-drive/1.6.1 Chrome/100.0.4896.160 Electron/18.3.5.16-b62cf9c50d Safari/537.36 Channel/ucpan_other_ch"
    public static let guestUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) uc-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch"
    public static let guestSecChUa = "\"Not=A?Brand\";v=\"99\", \"Chromium\";v=\"100\", \"Google Chrome\";v=\"100\""

    public static let apiBase = "https://pc-api.uc.cn"
    public static let origin = "https://drive.uc.cn"
    public static let referer = "https://drive.uc.cn/"
    private static let puusRefreshIntervalMs: Int64 = 90 * 60 * 1000
    private static let videoExtensions: Set<String> = ["mp4", "mkv", "mov", "avi", "webm", "flv", "ts", "m3u8", "wmv", "rmvb"]

    public let platform: CloudPlatform = .uc
    public let rootFolderId = "0"
    public let supportsGuestBrowse = true
    public let supportsGuestDownload = true
    public let supportsSaveToCloud = true
    public let supportsCreateShare = true
    public let passcodeMode: PasscodeMode = .optional
    public let supportsMultiSourceDownload = true

    private let httpClient: HTTPClient
    private let accountStore: AccountStore
    private let guestPugs = LockedBox<String>("")

    public init(httpClient: HTTPClient = .shared, accountStore: AccountStore) {
        self.httpClient = httpClient
        self.accountStore = accountStore
    }

    public static func isValidCookieShape(_ cookie: String) -> Bool {
        cookie.contains("__pus=") && cookie.contains("__puus=")
    }

    public func validateCredentials(_ creds: CloudAccountCredentials) async throws -> String {
        let cookie = creds.cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidCookieShape(cookie) else {
            throw YunXError.invalidArgument("UC Cookie 缺少 __pus 或 __puus")
        }
        let url = URL(string: "https://drive.uc.cn/account/info")!
        let resp = try await httpClient.get(url, headers: [
            "Cookie": cookie,
            "User-Agent": Self.userAgent,
            "Referer": Self.referer
        ], allowRedirects: false, timeout: 15)
        guard resp.isSuccessful else {
            throw YunXError.network("UC 网盘账号验证请求失败（HTTP \(resp.statusCode)），请稍后重试")
        }
        let obj = try resp.jsonObject()
        guard PlatformHelpers.jsonBool(obj["success"]) else {
            throw YunXError.authExpired("UC Cookie 已失效，请重新登录")
        }
        let data = obj["data"] as? [String: Any]
        return (data?["nickname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? "UC 用户"
    }

    public func refreshIfNeeded(_ account: CloudAccountRecord) async throws -> CloudAccountRecord {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        guard nowMs - account.metadata.updatedAt >= Self.puusRefreshIntervalMs else { return account }
        let stripped = PlatformHelpers.removeCookie(named: "__puus", from: account.credentials.cookie)
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/config?pr=UCBrowser&fr=pc")!
        let resp = try await httpClient.get(url, headers: [
            "Cookie": stripped,
            "User-Agent": Self.userAgent,
            "Referer": Self.referer
        ])
        let merged = PlatformHelpers.mergeCookies(
            existing: account.credentials.cookie,
            setCookies: resp.setCookies,
            filterKeys: ["__puus", "__pus"]
        )
        guard merged != account.credentials.cookie else { return account }
        var creds = account.credentials
        creds.cookie = merged
        return try accountStore.saveCloudAccount(
            platform: .uc,
            credentials: creds,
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
            platform: .uc,
            credentials: creds,
            nickname: account.metadata.nickname,
            explicitId: account.id,
            forcePrimary: account.metadata.isPrimary,
            remark: account.metadata.remark
        )
    }

    // MARK: - Share Browsing & Direct Link

    public func createShareSession(shareId: String, passcode: String, account: CloudAccountRecord?) async throws -> ShareSession {
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/share/sharepage/token?pr=UCBrowser&fr=pc")!
        let resp = try await httpClient.postJson(url, headers: webHeaders(cookie: account?.credentials.cookie ?? ""), jsonObject: [
            "pwd_id": shareId,
            "passcode": passcode,
            "share_for_transfer": true
        ])
        mergePassiveCookies(from: resp, account: account)
        let data = try parseEnvelopeData(resp)
        return ShareSession(
            platform: .uc,
            shareId: shareId,
            stoken: PlatformHelpers.jsonString(data["stoken"]),
            title: PlatformHelpers.jsonString(data["title"]),
            passcode: passcode,
            isGuest: account == nil
        )
    }

    public func listShareFiles(session: ShareSession, dirId: String, account: CloudAccountRecord?) async throws -> [ShareFile] {
        let pdir = dirId.isEmpty ? "0" : dirId
        var out = [ShareFile]()
        var page = 1
        while page <= 100 {
            var comps = URLComponents(string: "\(Self.apiBase)/1/clouddrive/transfer_share/detail")!
            comps.queryItems = [
                URLQueryItem(name: "entry", value: "ft"),
                URLQueryItem(name: "fr", value: "pc"),
                URLQueryItem(name: "pr", value: "UCBrowser"),
                URLQueryItem(name: "pwd_id", value: session.shareId),
                URLQueryItem(name: "pdir_fid", value: pdir),
                URLQueryItem(name: "fetch_file_list", value: "1"),
                URLQueryItem(name: "passcode", value: ""),
                URLQueryItem(name: "_page", value: String(page)),
                URLQueryItem(name: "_size", value: "50"),
                URLQueryItem(name: "_fetch_total", value: "1"),
                URLQueryItem(name: "_fetch_task", value: "1"),
                URLQueryItem(name: "_fetch_share", value: "1"),
                URLQueryItem(name: "_sort", value: ""),
                URLQueryItem(name: "stoken", value: session.stoken)
            ]
            var headers = webHeaders(cookie: account?.credentials.cookie ?? "")
            headers["Origin"] = "https://fast.uc.cn"
            headers["Referer"] = "https://fast.uc.cn/"
            let resp = try await httpClient.get(comps.url!, headers: headers)
            mergePassiveCookies(from: resp, account: account)
            let data = try parseEnvelopeData(resp)
            let detailInfo = data["detail_info"] as? [String: Any]
            let list = (data["list"] as? [[String: Any]]) ?? (detailInfo?["list"] as? [[String: Any]]) ?? []
            for item in list {
                out.append(mapFile(item, pdirFallback: pdir))
            }
            if list.count < 50 { break }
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
            let ext = (file.fname as NSString).pathExtension.lowercased()
            if Self.videoExtensions.contains(ext),
               let previewUrl = try? await getVideoPreviewUrl(session: session, file: file, cookie: fresh.credentials.cookie) {
                return DownloadLink(
                    fid: file.fid,
                    filename: file.fname,
                    downloadUrl: previewUrl,
                    size: file.fsize,
                    headers: [
                        "Cookie": fresh.credentials.cookie,
                        "User-Agent": Self.userAgent,
                        "Referer": Self.referer,
                        "Origin": Self.origin
                    ]
                )
            }
            let url = URL(string: "\(Self.apiBase)/1/clouddrive/file/download?entry=ft&fr=pc&pr=UCBrowser")!
            let resp = try await httpClient.postJson(url, headers: webHeaders(cookie: fresh.credentials.cookie), jsonObject: [
                "fids": [file.fid],
                "pwd_id": session.shareId,
                "stoken": session.stoken,
                "fids_token": [file.fidToken]
            ])
            mergePassiveCookies(from: resp, account: fresh)
            let obj = try resp.jsonObject()
            guard let arr = obj["data"] as? [[String: Any]],
                  let first = arr.first,
                  let dlUrl = first["download_url"] as? String, !dlUrl.isEmpty else {
                throw YunXError.server(code: PlatformHelpers.jsonString(obj["code"]), message: (obj["message"] as? String) ?? "UC 获取下载直链失败")
            }
            let latest = (try? accountStore.cloudAccount(platform: .uc, id: fresh.id)) ?? fresh
            return DownloadLink(
                fid: file.fid,
                filename: file.fname,
                downloadUrl: dlUrl,
                size: PlatformHelpers.jsonInt64(first["size"]) > 0 ? PlatformHelpers.jsonInt64(first["size"]) : file.fsize,
                headers: [
                    "Cookie": latest.credentials.cookie,
                    "User-Agent": Self.userAgent,
                    "Referer": Self.referer,
                    "Origin": Self.origin
                ]
            )
        } else {
            return try await getGuestDownloadLink(session: session, file: file)
        }
    }

    private func getGuestDownloadLink(session: ShareSession, file: ShareFile) async throws -> DownloadLink {
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/file/download?entry=ft&fr=pc&pr=UCBrowser")!
        let existingPugs = guestPugs.get()
        var headers: [String: String] = [
            "User-Agent": Self.guestUA,
            "Sec-Ch-Ua": Self.guestSecChUa,
            "Origin": Self.origin,
            "Referer": Self.referer,
            "Accept": "application/json, text/plain, */*"
        ]
        if !existingPugs.isEmpty { headers["Cookie"] = existingPugs }

        let resp = try await httpClient.postJson(url, headers: headers, jsonObject: [
            "fids": [file.fid],
            "pwd_id": session.shareId,
            "stoken": session.stoken,
            "fids_token": [file.fidToken]
        ])
        let pugsFromResp = PlatformHelpers.mergeCookies(existing: "", setCookies: resp.setCookies, filterKeys: ["__pugs"])
        if !pugsFromResp.isEmpty { guestPugs.set(pugsFromResp) }
        let effectivePugs = !pugsFromResp.isEmpty ? pugsFromResp : existingPugs

        let obj = try resp.jsonObject()
        let code = PlatformHelpers.jsonInt(obj["code"])
        if code == 31001 { throw YunXError.loginRequired("需要登录 UC 网盘后下载") }
        if code == 23018 { throw YunXError.loginRequired("超出游客下载限制，请登录 UC 账号") }
        guard let arr = obj["data"] as? [[String: Any]],
              let first = arr.first,
              let dlUrl = first["download_url"] as? String, !dlUrl.isEmpty else {
            throw YunXError.server(code: String(code), message: (obj["message"] as? String) ?? "UC 游客取链失败")
        }
        return DownloadLink(
            fid: file.fid,
            filename: file.fname,
            downloadUrl: dlUrl,
            size: PlatformHelpers.jsonInt64(first["size"]) > 0 ? PlatformHelpers.jsonInt64(first["size"]) : file.fsize,
            guestCookie: effectivePugs,
            headers: [
                "Cookie": effectivePugs,
                "User-Agent": Self.guestUA,
                "Sec-Ch-Ua": Self.guestSecChUa,
                "Origin": Self.origin,
                "Referer": Self.referer
            ]
        )
    }

    private func getVideoPreviewUrl(session: ShareSession, file: ShareFile, cookie: String) async throws -> String {
        var comps = URLComponents(string: "\(Self.apiBase)/1/clouddrive/share/sharepage/video_preview")!
        comps.queryItems = [
            URLQueryItem(name: "pr", value: "UCBrowser"),
            URLQueryItem(name: "fr", value: "h5"),
            URLQueryItem(name: "pwd_id", value: session.shareId),
            URLQueryItem(name: "stoken", value: session.stoken),
            URLQueryItem(name: "fid", value: file.fid),
            URLQueryItem(name: "fid_token", value: file.fidToken)
        ]
        var headers = webHeaders(cookie: cookie)
        headers["Content-Type"] = "application/json"
        let resp = try await httpClient.get(comps.url!, headers: headers)
        let data = try parseEnvelopeData(resp)
        let playInfo = data["play_info"] as? [String: Any]
        guard let url = playInfo?["url"] as? String, !url.isEmpty else {
            throw YunXError.server(code: "PREVIEW", message: "未返回原画直链")
        }
        return url
    }

    public func saveFromShare(session: ShareSession, files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        let fresh = try await refreshIfNeeded(account)
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/share/sharepage/save?pr=UCBrowser&fr=pc")!
        let pdir = files.first?.pdirFid ?? "0"
        let resp = try await httpClient.postJson(url, headers: webHeaders(cookie: fresh.credentials.cookie), jsonObject: [
            "pwd_id": session.shareId,
            "stoken": session.stoken,
            "pdir_fid": pdir,
            "to_pdir_fid": targetDirId.isEmpty ? "0" : targetDirId,
            "fid_list": files.map(\.fid),
            "fid_token_list": files.map(\.fidToken),
            "scene": "link"
        ])
        mergePassiveCookies(from: resp, account: fresh)
        let data = try parseEnvelopeData(resp)
        let taskId = PlatformHelpers.jsonString(data["task_id"])
        if !taskId.isEmpty {
            _ = try await pollTask(taskId: taskId, account: fresh)
        }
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
                URLQueryItem(name: "pr", value: "UCBrowser"),
                URLQueryItem(name: "fr", value: "pc"),
                URLQueryItem(name: "pdir_fid", value: pdir),
                URLQueryItem(name: "_page", value: String(page)),
                URLQueryItem(name: "_size", value: "100"),
                URLQueryItem(name: "_fetch_total", value: "1"),
                URLQueryItem(name: "_fetch_sub_dirs", value: "0"),
                URLQueryItem(name: "_sort", value: "file_type:asc,updated_at:desc")
            ]
            let resp = try await httpClient.get(comps.url!, headers: cloudHeaders(cookie: fresh.credentials.cookie))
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
        let ext = (file.fname as NSString).pathExtension.lowercased()
        if Self.videoExtensions.contains(ext) {
            // 绕过非 VIP 视频宣传片替换：尝试短期自建分享直链或转码 HLS
            if let shareVideo = try? await ucVideoViaSelfShare(file: file, account: fresh) {
                return shareVideo
            }
            if let hlsPlay = try? await getPlayLink(fid: file.fid, account: fresh) {
                return DownloadLink(
                    fid: file.fid,
                    filename: file.fname,
                    downloadUrl: hlsPlay.url,
                    size: -1,
                    isHls: hlsPlay.isHls,
                    headers: [
                        "Cookie": fresh.credentials.cookie,
                        "User-Agent": Self.cloudUA,
                        "Origin": Self.origin,
                        "Referer": Self.referer
                    ]
                )
            }
        }
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/file/download?entry=ft&fr=pc&pr=UCBrowser")!
        let resp = try await httpClient.postJson(url, headers: cloudHeaders(cookie: fresh.credentials.cookie), jsonObject: [
            "fids": [file.fid]
        ])
        mergePassiveCookies(from: resp, account: fresh)
        let obj = try resp.jsonObject()
        guard let arr = obj["data"] as? [[String: Any]],
              let first = arr.first,
              let dlUrl = first["download_url"] as? String, !dlUrl.isEmpty else {
            throw YunXError.server(code: PlatformHelpers.jsonString(obj["code"]), message: (obj["message"] as? String) ?? "UC 下载直链获取失败")
        }
        let latest = (try? accountStore.cloudAccount(platform: .uc, id: fresh.id)) ?? fresh
        return DownloadLink(
            fid: file.fid,
            filename: file.fname,
            downloadUrl: dlUrl,
            size: PlatformHelpers.jsonInt64(first["size"]) > 0 ? PlatformHelpers.jsonInt64(first["size"]) : file.fsize,
            headers: [
                "Cookie": latest.credentials.cookie,
                "User-Agent": Self.userAgent,
                "Origin": Self.origin,
                "Referer": Self.referer
            ]
        )
    }

    private func ucVideoViaSelfShare(file: ShareFile, account: CloudAccountRecord) async throws -> DownloadLink {
        let info = try await createShare(
            request: CloudShareCreateRequest(files: [file], title: file.fname, passcode: "", expiredType: ShareExpire.oneDay),
            account: account
        )
        guard !info.pwdId.isEmpty else {
            throw YunXError.server(code: "SHARE", message: "未获取到 pwd_id")
        }
        let session = try await createShareSession(shareId: info.pwdId, passcode: "", account: account)
        let items = try await listShareFiles(session: session, dirId: "0", account: account)
        guard let target = items.first(where: { !$0.isdir }) else {
            throw YunXError.server(code: "SHARE", message: "自建分享列表为空")
        }
        let previewUrl = try await getVideoPreviewUrl(session: session, file: target, cookie: account.credentials.cookie)
        return DownloadLink(
            fid: file.fid,
            filename: file.fname,
            downloadUrl: previewUrl,
            size: file.fsize,
            headers: [
                "Cookie": account.credentials.cookie,
                "User-Agent": Self.userAgent,
                "Origin": Self.origin,
                "Referer": Self.referer
            ]
        )
    }

    private func getPlayLink(fid: String, account: CloudAccountRecord) async throws -> PlayLink {
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/file/v2/play/project?pr=UCBrowser&fr=pc")!
        let resp = try await httpClient.postJson(url, headers: cloudHeaders(cookie: account.credentials.cookie), jsonObject: [
            "fid": fid,
            "resolutions": "low,normal,high,super,2k,4k",
            "supports": "fmp4_av,m3u8,dolby_vision"
        ])
        let data = try parseEnvelopeData(resp)
        let list = (data["video_list"] as? [[String: Any]]) ?? []
        for entry in list {
            if let vi = entry["video_info"] as? [String: Any],
               let u = vi["url"] as? String, !u.isEmpty {
                let fmt = (vi["format"] as? String) ?? ""
                return PlayLink(
                    url: u,
                    resolution: (entry["resolution"] as? String) ?? "",
                    format: fmt,
                    isHls: fmt.lowercased() == "m3u8" || u.lowercased().contains(".m3u8")
                )
            }
        }
        throw YunXError.server(code: "PLAY", message: "无可用转码流")
    }

    public func getQuota(account: CloudAccountRecord) async throws -> QuotaInfo {
        let fresh = try await refreshIfNeeded(account)
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/member?pr=UCBrowser&fr=pc&fetch_subscribe=true&_ch=home")!
        let resp = try await httpClient.get(url, headers: cloudHeaders(cookie: fresh.credentials.cookie))
        mergePassiveCookies(from: resp, account: fresh)
        let data = try parseEnvelopeData(resp)
        return QuotaInfo(used: PlatformHelpers.jsonInt64(data["use_capacity"]), total: PlatformHelpers.jsonInt64(data["total_capacity"]))
    }

    public func createFolder(name: String, parentId: String, account: CloudAccountRecord) async throws -> String {
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/file?pr=UCBrowser&fr=pc")!
        let resp = try await httpClient.postJson(url, headers: webHeaders(cookie: account.credentials.cookie), jsonObject: [
            "pdir_fid": parentId.isEmpty ? "0" : parentId,
            "file_name": name,
            "dir_path": "",
            "dir_init_lock": false
        ])
        mergePassiveCookies(from: resp, account: account)
        let data = try parseEnvelopeData(resp)
        return PlatformHelpers.jsonString(data["fid"])
    }

    public func rename(file: ShareFile, newName: String, account: CloudAccountRecord) async throws {
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/file/rename?pr=UCBrowser&fr=pc")!
        let resp = try await httpClient.postJson(url, headers: webHeaders(cookie: account.credentials.cookie), jsonObject: [
            "fid": file.fid,
            "file_name": newName
        ])
        mergePassiveCookies(from: resp, account: account)
        _ = try parseEnvelope(resp)
    }

    public func move(files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/file/move?pr=UCBrowser&fr=pc")!
        let resp = try await httpClient.postJson(url, headers: webHeaders(cookie: account.credentials.cookie), jsonObject: [
            "action_type": 1,
            "to_pdir_fid": targetDirId.isEmpty ? "0" : targetDirId,
            "filelist": files.map(\.fid),
            "exclude_fids": [String]()
        ])
        mergePassiveCookies(from: resp, account: account)
        let data = try parseEnvelopeData(resp)
        let taskId = PlatformHelpers.jsonString(data["task_id"])
        if !taskId.isEmpty { _ = try await pollTask(taskId: taskId, account: account) }
    }

    public func delete(files: [ShareFile], account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let url = URL(string: "\(Self.apiBase)/1/clouddrive/file/delete?pr=UCBrowser&fr=pc")!
        let resp = try await httpClient.postJson(url, headers: webHeaders(cookie: account.credentials.cookie), jsonObject: [
            "action_type": 2,
            "filelist": files.map(\.fid),
            "exclude_fids": [String]()
        ])
        mergePassiveCookies(from: resp, account: account)
        let data = try parseEnvelopeData(resp)
        let taskId = PlatformHelpers.jsonString(data["task_id"])
        if !taskId.isEmpty { _ = try await pollTask(taskId: taskId, account: account) }
    }

    public func createShare(request: CloudShareCreateRequest, account: CloudAccountRecord) async throws -> ShareInfo {
        let expiredType = try ShareExpire.quarkOrUcExpiredType(request.expiredType)
        let hasPwd = !request.passcode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var body: [String: Any] = [
            "fid_list": request.files.map(\.fid),
            "title": request.title,
            "url_type": hasPwd ? 2 : 1,
            "expired_type": expiredType,
            "public_search": hasPwd ? 0 : 1
        ]
        if hasPwd { body["passcode"] = request.passcode.trimmingCharacters(in: .whitespacesAndNewlines) }
        let shareURL = URL(string: "\(Self.apiBase)/1/clouddrive/share?pr=UCBrowser&fr=pc")!
        let resp = try await httpClient.postJson(shareURL, headers: webHeaders(cookie: account.credentials.cookie), jsonObject: body)
        let data = try parseEnvelopeData(resp)
        let taskId = PlatformHelpers.jsonString(data["task_id"])
        let taskData = try await pollTask(taskId: taskId, account: account)
        let shareId = PlatformHelpers.jsonString(taskData["share_id"])
        let pwdURL = URL(string: "\(Self.apiBase)/1/clouddrive/share/password?pr=UCBrowser&fr=pc")!
        let pwdResp = try await httpClient.postJson(pwdURL, headers: webHeaders(cookie: account.credentials.cookie), jsonObject: ["share_id": shareId])
        let pwdData = try parseEnvelopeData(pwdResp)
        var pwdId = PlatformHelpers.jsonString(pwdData["pwd_id"])
        if pwdId.isEmpty, let url = pwdData["share_url"] as? String {
            pwdId = ShareLinkParser.parse(url)?.shareId ?? ""
        }
        return ShareInfo(
            shareUrl: PlatformHelpers.jsonString(pwdData["share_url"]),
            passcode: PlatformHelpers.jsonString(pwdData["passcode"]),
            pwdId: pwdId,
            title: PlatformHelpers.jsonString(pwdData["title"]),
            expiredType: PlatformHelpers.jsonInt(pwdData["expired_type"])
        )
    }

    public func upload(file: UploadSource, io: UploadIo, parentId: String, account: CloudAccountRecord) async throws {
        let fresh = try await refreshIfNeeded(account)
        try await QuarkUCUploadShared.upload(
            apiBase: Self.apiBase,
            productParam: "UCBrowser",
            origin: Self.origin,
            referer: Self.referer,
            apiUserAgent: Self.userAgent,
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
            return [
                "Cookie": link.guestCookie,
                "User-Agent": Self.guestUA,
                "Sec-Ch-Ua": Self.guestSecChUa,
                "Origin": Self.origin,
                "Referer": Self.referer
            ]
        }
        return [
            "Cookie": account?.credentials.cookie ?? "",
            "User-Agent": Self.userAgent,
            "Origin": Self.origin,
            "Referer": Self.referer
        ]
    }

    // MARK: - Helpers

    private func pollTask(taskId: String, account: CloudAccountRecord) async throws -> [String: Any] {
        for retry in 0..<15 {
            let url = URL(string: "\(Self.apiBase)/1/clouddrive/task?pr=UCBrowser&fr=pc&task_id=\(UploadSigning.escapeRFC3986(taskId))&retry_index=\(retry)")!
            let resp = try await httpClient.get(url, headers: webHeaders(cookie: account.credentials.cookie))
            mergePassiveCookies(from: resp, account: account)
            let data = try parseEnvelopeData(resp)
            let status = PlatformHelpers.jsonInt(data["status"])
            let taskStatus = PlatformHelpers.jsonInt(data["task_status"])
            let finishedAt = PlatformHelpers.jsonInt64(data["finished_at"])
            if finishedAt > 0 || status == 2 || taskStatus == 2 { return data }
            if status == 3 || taskStatus == 3 {
                throw YunXError.server(code: "TASK", message: PlatformHelpers.jsonString(data["message"]).nilIfEmpty ?? "UC 异步任务失败")
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw YunXError.network("UC 任务轮询超时")
    }

    private func webHeaders(cookie: String) -> [String: String] {
        var h: [String: String] = [
            "User-Agent": Self.userAgent,
            "Origin": Self.origin,
            "Referer": Self.referer,
            "Accept": "application/json, text/plain, */*"
        ]
        if !cookie.isEmpty { h["Cookie"] = cookie }
        return h
    }

    private func cloudHeaders(cookie: String) -> [String: String] {
        var h: [String: String] = [
            "User-Agent": Self.cloudUA,
            "Origin": Self.origin,
            "Referer": Self.referer,
            "Accept": "application/json, text/plain, */*"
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
            throw YunXError.authExpired((obj["message"] as? String) ?? "UC 登录状态已失效")
        }
        guard (status == 200 || status == 0) && code == 0 && resp.isSuccessful else {
            throw YunXError.server(code: String(code), message: (obj["message"] as? String) ?? "UC 请求失败")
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
            headers: ["User-Agent": Self.cloudUA, "Referer": Self.referer],
            authHost: "pc-api.uc.cn",
            authHeaders: accountCookie.isEmpty ? nil : ["Cookie": accountCookie, "User-Agent": Self.cloudUA, "Origin": Self.origin, "Referer": Self.referer]
        )
        return ShareFile(fid: fid, fname: fname, fsize: fsize, isdir: isdir, pdirFid: pdir, fidToken: token, modifyTime: updated, thumbnail: thumb)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
