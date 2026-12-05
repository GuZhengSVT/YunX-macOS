// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (Pan115Api.kt / Pan115Constants.kt / Pan115ResolveRepository.kt)

import Foundation
import YunXCore
import YunXEngine

public final class Pan115Adapter: CloudDriveAdapter, @unchecked Sendable {
    public static let apiBase = "https://webapi.115.com"
    public static let shareHost = "https://115cdn.com"
    public static let webReferer = "https://115.com/"
    public static let appVersionUrl = "https://appversion.115.com/1/web/1.0/api/chrome"
    public static let webUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36"
    public static let tempRootFolderName = "YunX临时转存"

    public let platform: CloudPlatform = .pan115
    public let rootFolderId = "0"
    public let supportsGuestBrowse = true
    public let supportsGuestDownload = false
    public let supportsSaveToCloud = true
    public let supportsCreateShare = true
    public let passcodeMode: PasscodeMode = .serverGenerated
    public let expireOptions: [Int] = ShareExpire.pan115Options
    public let supportsMultiSourceDownload = false

    private let httpClient: HTTPClient
    private let accountStore: AccountStore
    private let tempCoordinator: TempTransferCoordinator?
    private let clientUA = LockedBox<String>("Mozilla/5.0 115Browser/36.0.1")
    private let versionFetched = LockedBox<Bool>(false)
    private let protocolAllowed = LockedBox<Bool>(false)

    public init(
        httpClient: HTTPClient = .shared,
        accountStore: AccountStore,
        tempCoordinator: TempTransferCoordinator? = nil
    ) {
        self.httpClient = httpClient
        self.accountStore = accountStore
        self.tempCoordinator = tempCoordinator
    }

    public static func isValidCookieShape(_ cookie: String) -> Bool {
        let map = PlatformHelpers.cookieMap(from: cookie)
        return !(map["UID"] ?? "").isEmpty && !(map["SEID"] ?? "").isEmpty
    }

    public static func extractUserId(from cookie: String) -> String? {
        guard let uid = PlatformHelpers.cookieMap(from: cookie)["UID"], !uid.isEmpty else { return nil }
        let numeric = String(uid.split(separator: "_").first ?? "")
        return numeric.isEmpty ? nil : numeric
    }

    public func currentClientUA() -> String {
        clientUA.withLock { $0 }
    }

    private func refreshClientVersion() async {
        let already = versionFetched.withLock { done -> Bool in
            if done { return true }
            done = true
            return false
        }
        guard !already else { return }
        if let url = URL(string: Self.appVersionUrl),
           let resp = try? await httpClient.get(url, headers: [
            "User-Agent": Self.webUserAgent,
            "Referer": Self.webReferer,
            "Accept": "application/json, text/plain, */*"
           ]),
           let json = try? resp.jsonObject(),
           let data = json["data"] as? [String: Any],
           let win = data["win"] as? [String: Any],
           let ver = (win["version_code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !ver.isEmpty, ver.count <= 16, ver.allSatisfy({ $0.isNumber || $0 == "." }) {
            clientUA.withLock { $0 = "Mozilla/5.0 115Browser/\(ver)" }
        }
    }

    // MARK: - 凭证验证

    public func validateCredentials(_ creds: CloudAccountCredentials) async throws -> String {
        let cookie = creds.cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.extractUserId(from: cookie) != nil else {
            throw YunXError.invalidArgument("115 网盘 Cookie 缺少 UID")
        }
        let resp = try await getJson(
            url: URL(string: "\(Self.apiBase)/user/info?ct=json")!,
            cookie: cookie,
            referer: Self.webReferer
        )
        try checkState(resp, fallback: "115 网盘登录已失效")
        let nick = PlatformHelpers.jsonString(resp["data"])
        return nick.isEmpty ? "115用户" : nick
    }

    // MARK: - 分享浏览与下载

    public func createShareSession(shareId: String, passcode: String, account: CloudAccountRecord?) async throws -> ShareSession {
        let cookie = account?.credentials.cookie ?? ""
        let page = try await fetchSharePage(shareCode: shareId, receiveCode: passcode, cid: "0", cookie: cookie, offset: 0, limit: 100)
        return ShareSession(
            platform: .pan115,
            shareId: shareId,
            stoken: "\(passcode)|\(page.userId)",
            title: page.title.isEmpty ? "115分享" : page.title,
            passcode: passcode,
            isGuest: account == nil
        )
    }

    public func listShareFiles(session: ShareSession, dirId: String, account: CloudAccountRecord?) async throws -> [ShareFile] {
        let cookie = account?.credentials.cookie ?? ""
        let (receiveCode, _) = decodeShareToken(session.stoken, fallbackCode: session.passcode)
        let cid = dirId.isEmpty ? "0" : dirId
        var all = [ShareFile]()
        var seen = Set<String>()
        var offset = 0
        for _ in 0..<200 {
            let page = try await fetchSharePage(shareCode: session.shareId, receiveCode: receiveCode, cid: cid, cookie: cookie, offset: offset, limit: 100)
            var fresh = 0
            for f in page.files where !f.fid.isEmpty && seen.insert(f.fid).inserted {
                all.append(f)
                fresh += 1
            }
            if fresh == 0 || page.files.count < 100 || (page.total > 0 && all.count >= page.total) {
                break
            }
            offset += 100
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
            throw YunXError.loginRequired("115 网盘分享下载需要先登录账号")
        }
        let cookie = account.credentials.cookie
        let (receiveCode, sharerId) = decodeShareToken(session.stoken, fallbackCode: session.passcode)
        if !sharerId.isEmpty {
            if let direct = try? await requestShareDownurl(
                shareCode: session.shareId,
                receiveCode: receiveCode,
                userId: sharerId,
                file: file,
                cookie: cookie
            ) {
                return direct
            }
        }

        // 直链通道受限/失败 → 转存至 `YunX临时转存/tr_*` 子目录并走 proapi 电脑端加密取链
        return try await downloadViaTempTransfer(
            shareCode: session.shareId,
            receiveCode: receiveCode,
            file: file,
            account: account
        )
    }

    public func cleanupTempObject(remoteObjectId: String, account: CloudAccountRecord) async -> RemoteCleanupOutcome {
        guard !remoteObjectId.isEmpty else { return .alreadyGone }
        do {
            let target = ShareFile(fid: remoteObjectId, fname: "", isdir: true, pdirFid: "0")
            try await delete(files: [target], account: account)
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
        let (receiveCode, _) = decodeShareToken(session.stoken, fallbackCode: session.passcode)
        let ids = files.map(\.fid).joined(separator: ",")
        let resp = try await postForm(
            url: URL(string: "\(Self.apiBase)/share/receive")!,
            cookie: account.credentials.cookie,
            referer: Self.webReferer,
            fields: [
                ("share_code", session.shareId),
                ("receive_code", receiveCode),
                ("file_id", ids),
                ("cid", targetDirId.isEmpty ? "0" : targetDirId)
            ]
        )
        try checkState(resp, fallback: "115 转存分享失败")
    }

    // MARK: - 个人网盘管理

    public func listPersonalFiles(dirId: String, account: CloudAccountRecord) async throws -> [ShareFile] {
        let cookie = account.credentials.cookie
        let cid = dirId.isEmpty ? "0" : dirId
        var all = [ShareFile]()
        var seen = Set<String>()
        var offset = 0
        for _ in 0..<200 {
            let url = URL(string: "\(Self.apiBase)/files?aid=1&cid=\(urlEncode(cid))&o=user_ptime&asc=0&offset=\(offset)&show_dir=1&limit=100&snap=0&natsort=1&record_open_time=1&count_folders=1&format=json")!
            let json = try await getJson(url: url, cookie: cookie, referer: Self.webReferer)
            try checkState(json, fallback: "获取 115 目录列表失败")
            let pageFiles = parsePersonalFiles(json)
            var fresh = 0
            for f in pageFiles where !f.fid.isEmpty && seen.insert(f.fid).inserted {
                all.append(f)
                fresh += 1
            }
            let total = PlatformHelpers.jsonInt(json["count"])
            if fresh == 0 || pageFiles.count < 100 || (total > 0 && all.count >= total) {
                break
            }
            offset += 100
        }
        return all
    }

    public func getPersonalDownloadLink(file: ShareFile, account: CloudAccountRecord) async throws -> DownloadLink {
        let cookie = account.credentials.cookie
        let pickCode = file.fidToken
        guard !pickCode.isEmpty else {
            throw YunXError.invalidArgument("115 文件缺少 pickcode")
        }
        await refreshClientVersion()
        if let appLink = try? await getAppDownloadLink(pickCode: pickCode, file: file, cookie: cookie) {
            return appLink
        }
        return try await getWebDownloadLink(pickCode: pickCode, file: file, cookie: cookie)
    }

    public func getQuota(account: CloudAccountRecord) async throws -> QuotaInfo {
        let json = try await getJson(
            url: URL(string: "\(Self.apiBase)/files/index_info?count_space_nums=1")!,
            cookie: account.credentials.cookie,
            referer: Self.webReferer
        )
        try checkState(json, fallback: "获取 115 空间信息失败")
        let space = (json["data"] as? [String: Any])?["space_info"] as? [String: Any]
        let total = PlatformHelpers.jsonInt64((space?["all_total"] as? [String: Any])?["size"])
        let used = PlatformHelpers.jsonInt64((space?["all_use"] as? [String: Any])?["size"])
        return QuotaInfo(used: used, total: total)
    }

    public func createFolder(name: String, parentId: String, account: CloudAccountRecord) async throws -> String {
        let pid = parentId.isEmpty ? "0" : parentId
        let json = try await postForm(
            url: URL(string: "\(Self.apiBase)/files/add")!,
            cookie: account.credentials.cookie,
            referer: Self.webReferer,
            fields: [("pid", pid), ("cname", name)]
        )
        try checkState(json, fallback: "115 新建文件夹失败")
        let cid = PlatformHelpers.jsonString(json["cid"]).nilIfEmpty
            ?? PlatformHelpers.jsonString((json["data"] as? [String: Any])?["cid"])
        guard !cid.isEmpty else {
            throw YunXError.server(code: "MKDIR", message: "115 未返回新建目录 cid")
        }
        return cid
    }

    public func rename(file: ShareFile, newName: String, account: CloudAccountRecord) async throws {
        let json = try await postForm(
            url: URL(string: "\(Self.apiBase)/files/batch_rename")!,
            cookie: account.credentials.cookie,
            referer: Self.webReferer,
            fields: [
                ("fid", file.fid),
                ("file_name", newName),
                ("files_new_name[\(file.fid)]", newName)
            ]
        )
        try checkState(json, fallback: "115 重命名失败")
    }

    public func move(files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let cookie = account.credentials.cookie
        var fields: [(String, String)] = [("pid", targetDirId.isEmpty ? "0" : targetDirId)]
        for (idx, f) in files.enumerated() {
            fields.append(("fid[\(idx)]", f.fid))
        }
        let json = try await postForm(
            url: URL(string: "\(Self.apiBase)/files/move")!,
            cookie: cookie,
            referer: Self.webReferer,
            fields: fields
        )
        try checkState(json, fallback: "115 移动文件失败")
        let moveId = PlatformHelpers.jsonString(json["move_proid"]).nilIfEmpty
            ?? PlatformHelpers.jsonString((json["data"] as? [String: Any])?["move_proid"])
        guard !moveId.isEmpty else { return }
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 400_000_000)
            guard let prog = try? await getJson(
                url: URL(string: "\(Self.apiBase)/files/move_progress?move_proid=\(urlEncode(moveId))")!,
                cookie: cookie,
                referer: Self.webReferer
            ) else { break }
            if !PlatformHelpers.jsonBool(prog["state"]) { break }
            let data = prog["data"] as? [String: Any]
            let count = PlatformHelpers.jsonInt(data?["count"])
            let pct = (data?["percent"] as? NSNumber)?.doubleValue ?? 0
            if pct >= 100.0 || count <= 0 { break }
        }
    }

    public func delete(files: [ShareFile], account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let cookie = account.credentials.cookie
        let pid = files.first?.pdirFid.nilIfEmpty ?? "0"
        var fields: [(String, String)] = [("pid", pid)]
        for (idx, f) in files.enumerated() {
            fields.append(("fid[\(idx)]", f.fid))
        }
        fields.append(("ignore_warn", "1"))

        var json = try await postForm(
            url: URL(string: "\(Self.apiBase)/rb/delete")!,
            cookie: cookie,
            referer: Self.webReferer,
            fields: fields
        )
        // errno=800007 需要再次确认删除
        if errnoOf(json) == 800007 {
            json = try await postForm(
                url: URL(string: "\(Self.apiBase)/rb/delete")!,
                cookie: cookie,
                referer: Self.webReferer,
                fields: fields
            )
        }
        try checkState(json, fallback: "115 删除文件失败")
    }

    public func createShare(request: CloudShareCreateRequest, account: CloudAccountRecord) async throws -> ShareInfo {
        guard !request.files.isEmpty else {
            throw YunXError.invalidArgument("请选择要分享的文件")
        }
        let cookie = account.credentials.cookie
        guard let userId = Self.extractUserId(from: cookie) else {
            throw YunXError.authExpired("115 Cookie 缺少 UID，无法创建分享")
        }
        let duration = try ShareExpire.pan115Duration(request.expiredType)
        await ensureAllowProtocol(cookie: cookie)

        let idText = request.files.map(\.fid).joined(separator: ",")
        _ = try? await postForm(
            url: URL(string: "\(Self.apiBase)/share/send")!,
            cookie: cookie,
            referer: Self.webReferer,
            fields: [("user_id", userId), ("file_ids", idText), ("ignore_warn", "0")]
        )
        let json = try await postForm(
            url: URL(string: "\(Self.apiBase)/share/send")!,
            cookie: cookie,
            referer: Self.webReferer,
            fields: [("user_id", userId), ("file_ids", idText), ("ignore_warn", "1")]
        )
        try checkState(json, fallback: "115 创建分享失败")
        let data = (json["data"] as? [String: Any]) ?? [:]
        func field(_ key: String) -> String {
            PlatformHelpers.jsonString(data[key]).nilIfEmpty ?? PlatformHelpers.jsonString(json[key])
        }
        let shareCode = field("share_code")
        guard !shareCode.isEmpty else {
            throw YunXError.server(code: "SHARE", message: "115 未返回 share_code")
        }

        // 第 3 步：更新有效期（updateshare）；若更新失败不丢弃已生成的分享，回填默认有效期并附加 warning
        var warning: String? = nil
        var expiredType = request.expiredType
        do {
            let upd = try await postForm(
                url: URL(string: "\(Self.apiBase)/share/updateshare")!,
                cookie: cookie,
                referer: Self.webReferer,
                fields: [("share_code", shareCode), ("share_duration", duration)]
            )
            if !PlatformHelpers.jsonBool(upd["state"]) {
                let reason = PlatformHelpers.jsonString(upd["error"]).nilIfEmpty
                    ?? PlatformHelpers.jsonString(upd["msg"]).nilIfEmpty
                    ?? "更新失败"
                warning = "分享已创建，但设置有效期失败：\(reason)"
                expiredType = ShareExpire.pan115CodeOfText(field("share_ex_duration"))
            }
        } catch {
            warning = "分享已创建，但设置有效期失败：\(error.localizedDescription)"
            expiredType = ShareExpire.pan115CodeOfText(field("share_ex_duration"))
        }

        let shareUrl = field("share_url").nilIfEmpty ?? "\(Self.shareHost)/s/\(shareCode)"
        let passcode = field("receive_code").nilIfEmpty ?? field("sys_receive_code")
        return ShareInfo(
            shareUrl: shareUrl,
            passcode: passcode,
            pwdId: shareCode,
            title: field("share_title").nilIfEmpty ?? request.title,
            expiredType: expiredType,
            warning: warning
        )
    }

    public func upload(file: UploadSource, io: UploadIo, parentId: String, account: CloudAccountRecord) async throws {
        let maxBytes: Int64 = 5 * 1024 * 1024 * 1024
        guard file.size <= maxBytes else {
            throw YunXError.unsupported("115 网页端单文件上传上限为 5 GB")
        }
        io.progress(.preparing)
        let pid = parentId.isEmpty ? "0" : parentId
        let initJson = try await postForm(
            url: URL(string: "https://uplb.115.com/3.0/sampleinitupload.php")!,
            cookie: account.credentials.cookie,
            referer: Self.webReferer,
            fields: [
                ("filename", file.name),
                ("filesize", String(file.size)),
                ("target", "U_1_\(pid)"),
                ("path", "")
            ]
        )
        if initJson["state"] != nil {
            try checkState(initJson, fallback: "115 获取上传策略失败")
        }
        let host = PlatformHelpers.jsonString(initJson["host"])
        let objectKey = PlatformHelpers.jsonString(initJson["object"])
        let policy = PlatformHelpers.jsonString(initJson["policy"])
        let accessId = PlatformHelpers.jsonString(initJson["accessid"])
        let signature = PlatformHelpers.jsonString(initJson["signature"])
        let callback = PlatformHelpers.jsonString(initJson["callback"])
        guard let parsed = URL(string: host), let hostName = parsed.host, hostName.hasSuffix(".aliyuncs.com"),
              !objectKey.isEmpty, !policy.isEmpty, !accessId.isEmpty, !signature.isEmpty, !callback.isEmpty else {
            throw YunXError.server(code: "UPLOAD_INIT", message: "115 OSS 上传策略字段不完整或域名不合法")
        }
        let postUrl = "https://\(hostName)\(parsed.path)"
        // OSS 阶段不带 Cookie
        let upResp = try await io.sendMultipart(
            url: postUrl,
            headers: ["User-Agent": Self.webUserAgent],
            fields: [
                ("name", file.name),
                ("key", objectKey),
                ("policy", policy),
                ("OSSAccessKeyId", accessId),
                ("success_action_status", "200"),
                ("callback", callback),
                ("signature", signature)
            ],
            fieldName: "file",
            fileName: file.name,
            start: 0,
            end: file.size,
            retries: 0
        )
        guard upResp.isSuccessful else {
            throw YunXError.server(code: "HTTP_\(upResp.code)", message: "115 OSS 上传失败 (HTTP \(upResp.code))")
        }
        io.progress(.finishing, sent: file.size)
        if let resJson = upResp.jsonObject(), resJson["state"] != nil, !PlatformHelpers.jsonBool(resJson["state"]) {
            throw YunXError.server(code: "OSS", message: PlatformHelpers.jsonString(resJson["error"]).nilIfEmpty ?? "115 上传回调失败")
        }
    }

    public func downloadHeaders(link: DownloadLink, account: CloudAccountRecord?) -> [String: String] {
        var headers: [String: String] = [
            "User-Agent": currentClientUA(),
            "Referer": Self.webReferer
        ]
        var parts = [String]()
        if let loginCookie = account?.credentials.cookie, !loginCookie.isEmpty {
            parts.append(loginCookie)
        }
        if !link.guestCookie.isEmpty {
            parts.append(link.guestCookie)
        }
        if !parts.isEmpty {
            headers["Cookie"] = parts.joined(separator: "; ")
        }
        return headers
    }

    // MARK: - 内部方法

    private func fetchSharePage(
        shareCode: String,
        receiveCode: String,
        cid: String,
        cookie: String,
        offset: Int,
        limit: Int
    ) async throws -> (files: [ShareFile], total: Int, userId: String, title: String) {
        let url = URL(string: "\(Self.apiBase)/share/snap?share_code=\(urlEncode(shareCode))&receive_code=\(urlEncode(receiveCode))&offset=\(offset)&limit=\(limit)&asc=0&cid=\(urlEncode(cid))&format=json")!
        let json = try await getJson(url: url, cookie: cookie, referer: shareReferer(shareCode: shareCode, receiveCode: receiveCode))
        try checkState(json, fallback: "获取 115 分享列表失败")
        guard let data = json["data"] as? [String: Any] else {
            return ([], 0, "", "")
        }
        let shareInfo = data["shareinfo"] as? [String: Any]
        let userId = PlatformHelpers.jsonString((data["userinfo"] as? [String: Any])?["user_id"])
        let title = PlatformHelpers.jsonString(shareInfo?["share_title"])
        let files = parseShareFiles(data)
        return (files, PlatformHelpers.jsonInt(data["count"]), userId, title)
    }

    private func requestShareDownurl(
        shareCode: String,
        receiveCode: String,
        userId: String,
        file: ShareFile,
        cookie: String
    ) async throws -> DownloadLink {
        await refreshClientVersion()
        var urlStr = "\(Self.apiBase)/share/downurl?dl=1&user_id=\(urlEncode(userId))&share_code=\(urlEncode(shareCode))&file_id=\(urlEncode(file.fid))"
        if !receiveCode.isEmpty {
            urlStr += "&receive_code=\(urlEncode(receiveCode))"
        }
        let (json, cdnCookie) = try await executeJson(
            url: URL(string: urlStr)!,
            method: "GET",
            cookie: cookie,
            referer: shareReferer(shareCode: shareCode, receiveCode: receiveCode),
            userAgent: currentClientUA()
        )
        try checkState(json, fallback: "115 分享直链获取失败")
        guard let data = json["data"] as? [String: Any] else {
            throw YunXError.server(code: "NOLINK", message: "115 未返回分享直链")
        }
        let dlUrl = PlatformHelpers.jsonString(data["file_url_302"]).nilIfEmpty
            ?? PlatformHelpers.jsonString(data["file_url"]).nilIfEmpty
            ?? PlatformHelpers.jsonString((data["url"] as? [String: Any])?["url"])
        guard !dlUrl.isEmpty else {
            throw YunXError.server(code: "NOLINK", message: "115 分享直链为空")
        }
        let size = Int64(PlatformHelpers.jsonString(data["fs"])) ?? file.fsize
        return DownloadLink(
            fid: file.fid,
            filename: PlatformHelpers.jsonString(data["fn"]).nilIfEmpty ?? file.fname,
            downloadUrl: dlUrl,
            size: size,
            guestCookie: cdnCookie ?? ""
        )
    }

    private func downloadViaTempTransfer(
        shareCode: String,
        receiveCode: String,
        file: ShareFile,
        account: CloudAccountRecord
    ) async throws -> DownloadLink {
        let fp = (try? accountStore.accountFingerprint(platform: .pan115, id: account.id))
            ?? HashAndCipher.sha256Hex(account.credentials.cookie)
        let tempId = try tempCoordinator?.registerPreparing(
            platform: .pan115,
            accountId: account.id,
            accountFingerprint: fp,
            operationId: UUID().uuidString,
            displayName: file.fname,
            ownership: .yunxTemp,
            cleanupTiming: .afterDownload
        )
        let rootTempId = try await ensureTempRootDir(account: account)
        let subName = PlatformHelpers.uniqueTempFolderName()
        let subCid = try await createFolder(name: subName, parentId: rootTempId, account: account)

        if let tempId {
            try? tempCoordinator?.attachRemoteObject(id: tempId, remoteObjectId: subCid, remoteParentId: rootTempId, usageState: .preparing)
        }

        do {
            let receiveResp = try await postForm(
                url: URL(string: "\(Self.apiBase)/share/receive")!,
                cookie: account.credentials.cookie,
                referer: Self.webReferer,
                fields: [
                    ("share_code", shareCode),
                    ("receive_code", receiveCode),
                    ("file_id", file.fid),
                    ("cid", subCid)
                ]
            )
            try checkState(receiveResp, fallback: "115 临时转存失败")

            var matched: ShareFile?
            for _ in 0..<5 {
                let items = try await listPersonalFiles(dirId: subCid, account: account)
                if let hit = items.first(where: { !$0.isdir && ($0.fname == file.fname || items.count == 1) }) {
                    matched = hit
                    break
                }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            guard let transferred = matched else {
                throw YunXError.server(code: "TEMP", message: "115 临时转存后未检索到目标文件")
            }
            let personalLink = try await getPersonalDownloadLink(file: transferred, account: account)
            return DownloadLink(
                fid: file.fid,
                filename: personalLink.filename.isEmpty ? file.fname : personalLink.filename,
                downloadUrl: personalLink.downloadUrl,
                size: personalLink.size > 0 ? personalLink.size : file.fsize,
                cleanupDirFid: subCid,
                guestCookie: personalLink.guestCookie,
                headers: downloadHeaders(link: personalLink, account: account),
                tempTransferId: tempId
            )
        } catch {
            _ = await cleanupTempObject(remoteObjectId: subCid, account: account)
            if let tempId {
                try? tempCoordinator?.markImmediateCleanupOutcome(id: tempId, outcome: .deleted)
            }
            throw error
        }
    }

    private func ensureTempRootDir(account: CloudAccountRecord) async throws -> String {
        let root = try await listPersonalFiles(dirId: "0", account: account)
        if let existing = root.first(where: { $0.isdir && $0.fname == Self.tempRootFolderName }) {
            return existing.fid
        }
        return try await createFolder(name: Self.tempRootFolderName, parentId: "0", account: account)
    }

    private func getAppDownloadLink(pickCode: String, file: ShareFile, cookie: String) async throws -> DownloadLink {
        let key = Pan115Crypto.newKey()
        let payloadData = try JSONSerialization.data(withJSONObject: ["pickcode": pickCode])
        let payload = String(data: payloadData, encoding: .utf8) ?? "{}"
        let encodedData = try Pan115Crypto.encode(payload: payload, key: key)
        let t = Int64(Date().timeIntervalSince1970)
        let url = URL(string: "https://proapi.115.com/app/chrome/downurl?t=\(t)")!
        let (json, cdnCookie) = try await executeForm(
            url: url,
            cookie: cookie,
            referer: Self.webReferer,
            fields: [("data", encodedData)],
            userAgent: currentClientUA()
        )
        try checkState(json, fallback: "115 电脑端直链获取失败")
        let encrypted = PlatformHelpers.jsonString(json["data"])
        guard !encrypted.isEmpty else {
            throw YunXError.server(code: "NOLINK", message: "115 电脑端响应缺少 data")
        }
        let decodedJsonStr = try Pan115Crypto.decode(data: encrypted, key: key)
        guard let d = decodedJsonStr.data(using: .utf8),
              let decodedObj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            throw YunXError.server(code: "DECODE", message: "115 电脑端响应 JSON 解析失败")
        }
        for (_, val) in decodedObj {
            guard let item = val as? [String: Any],
                  let urlDict = item["url"] as? [String: Any],
                  let dlUrl = urlDict["url"] as? String, !dlUrl.isEmpty else { continue }
            let sz = Int64(PlatformHelpers.jsonString(item["file_size"])) ?? PlatformHelpers.jsonInt64(item["file_size"])
            return DownloadLink(
                fid: file.fid,
                filename: PlatformHelpers.jsonString(item["file_name"]).nilIfEmpty ?? file.fname,
                downloadUrl: dlUrl,
                size: sz > 0 ? sz : file.fsize,
                guestCookie: cdnCookie ?? ""
            )
        }
        throw YunXError.server(code: "NOLINK", message: "115 电脑端响应中无可用 url")
    }

    private func getWebDownloadLink(pickCode: String, file: ShareFile, cookie: String) async throws -> DownloadLink {
        let url = URL(string: "\(Self.apiBase)/files/download?pickcode=\(urlEncode(pickCode))")!
        let (json, cdnCookie) = try await executeJson(
            url: url,
            method: "GET",
            cookie: cookie,
            referer: Self.webReferer,
            userAgent: currentClientUA()
        )
        try checkState(json, fallback: "115 网页端直链获取失败")
        guard let data = json["data"] as? [String: Any],
              let fileUrl = data["file_url"] as? String, !fileUrl.isEmpty else {
            throw YunXError.server(code: "NOLINK", message: "115 未返回 file_url")
        }
        let sz = Int64(PlatformHelpers.jsonString(data["file_size"])) ?? file.fsize
        return DownloadLink(
            fid: file.fid,
            filename: PlatformHelpers.jsonString(data["file_name"]).nilIfEmpty ?? file.fname,
            downloadUrl: fileUrl,
            size: sz,
            guestCookie: cdnCookie ?? ""
        )
    }

    private func ensureAllowProtocol(cookie: String) async {
        let already = protocolAllowed.withLock { $0 }
        if already { return }
        _ = try? await postForm(
            url: URL(string: "\(Self.apiBase)/user/allow_protocol")!,
            cookie: cookie,
            referer: Self.webReferer,
            fields: [("action", "pubshare")]
        )
        protocolAllowed.withLock { $0 = true }
    }

    private func parsePersonalFiles(_ json: [String: Any]) -> [ShareFile] {
        guard let arr = json["data"] as? [[String: Any]] else { return [] }
        return arr.compactMap { item in
            let fileId = PlatformHelpers.jsonString(item["fid"])
            let isDir = fileId.isEmpty
            let id = isDir ? PlatformHelpers.jsonString(item["cid"]) : fileId
            guard !id.isEmpty else { return nil }
            return ShareFile(
                fid: id,
                fname: PlatformHelpers.jsonString(item["n"]),
                fsize: isDir ? 0 : PlatformHelpers.jsonInt64(item["s"]),
                isdir: isDir,
                pdirFid: isDir ? PlatformHelpers.jsonString(item["pid"]) : PlatformHelpers.jsonString(item["cid"]),
                fidToken: PlatformHelpers.jsonString(item["pc"]),
                modifyTime: PlatformHelpers.jsonString(item["t"])
            )
        }
    }

    private func parseShareFiles(_ data: [String: Any]) -> [ShareFile] {
        guard let arr = data["list"] as? [[String: Any]] else { return [] }
        return arr.compactMap { item in
            let fileId = PlatformHelpers.jsonString(item["fid"])
            let isDir = PlatformHelpers.jsonInt(item["fc"], default: fileId.isEmpty ? 0 : 1) == 0
            let id = isDir ? PlatformHelpers.jsonString(item["cid"]) : fileId
            guard !id.isEmpty else { return nil }
            return ShareFile(
                fid: id,
                fname: PlatformHelpers.jsonString(item["n"]),
                fsize: isDir ? 0 : PlatformHelpers.jsonInt64(item["s"]),
                isdir: isDir,
                pdirFid: isDir ? PlatformHelpers.jsonString(item["pid"]) : PlatformHelpers.jsonString(item["cid"]),
                fidToken: "",
                modifyTime: PlatformHelpers.jsonString(item["t"])
            )
        }
    }

    private func getJson(url: URL, cookie: String, referer: String) async throws -> [String: Any] {
        try await executeJson(url: url, method: "GET", cookie: cookie, referer: referer, userAgent: Self.webUserAgent).json
    }

    private func postForm(url: URL, cookie: String, referer: String, fields: [(String, String)]) async throws -> [String: Any] {
        try await executeForm(url: url, cookie: cookie, referer: referer, fields: fields, userAgent: Self.webUserAgent).json
    }

    private func executeForm(
        url: URL,
        cookie: String,
        referer: String,
        fields: [(String, String)],
        userAgent: String
    ) async throws -> (json: [String: Any], cdnCookie: String?) {
        var headers: [String: String] = [
            "User-Agent": userAgent,
            "Accept": "application/json, text/plain, */*",
            "X-Requested-With": "XMLHttpRequest",
            "Referer": referer,
            "Content-Type": "application/x-www-form-urlencoded; charset=utf-8"
        ]
        if !cookie.isEmpty { headers["Cookie"] = cookie }
        let resp = try await httpClient.postForm(url, headers: headers, fields: fields)
        let json = try resp.jsonObject()
        let cdnCookie = extractCdnCookie(from: resp.setCookies)
        return (json, cdnCookie)
    }

    private func executeJson(
        url: URL,
        method: String,
        cookie: String,
        referer: String,
        userAgent: String
    ) async throws -> (json: [String: Any], cdnCookie: String?) {
        var headers: [String: String] = [
            "User-Agent": userAgent,
            "Accept": "application/json, text/plain, */*",
            "X-Requested-With": "XMLHttpRequest",
            "Referer": referer
        ]
        if !cookie.isEmpty { headers["Cookie"] = cookie }
        let resp = try await httpClient.get(url, headers: headers)
        let json = try resp.jsonObject()
        let cdnCookie = extractCdnCookie(from: resp.setCookies)
        return (json, cdnCookie)
    }

    private func extractCdnCookie(from cookies: [HTTPCookie]) -> String? {
        var fallback: String?
        for c in cookies {
            let pair = "\(c.name)=\(c.value)"
            if fallback == nil { fallback = pair }
            if !c.path.isEmpty && c.path != "/" {
                return pair
            }
        }
        return fallback
    }

    private func errnoOf(_ json: [String: Any]) -> Int {
        if let e = json["errno"] { return PlatformHelpers.jsonInt(e) }
        return PlatformHelpers.jsonInt(json["errNo"])
    }

    private func checkState(_ json: [String: Any], fallback: String) throws {
        if PlatformHelpers.jsonBool(json["state"]) { return }
        let errno = errnoOf(json)
        let raw = PlatformHelpers.jsonString(json["error"]).nilIfEmpty ?? PlatformHelpers.jsonString(json["msg"])
        switch errno {
        case 990001:
            throw YunXError.authExpired("115 登录态已超时，请重新登录 (990001)")
        case 4100012:
            throw YunXError.passcodeRequired("该 115 分享需要访问码 (4100012)")
        case 4100008:
            throw YunXError.wrongPasscode("115 分享访问码错误 (4100008)")
        case 4100026:
            throw YunXError.server(code: "4100026", message: "115 分享链接已失效或已被取消")
        case 50028:
            throw YunXError.server(code: "50028", message: "115 文件大小超出网页端限制 (50028)")
        case 50029:
            throw YunXError.server(code: "50029", message: "115 客户端版本被拒，请重试刷新版本 (50029)")
        default:
            throw YunXError.server(code: String(errno), message: raw.nilIfEmpty ?? fallback)
        }
    }

    private func decodeShareToken(_ stoken: String, fallbackCode: String) -> (String, String) {
        let parts = stoken.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        if parts.count == 2 {
            return (parts[0].isEmpty ? fallbackCode : parts[0], parts[1])
        }
        return (stoken.isEmpty ? fallbackCode : stoken, "")
    }

    private func shareReferer(shareCode: String, receiveCode: String) -> String {
        receiveCode.isEmpty ? "\(Self.shareHost)/s/\(shareCode)" : "\(Self.shareHost)/s/\(shareCode)?password=\(receiveCode)&"
    }

    private func urlEncode(_ raw: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }
}

private extension PlatformHelpers {
    static func jsonInt(_ val: Any?, default def: Int) -> Int {
        if let n = val as? NSNumber { return n.intValue }
        if let s = val as? String, let parsed = Int(s) { return parsed }
        return def
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
