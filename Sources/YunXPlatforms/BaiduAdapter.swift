// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (BaiduApi.kt / BaiduConstants.kt)

import Foundation
import YunXCore
import YunXEngine

public final class BaiduAdapter: CloudDriveAdapter, @unchecked Sendable {
    public static let webUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    public static let netdiskUserAgent =
        "netdisk;12.24.6;piano;android-android;16;JSbridge4.4.0;jointBridge;1.1.0"
    public static let appVersion = "13.15.4"
    public static let appUserAgent =
        "netdisk;13.15.4;piano;android-android;16;JSbridge4.4.0;jointBridge;1.1.0;"
    public static let appId = "250528"
    public static let tempRootFolderName = "YunX临时转存"

    public let platform: CloudPlatform = .baidu
    public let rootFolderId = "/"
    public let supportsGuestBrowse = true
    public let supportsGuestDownload = false
    public let supportsSaveToCloud = true
    public let supportsCreateShare = true
    public let passcodeMode: PasscodeMode = .required
    public let supportsMultiSourceDownload = false

    private let httpClient: HTTPClient
    private let accountStore: AccountStore
    private let tempCoordinator: TempTransferCoordinator?
    private let settings: SettingsStore
    private let identities = LockedBox<[String: BaiduDownloadRequest.Identity]>([:])
    private let webBdstokenCache = LockedBox<[String: String]>([:])

    public init(
        httpClient: HTTPClient = .shared,
        accountStore: AccountStore,
        tempCoordinator: TempTransferCoordinator? = nil,
        settings: SettingsStore = SettingsStore()
    ) {
        self.httpClient = httpClient
        self.accountStore = accountStore
        self.tempCoordinator = tempCoordinator
        self.settings = settings
    }

    public static func isValidCookieShape(_ cookie: String) -> Bool {
        BaiduCookie.isComplete(cookie)
    }

    // MARK: - 凭证验证

    public func validateCredentials(_ creds: CloudAccountCredentials) async throws -> String {
        let cookie = BaiduCookie.sanitize(creds.cookie)
        guard Self.isValidCookieShape(cookie) else {
            throw YunXError.invalidArgument("百度网盘 Cookie 需要 BDUSS 和网盘域的 STOKEN，请等待登录完成")
        }
        guard let result = try await fetchTemplateVariables(fields: "[\"username\"]", cookie: cookie) else {
            throw YunXError.authExpired("百度网盘 Cookie 已失效，请重新登录")
        }
        let username = PlatformHelpers.jsonString(result["username"]).trimmingCharacters(in: .whitespacesAndNewlines)
        return username.isEmpty || username.lowercased() == "null" ? "百度用户" : username
    }

    // MARK: - 分享浏览与下载

    public func createShareSession(shareId: String, passcode: String, account: CloudAccountRecord?) async throws -> ShareSession {
        let cookie = account?.credentials.cookie ?? ""
        var sekey = ""
        if !passcode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sekey = try await verifyShare(surl: shareId, pwd: passcode, cookie: cookie)
        }
        let first = try await fetchSharePage(surl: shareId, sekey: sekey, dir: "/", cookie: cookie, page: 1)
        return ShareSession(
            platform: .baidu,
            shareId: shareId,
            stoken: sekey,
            title: first.title.isEmpty ? "百度分享" : first.title,
            passcode: passcode,
            isGuest: account == nil,
            extras: [
                "baidu_share_id": first.shareId,
                "baidu_uk": first.uk
            ]
        )
    }

    public func listShareFiles(session: ShareSession, dirId: String, account: CloudAccountRecord?) async throws -> [ShareFile] {
        let cookie = account?.credentials.cookie ?? ""
        let targetDir = dirId.isEmpty ? "/" : dirId
        var all = [ShareFile]()
        var seen = Set<String>()
        for page in 1...100 {
            let pageResult = try await fetchSharePage(surl: session.shareId, sekey: session.stoken, dir: targetDir, cookie: cookie, page: page)
            var fresh = 0
            for f in pageResult.files {
                let key = f.isdir ? f.fid : "\(f.fid)|\(f.pdirFid)"
                if seen.insert(key).inserted {
                    all.append(f)
                    fresh += 1
                }
            }
            if pageResult.files.count < 100 || fresh == 0 {
                break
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
            throw YunXError.loginRequired("百度网盘分享下载需要先登录账号")
        }
        let cookie = account.credentials.cookie
        let bdstoken = try await requireWebBdstoken(account: account)
        let toDir = await ensureTempDir(account: account)
        let fpStr = (try? accountStore.accountFingerprint(platform: .baidu, id: account.id))
            ?? HashAndCipher.sha256Hex(cookie)

        var shareId = session.extras["baidu_share_id"] ?? ""
        var uk = session.extras["baidu_uk"] ?? ""
        if shareId.isEmpty || uk.isEmpty {
            let list = try await fetchSharePage(surl: session.shareId, sekey: session.stoken, dir: "/", cookie: cookie, page: 1)
            shareId = list.shareId
            uk = list.uk
        }

        let tempId = try tempCoordinator?.registerPreparing(
            platform: .baidu,
            accountId: account.id,
            accountFingerprint: fpStr,
            operationId: UUID().uuidString,
            displayName: file.fname,
            ownership: .yunxTemp,
            cleanupTiming: .immediateAfterLink
        )

        let transferred: [(fsId: String, path: String)]
        do {
            transferred = try await transferItems(
                shareId: shareId, uk: uk, sekey: session.stoken, fsIds: [file.fid],
                toDir: toDir, cookie: cookie, bdstoken: bdstoken
            )
        } catch {
            if let tempId {
                try? tempCoordinator?.markImmediateCleanupOutcome(id: tempId, outcome: .authOrOwnershipMismatch("未能确认临时转存结果，请核对网盘"))
            }
            throw error
        }
        guard let firstSaved = transferred.first,
              Self.isTransferredFile(firstSaved.path, in: toDir) else {
            if let tempId {
                try? tempCoordinator?.markImmediateCleanupOutcome(id: tempId, outcome: .authOrOwnershipMismatch("转存路径不明确，请核对网盘"))
            }
            throw YunXError.server(code: "TRANSFER", message: "百度临时转存未返回新文件")
        }

        if let tempId {
            try? tempCoordinator?.attachRemoteObject(id: tempId, remoteObjectId: firstSaved.path, remoteParentId: toDir, usageState: .preparing)
        }

        let locateResult: Result<LocatedDownload, Error>
        do {
            let direct = try await locateDownload(path: firstSaved.path, fsId: firstSaved.fsId, size: file.fsize, cookie: cookie)
            locateResult = .success(direct)
        } catch {
            locateResult = .failure(error)
        }

        // 取链被取消也必须完成清理。始终只处理转存回包中的确切文件。
        let outcome = await Task { await self.cleanupTempObject(remoteObjectId: firstSaved.path, account: account) }.value
        switch outcome {
        case .deleted, .alreadyGone: break
        case .retryableFailure, .authOrOwnershipMismatch:
            DiagnosticLog.shared.warn(.network, "百度临时转存清理失败，可在下载管理中核查")
        }
        if let tempId {
            try? tempCoordinator?.markImmediateCleanupOutcome(id: tempId, outcome: outcome)
        }

        let directUrl = try locateResult.get()
        return DownloadLink(
            fid: file.fid,
            filename: file.fname,
            downloadUrl: directUrl.url,
            size: file.fsize,
            cleanupDirFid: nil,
            headers: [
                "Cookie": cookie,
                "User-Agent": Self.netdiskUserAgent
            ],
            tempTransferId: tempId,
            baiduPlan: directUrl.plan
        )
    }

    static func isTransferredFile(_ path: String, in directory: String) -> Bool {
        let prefix = directory == "/" ? "/" : directory + "/"
        guard path.hasPrefix(prefix) else { return false }
        let name = String(path.dropFirst(prefix.count))
        return name != tempRootFolderName && DownloadPathPolicy.cloudNameError(name) == nil
    }

    public func cleanupTempObject(remoteObjectId: String, account: CloudAccountRecord) async -> RemoteCleanupOutcome {
        guard Self.isTransferredFile(remoteObjectId, in: "/\(Self.tempRootFolderName)") ||
                Self.isTransferredFile(remoteObjectId, in: "/") else {
            return .authOrOwnershipMismatch("百度临时文件路径不明确，请人工核查")
        }
        do {
            let bdstoken = try await requireWebBdstoken(account: account)
            let ok = try await performDelete(paths: [remoteObjectId], cookie: account.credentials.cookie, bdstoken: bdstoken)
            return ok ? .deleted : .retryableFailure("百度临时文件删除返回失败")
        } catch let err as YunXError {
            switch err {
            case .authExpired(let msg), .loginRequired(let msg):
                return .authOrOwnershipMismatch(msg)
            case .server(let code, let msg) where code == "31066" || code == "-9" || msg.contains("不存在"):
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
        let bdstoken = try await requireWebBdstoken(account: account)
        var shareId = session.extras["baidu_share_id"] ?? ""
        var uk = session.extras["baidu_uk"] ?? ""
        if shareId.isEmpty || uk.isEmpty {
            let list = try await fetchSharePage(surl: session.shareId, sekey: session.stoken, dir: "/", cookie: account.credentials.cookie, page: 1)
            shareId = list.shareId
            uk = list.uk
        }
        _ = try await transferItems(
            shareId: shareId,
            uk: uk,
            sekey: session.stoken,
            fsIds: files.map(resolvedFsId(for:)),
            toDir: targetDirId.isEmpty ? "/" : targetDirId,
            cookie: account.credentials.cookie,
            bdstoken: bdstoken
        )
    }

    // MARK: - 个人网盘管理

    public func listPersonalFiles(dirId: String, account: CloudAccountRecord) async throws -> [ShareFile] {
        let cookie = account.credentials.cookie
        let dir = dirId.isEmpty ? "/" : dirId
        let thumbHeaders = [
            "User-Agent": Self.netdiskUserAgent,
            "Referer": "https://yun.baidu.com/"
        ]
        // 双通道严格隔离：先走 App 通道全部分页，整体失败时才回退 Web 通道（绝不在翻页中途切通道）
        do {
            return try await fetchPersonalList(dir: dir, cookie: cookie, thumbHeaders: thumbHeaders, useAppChannel: true)
        } catch {
            return try await fetchPersonalList(dir: dir, cookie: cookie, thumbHeaders: thumbHeaders, useAppChannel: false)
        }
    }

    public func getPersonalDownloadLink(file: ShareFile, account: CloudAccountRecord) async throws -> DownloadLink {
        let cookie = account.credentials.cookie
        if !file.fidToken.isEmpty {
            if let direct = try? await locateDownload(path: file.fidToken, fsId: file.fid, size: file.fsize, cookie: cookie) {
                return DownloadLink(
                    fid: file.fid,
                    filename: file.fname,
                    downloadUrl: direct.url,
                    size: file.fsize,
                    headers: ["Cookie": cookie, "User-Agent": Self.netdiskUserAgent],
                    baiduPlan: direct.plan
                )
            }
        }
        let bdstoken = try await requireWebBdstoken(account: account)
        try Task.checkCancellation()
        let encFsIds = "[\"\(file.fid)\"]".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "[]"
        let url = URL(string: "https://pan.baidu.com/api/filemetas?dlink=1&fsids=\(encFsIds)&bdstoken=\(bdstoken)&clienttype=0&app_id=\(Self.appId)&web=1")!
        let resp = try await httpClient.get(url, headers: [
            "Cookie": cookie,
            "User-Agent": Self.webUserAgent
        ])
        let json = try resp.jsonObject()
        try checkErrno(json, fallback: "获取百度个人文件直链失败")
        let info = json["info"] as? [[String: Any]]
        let dlink = PlatformHelpers.jsonString(info?.first?["dlink"])
        guard BaiduP2PPlan.isCDN(dlink) else {
            throw YunXError.server(code: "NOLINK", message: "百度未返回文件 dlink")
        }
        return DownloadLink(
            fid: file.fid,
            filename: file.fname,
            downloadUrl: dlink,
            size: file.fsize,
            headers: ["Cookie": cookie, "User-Agent": Self.netdiskUserAgent]
        )
    }

    public func getQuota(account: CloudAccountRecord) async throws -> QuotaInfo {
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        let url = URL(string: "https://yun.baidu.com/api/quota?clienttype=0&app_id=\(Self.appId)&web=1&channel=chunlei&version=\(ts)")!
        let resp = try await httpClient.get(url, headers: [
            "Cookie": account.credentials.cookie,
            "User-Agent": Self.netdiskUserAgent,
            "X-Requested-With": "XMLHttpRequest",
            "Referer": "https://yun.baidu.com/disk/main"
        ])
        let json = try resp.jsonObject()
        try checkErrno(json, fallback: "获取百度网盘空间失败")
        return QuotaInfo(
            used: PlatformHelpers.jsonInt64(json["used"]),
            total: PlatformHelpers.jsonInt64(json["total"])
        )
    }

    public func createFolder(name: String, parentId: String, account: CloudAccountRecord) async throws -> String {
        let bdstoken = try await requireWebBdstoken(account: account)
        let base = parentId.isEmpty ? "/" : parentId
        let fullPath = base == "/" ? "/\(name)" : "\(base.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty ? "" : base.hasSuffix("/") ? String(base.dropLast()) : base)/\(name)"
        let url = URL(string: "https://pan.baidu.com/api/create?a=commit&channel=chunlei&web=1&app_id=\(Self.appId)&clienttype=0&bdstoken=\(bdstoken)")!
        let rawBody = "path=\(urlEncode(fullPath))&isdir=1&size&block_list=%5B%5D&method=post&dataType=json"
        let resp = try await httpClient.post(
            url,
            headers: [
                "Cookie": account.credentials.cookie,
                "User-Agent": Self.netdiskUserAgent,
                "Referer": "https://yun.baidu.com/disk/main",
                "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8"
            ],
            body: Data(rawBody.utf8)
        )
        let json = try resp.jsonObject()
        try checkErrno(json, fallback: "百度新建文件夹失败")
        let createdPath = PlatformHelpers.jsonString(json["path"])
        return createdPath.isEmpty ? fullPath : createdPath
    }

    public func rename(file: ShareFile, newName: String, account: CloudAccountRecord) async throws {
        let bdstoken = try await requireWebBdstoken(account: account)
        let path = resolvedPath(for: file)
        let listData = try JSONSerialization.data(withJSONObject: [["path": path, "newname": newName]])
        let listJson = String(data: listData, encoding: .utf8) ?? "[]"
        let url = URL(string: "https://yun.baidu.com/api/filemanager?async=0&onnest=fail&opera=rename&bdstoken=\(bdstoken)&clienttype=0&app_id=\(Self.appId)&web=1")!
        let resp = try await httpClient.postForm(
            url,
            headers: [
                "Cookie": account.credentials.cookie,
                "User-Agent": Self.netdiskUserAgent,
                "Referer": "https://yun.baidu.com/disk/main"
            ],
            fields: [("filelist", listJson)]
        )
        let json = try resp.jsonObject()
        try checkErrno(json, fallback: "百度重命名失败")
    }

    public func move(files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let bdstoken = try await requireWebBdstoken(account: account)
        let dest = targetDirId.isEmpty ? "/" : targetDirId
        let items: [[String: String]] = files.map { f in
            let p = resolvedPath(for: f)
            let name = (p as NSString).lastPathComponent
            return ["path": p, "dest": dest, "newname": name]
        }
        let listData = try JSONSerialization.data(withJSONObject: items)
        let listJson = String(data: listData, encoding: .utf8) ?? "[]"
        let url = URL(string: "https://pan.baidu.com/api/filemanager?async=2&onnest=fail&opera=move&bdstoken=\(bdstoken)&clienttype=0&app_id=\(Self.appId)&web=1")!
        let resp = try await httpClient.postForm(
            url,
            headers: [
                "Cookie": account.credentials.cookie,
                "User-Agent": Self.netdiskUserAgent,
                "Referer": "https://yun.baidu.com/disk/main"
            ],
            fields: [("filelist", listJson)]
        )
        let json = try resp.jsonObject()
        try checkErrno(json, fallback: "百度移动文件失败")
    }

    public func delete(files: [ShareFile], account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let bdstoken = try await requireWebBdstoken(account: account)
        let paths = files.map(resolvedPath(for:))
        _ = try await performDelete(paths: paths, cookie: account.credentials.cookie, bdstoken: bdstoken)
    }

    public func createShare(request: CloudShareCreateRequest, account: CloudAccountRecord) async throws -> ShareInfo {
        guard !request.files.isEmpty else {
            throw YunXError.invalidArgument("请选择要分享的文件")
        }
        let cleanPwd = request.passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanPwd.count == 4 else {
            throw YunXError.invalidArgument("百度网盘分享必须设置 4 位提取码")
        }
        let period = try ShareExpire.baiduPeriod(request.expiredType)
        let bdstoken = try await requireWebBdstoken(account: account)
        let fidListStr = "[\(request.files.map(resolvedFsId(for:)).joined(separator: ","))]"
        let url = URL(string: "https://pan.baidu.com/share/set?channel=chunlei&web=1&app_id=\(Self.appId)&bdstoken=\(bdstoken)&clienttype=0")!
        let rawBody = "fid_list=\(urlEncode(fidListStr))&schannel=4&channel_list=%5B%5D&period=\(period)&pwd=\(urlEncode(cleanPwd))"
        let resp = try await httpClient.post(
            url,
            headers: [
                "Cookie": account.credentials.cookie,
                "User-Agent": Self.netdiskUserAgent,
                "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8",
                "Referer": "https://yun.baidu.com/disk/main"
            ],
            body: Data(rawBody.utf8)
        )
        let json = try resp.jsonObject()
        try checkErrno(json, fallback: "百度创建分享失败")
        let link = PlatformHelpers.jsonString(json["shorturl"]).nilIfEmpty ?? PlatformHelpers.jsonString(json["link"])
        guard !link.isEmpty else {
            throw YunXError.server(code: "SHARE", message: "百度未返回分享链接")
        }
        let returnedExpire = (json["expiredType"] as? NSNumber)?.intValue
        return ShareInfo(
            shareUrl: link,
            passcode: cleanPwd,
            pwdId: PlatformHelpers.jsonString(json["shareid"]),
            title: request.title,
            expiredType: returnedExpire.map { mapBaiduExpire($0) } ?? request.expiredType
        )
    }

    public func upload(file: UploadSource, io: UploadIo, parentId: String, account: CloudAccountRecord) async throws {
        guard file.size > 0 else {
            throw YunXError.invalidArgument("百度网盘不支持上传空文件")
        }
        let cookie = account.credentials.cookie
        let bdstoken = try await requireWebBdstoken(account: account)
        io.progress(.preparing)

        let base = parentId.isEmpty ? "/" : parentId
        let fullPath = (base == "/" ? "" : base.hasSuffix("/") ? String(base.dropLast()) : base) + "/\(file.name)"
        let chunkSize: Int64 = 4 * 1024 * 1024
        let count = max(Int64(1), (file.size + chunkSize - 1) / chunkSize)
        var blocks = [String]()
        blocks.reserveCapacity(Int(count))
        for i in 0..<count {
            try io.checkAlive()
            let start = i * chunkSize
            let end = min(file.size, start + chunkSize)
            blocks.append(try io.digest(.md5, start: start, end: end))
        }
        let blockJsonData = try JSONSerialization.data(withJSONObject: blocks)
        let blockJson = String(data: blockJsonData, encoding: .utf8) ?? "[]"
        let contentMd5 = try io.digest(.md5)
        let sliceMd5 = try io.digest(.md5, start: 0, end: min(file.size, 256 * 1024))

        let params = "channel=chunlei&web=1&app_id=\(Self.appId)&clienttype=0&bdstoken=\(bdstoken)"
        let preBody = "path=\(urlEncode(fullPath))&isdir=0&size=\(file.size)&autoinit=1&rtype=0&block_list=\(urlEncode(blockJson))&content-md5=\(contentMd5)&slice-md5=\(sliceMd5)"
        let preResp = try await httpClient.post(
            URL(string: "https://pan.baidu.com/api/precreate?\(params)")!,
            headers: [
                "Cookie": cookie,
                "User-Agent": Self.netdiskUserAgent,
                "Referer": "https://pan.baidu.com/disk/main",
                "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8"
            ],
            body: Data(preBody.utf8)
        )
        let preJson = try preResp.jsonObject()
        try checkErrno(preJson, fallback: "百度预上传创建失败")
        if PlatformHelpers.jsonInt(preJson["return_type"]) == 2 {
            io.progress(.finishing, sent: file.size)
            return
        }

        let uploadId = PlatformHelpers.jsonString(preJson["uploadid"])
        guard !uploadId.isEmpty else {
            throw YunXError.server(code: "PRECREATE", message: "百度未返回 uploadid")
        }
        let needed = (preJson["block_list"] as? [NSNumber])?.map(\.intValue) ?? []
        let uploadSign = PlatformHelpers.jsonString(preJson["uploadsign"])
        let servers: [String]
        if needed.isEmpty {
            servers = []
        } else {
            servers = await fetchUploadServers(cookie: cookie, bdstoken: bdstoken, sign: uploadSign)
            guard !servers.isEmpty else {
                throw YunXError.server(code: "LOCATEUPLOAD", message: "未找到可用的 *.pcs.baidu.com HTTPS 上传节点")
            }
        }

        var uploadedIndices = Set<Int>()
        for index in needed {
            guard index >= 0 && Int64(index) < count && uploadedIndices.insert(index).inserted else {
                throw YunXError.server(code: "BLOCK", message: "百度返回异常分片索引: \(index)")
            }
            let start = Int64(index) * chunkSize
            let end = min(file.size, start + chunkSize)
            let partUrl = "\(servers[0])/rest/2.0/pcs/superfile2?\(params)&method=upload&type=tmpfile&path=\(urlEncode(fullPath))&uploadid=\(urlEncode(uploadId))&partseq=\(index)"
            let partResp = try await io.sendSlice(
                url: partUrl,
                method: "POST",
                headers: ["Cookie": cookie, "User-Agent": Self.netdiskUserAgent],
                contentType: "application/octet-stream",
                start: start,
                end: end,
                retries: 1
            )
            guard partResp.isSuccessful,
                  let partJson = partResp.jsonObject(),
                  PlatformHelpers.jsonString(partJson["md5"]).caseInsensitiveCompare(blocks[index]) == .orderedSame else {
                throw YunXError.server(code: "SUPERFILE2", message: "百度分片 \(index) 上传校验失败")
            }
        }

        io.progress(.finishing, sent: file.size)
        let nowSec = Int64(Date().timeIntervalSince1970)
        let commitBody = "path=\(urlEncode(fullPath))&isdir=0&size=\(file.size)&uploadid=\(urlEncode(uploadId))&block_list=\(urlEncode(blockJson))&rtype=0&local_mtime=\(nowSec)"
        let commitResp = try await httpClient.post(
            URL(string: "https://pan.baidu.com/api/create?a=commit&\(params)")!,
            headers: [
                "Cookie": cookie,
                "User-Agent": Self.netdiskUserAgent,
                "Referer": "https://yun.baidu.com/disk/main",
                "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8"
            ],
            body: Data(commitBody.utf8)
        )
        let commitJson = try commitResp.jsonObject()
        try checkErrno(commitJson, fallback: "百度上传合并文件失败")
    }

    public func downloadHeaders(link: DownloadLink, account: CloudAccountRecord?) -> [String: String] {
        var headers = link.headers
        if headers["User-Agent"] == nil {
            headers["User-Agent"] = Self.netdiskUserAgent
        }
        if headers["Cookie"] == nil, let c = account?.credentials.cookie, !c.isEmpty {
            headers["Cookie"] = c
        }
        return headers
    }

    // MARK: - 内部实现细节

    private func fetchTemplateVariables(fields: String, cookie: String) async throws -> [String: Any]? {
        let enc = urlEncode(fields)
        let url = URL(string: "https://pan.baidu.com/api/gettemplatevariable?clienttype=0&app_id=\(Self.appId)&web=1&fields=\(enc)")!
        let resp = try await httpClient.get(url, headers: [
            "Cookie": cookie,
            "User-Agent": Self.webUserAgent,
            "Referer": "https://pan.baidu.com/"
        ], allowRedirects: false, timeout: 15)
        guard resp.isSuccessful else {
            throw YunXError.network("百度网盘账号验证请求失败（HTTP \(resp.statusCode)），请稍后重试")
        }
        let obj = try resp.jsonObject()
        guard PlatformHelpers.jsonString(obj["errno"]) == "0" else { return nil }
        return obj["result"] as? [String: Any]
    }

    private func requireWebBdstoken(account: CloudAccountRecord) async throws -> String {
        let cacheKey = HashAndCipher.sha256Hex(account.credentials.cookie)
        if let cached = webBdstokenCache.withLock({ $0[cacheKey] }), !cached.isEmpty {
            return cached
        }
        guard let res = try await fetchTemplateVariables(fields: "[\"bdstoken\"]", cookie: account.credentials.cookie),
              let token = (res["bdstoken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            throw YunXError.authExpired("获取百度 bdstoken 失败，请检查账号登录状态")
        }
        webBdstokenCache.withLock { $0[cacheKey] = token }
        return token
    }

    private func verifyShare(surl: String, pwd: String, cookie: String) async throws -> String {
        let url = URL(string: "https://pan.baidu.com/share/verify?surl=\(surl)")!
        let resp = try await httpClient.post(
            url,
            headers: [
                "Cookie": cookie,
                "User-Agent": Self.webUserAgent,
                "Referer": "https://pan.baidu.com/s/\(surl)",
                "Content-Type": "application/x-www-form-urlencoded"
            ],
            body: Data("pwd=\(urlEncode(pwd))&vcode_str=&vcode=".utf8)
        )
        let json = try resp.jsonObject()
        let errno = PlatformHelpers.jsonInt(json["errno"])
        if errno == -12 {
            throw YunXError.wrongPasscode("百度网盘提取码错误")
        }
        try checkErrno(json, fallback: "百度提取码验证失败")
        let randsk = PlatformHelpers.jsonString(json["randsk"])
        guard !randsk.isEmpty else {
            throw YunXError.server(code: "NORANDSK", message: "百度未返回分享密钥 randsk")
        }
        return randsk
    }

    private func fetchSharePage(
        surl: String,
        sekey: String,
        dir: String,
        cookie: String,
        page: Int
    ) async throws -> (title: String, shareId: String, uk: String, files: [ShareFile]) {
        let targetDir = dir.isEmpty ? "/" : dir
        let isRoot = targetDir == "/"
        let rootFlag = isRoot ? "1" : "0"
        let sekeyPart = sekey.isEmpty ? "" : "&sekey=\(sekey)"
        let url = URL(string: "https://pan.baidu.com/rest/2.0/xpan/share?method=list&shorturl=\(surl)&page=\(page)&num=100&root=\(rootFlag)&dir=\(urlEncode(targetDir))\(sekeyPart)")!
        let authCookie: String
        if !sekey.isEmpty && !cookie.contains("BDCLND=") {
            authCookie = cookie.isEmpty ? "BDCLND=\(sekey)" : "\(cookie); BDCLND=\(sekey)"
        } else {
            authCookie = cookie
        }
        let resp = try await httpClient.get(url, headers: [
            "Cookie": authCookie,
            "User-Agent": Self.webUserAgent,
            "Referer": "https://pan.baidu.com/s/\(surl)"
        ])
        let json = try resp.jsonObject()
        let errno = PlatformHelpers.jsonInt(json["errno"])
        if errno != 0 {
            if sekey.isEmpty {
                if errno == -6 {
                    throw YunXError.loginRequired("百度需要提取码或登录后访问 (errno=-6)")
                }
                throw YunXError.passcodeRequired("该百度分享需要提取码 (errno=\(errno))")
            }
            try checkErrno(json, fallback: "获取百度分享列表失败")
        }
        let array = (json["list"] as? [[String: Any]]) ?? []
        let files: [ShareFile] = array.compactMap { item in
            let isdir = PlatformHelpers.jsonString(item["isdir"]) == "1" || PlatformHelpers.jsonInt(item["isdir"]) == 1
            let path = PlatformHelpers.jsonString(item["path"])
            let fsId = PlatformHelpers.jsonString(item["fs_id"])
            return ShareFile(
                fid: isdir ? path : fsId,
                fname: PlatformHelpers.jsonString(item["server_filename"]),
                fsize: PlatformHelpers.jsonInt64(item["size"]),
                isdir: isdir,
                pdirFid: path,
                fidToken: isdir ? fsId : "",
                modifyTime: PlatformHelpers.jsonString(item["server_mtime"])
            )
        }
        return (
            title: PlatformHelpers.jsonString(json["title"]),
            shareId: PlatformHelpers.jsonString(json["share_id"]),
            uk: PlatformHelpers.jsonString(json["uk"]),
            files: files
        )
    }

    private func fetchPersonalList(
        dir: String,
        cookie: String,
        thumbHeaders: [String: String],
        useAppChannel: Bool
    ) async throws -> [ShareFile] {
        var files = [ShareFile]()
        var seen = Set<String>()
        for page in 0..<100 {
            let url = personalListPageURL(dir: dir, cookie: cookie, appChannel: useAppChannel, page: page)
            var headers: [String: String] = [
                "Cookie": cookie,
                "User-Agent": useAppChannel ? Self.appUserAgent : Self.webUserAgent
            ]
            if !useAppChannel {
                headers["Referer"] = "https://pan.baidu.com/disk/main"
            }
            let resp = try await httpClient.get(url, headers: headers)
            let json = try resp.jsonObject()
            let errno = PlatformHelpers.jsonInt(json["errno"])
            if errno != 0 {
                if errno == -6 {
                    throw YunXError.authExpired("百度登录已过期 (errno=-6)")
                }
                let msg = PlatformHelpers.jsonString(json["err_msg"]).nilIfEmpty
                    ?? PlatformHelpers.jsonString(json["errmsg"]).nilIfEmpty
                    ?? PlatformHelpers.jsonString(json["show_msg"]).nilIfEmpty
                    ?? "获取目录失败"
                throw YunXError.server(code: String(errno), message: "\(msg) (errno=\(errno))")
            }
            guard let array = json["list"] as? [[String: Any]] else {
                throw YunXError.server(code: "BAD_LIST", message: "百度目录响应缺少 list 数组")
            }
            var fresh = 0
            for item in array {
                let isdir = PlatformHelpers.jsonInt(item["isdir"]) == 1
                let fname = PlatformHelpers.jsonString(item["server_filename"])
                let rawPath = PlatformHelpers.jsonString(item["path"])
                let path = rawPath.isEmpty
                    ? (dir == "/" ? "/\(fname)" : "\(dir.hasSuffix("/") ? String(dir.dropLast()) : dir)/\(fname)")
                    : rawPath
                let fsId = PlatformHelpers.jsonString(item["fs_id"])
                let uniqueKey = fsId.isEmpty ? path : fsId
                guard !uniqueKey.isEmpty, seen.insert(uniqueKey).inserted else { continue }
                fresh += 1
                let thumbs = item["thumbs"] as? [String: Any]
                let thumb = FileThumbnail.make(url: thumbs?["url3"] as? String, headers: thumbHeaders)
                    ?? FileThumbnail.make(url: thumbs?["url2"] as? String, headers: thumbHeaders)
                    ?? FileThumbnail.make(url: thumbs?["url1"] as? String, headers: thumbHeaders)
                files.append(ShareFile(
                    fid: isdir ? path : fsId,
                    fname: fname,
                    fsize: PlatformHelpers.jsonInt64(item["size"]),
                    isdir: isdir,
                    pdirFid: dir,
                    fidToken: isdir ? fsId : path,
                    modifyTime: PlatformHelpers.jsonString(item["server_mtime"]),
                    thumbnail: thumb
                ))
            }
            if array.count < 100 || fresh == 0 {
                break
            }
        }
        return files
    }

    private func personalListPageURL(dir: String, cookie: String, appChannel: Bool, page: Int) -> URL {
        let encDir = urlEncode(dir)
        if appChannel {
            let bduss = PlatformHelpers.cookieMap(from: cookie)["BDUSS"] ?? ""
            let appBdstoken = HashAndCipher.md5Hex(bduss)
            let uid = "\(HashAndCipher.md5Hex("yunx|\(bduss)").uppercased())|0"
            return URL(string: "https://pan.baidu.com/api/list?clienttype=1&app_id=\(Self.appId)&version=\(Self.appVersion)&channel=&bdstoken=\(appBdstoken)&devuid=\(uid)&cuid=\(uid)&apn_id=0_0&freeisp=0&queryfree=2&start=\(page * 100)&limit=100&preset=0&order=time&desc=1&dir=\(encDir)")!
        } else {
            return URL(string: "https://pan.baidu.com/api/list?channel=chunlei&clienttype=0&app_id=\(Self.appId)&web=1&page=\(page + 1)&num=100&order=time&desc=1&dir=\(encDir)")!
        }
    }

    private func ensureTempDir(account: CloudAccountRecord) async -> String {
        let target = "/\(Self.tempRootFolderName)"
        if let root = try? await listPersonalFiles(dirId: "/", account: account),
           root.contains(where: { $0.isdir && $0.fname == Self.tempRootFolderName }) {
            return target
        }
        if let created = try? await createFolder(name: Self.tempRootFolderName, parentId: "/", account: account),
           !created.isEmpty {
            return created
        }
        return "/"
    }

    private func transferItems(
        shareId: String,
        uk: String,
        sekey: String,
        fsIds: [String],
        toDir: String,
        cookie: String,
        bdstoken: String
    ) async throws -> [(fsId: String, path: String)] {
        let url = URL(string: "https://pan.baidu.com/share/transfer?shareid=\(shareId)&from=\(uk)&channel=chunlei&sekey=\(sekey)&ondup=newcopy&web=1&app_id=\(Self.appId)&bdstoken=\(bdstoken)&clienttype=0")!
        let fsidList = "[\(fsIds.map { "\"\($0)\"" }.joined(separator: ","))]"
        let body = "fsidlist=\(urlEncode(fsidList))&path=\(urlEncode(toDir))"
        let authCookie: String
        if !sekey.isEmpty && !cookie.contains("BDCLND=") {
            authCookie = "\(cookie); BDCLND=\(sekey)"
        } else {
            authCookie = cookie
        }
        let resp = try await httpClient.post(
            url,
            headers: [
                "Cookie": authCookie,
                "User-Agent": Self.webUserAgent,
                "Origin": "https://pan.baidu.com",
                "Referer": "https://pan.baidu.com/s/",
                "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8"
            ],
            body: Data(body.utf8)
        )
        let json = try resp.jsonObject()
        try checkErrno(json, fallback: "百度转存文件失败")
        let extra = json["extra"] as? [String: Any]
        let list = (extra?["list"] as? [[String: Any]]) ?? []
        return list.compactMap { entry in
            let newId = PlatformHelpers.jsonString(entry["to_fs_id"])
            guard !newId.isEmpty else { return nil }
            let newPath = PlatformHelpers.jsonString(entry["to"])
            return (newId, newPath)
        }
    }

    private struct LocatedDownload {
        let url: String
        let plan: BaiduP2PPlan?
    }

    private func identity(cookie: String, bduss: String) async throws -> BaiduDownloadRequest.Identity {
        let cacheKey = HashAndCipher.sha256Hex(cookie)
        if let cached = identities.withLock({ $0[cacheKey] }) { return cached }
        guard let fields = try await fetchTemplateVariables(fields: "[\"uk\"]", cookie: cookie) else {
            throw YunXError.authExpired("无法确认百度网盘账号，请重新登录")
        }
        let uid = PlatformHelpers.jsonString(fields["uk"])
        let response = try? await httpClient.postForm(
            URL(string: "https://pan.baidu.com/api/report/user")!,
            headers: ["Cookie": cookie, "User-Agent": Self.webUserAgent, "X-Requested-With": "XMLHttpRequest"],
            fields: [("action", "pc_uniyunguanjia_login"), ("timestamp", String(Int64(Date().timeIntervalSince1970)))],
            allowRedirects: false
        )
        try Task.checkCancellation()
        let json = try? response?.jsonObject()
        let uinfo = response?.isSuccessful == true && PlatformHelpers.jsonString(json?["errno"]) == "0"
            ? json?["uinfo"] as? String : nil
        let identity = try BaiduDownloadRequest.Identity(uid: uid, bduss: bduss, uinfo: uinfo)
        if !identity.sessionKey.isEmpty { identities.withLock { $0[cacheKey] = identity } }
        return identity
    }

    private func locateDownload(path: String, fsId: String, size: Int64, cookie: String) async throws -> LocatedDownload {
        guard let bduss = BaiduCookie.fields(cookie)["BDUSS"], BaiduCookie.isComplete(cookie) else {
            throw YunXError.loginRequired("请先完成百度网盘登录")
        }
        let identity = try await identity(cookie: cookie, bduss: bduss)
        let request = try BaiduDownloadRequest(path: path, bduss: bduss, identity: identity, time: Int64(Date().timeIntervalSince1970))
        let response = try await httpClient.post(
            request.url, headers: [
                "Cookie": cookie, "User-Agent": BaiduP2PPlan.userAgent,
                "Accept": "*/*", "Content-Type": "application/x-www-form-urlencoded"
            ], body: Data("0".utf8), allowRedirects: false
        )
        guard response.isSuccessful else { throw YunXError.network("百度网盘取链失败，请稍后重试") }
        let json = try response.jsonObject()
        try checkErrno(json, fallback: "百度获取下载地址失败")
        let urls = BaiduDownloadRequest.cdnURLs(json)
        guard let first = urls.first else {
            throw YunXError.server(code: "NOLINK", message: "百度未返回可用的 HTTPS 下载地址")
        }
        let cdn = LocatedDownload(url: first, plan: nil)
        guard settings.baiduP2P.enabled, !fsId.isEmpty else { return cdn }
        let query = HTTPClient.formEncodedBody([("method", "query"), ("fsid", fsId), ("uk", identity.uid), ("path", path)])
        guard let url = URL(string: "https://pan.baidu.com/cms/fgid?\(query)"),
              let info = try? await httpClient.get(url, headers: ["Cookie": cookie, "User-Agent": Self.webUserAgent], allowRedirects: false),
              info.isSuccessful, let file = try? info.jsonObject(), PlatformHelpers.jsonString(file["error_code"]) == "0",
              let fgid = file["fgid"] as? String, !fgid.isEmpty, fgid.utf8.count <= 256 else {
            try Task.checkCancellation()
            DiagnosticLog.shared.warn(.download, "百度 P2P 资源信息不可用，已改用 CDN")
            return cdn
        }
        let remoteSize = PlatformHelpers.jsonInt64(file["fsize"])
        let total = size > 0 ? size : remoteSize
        guard total > 0, remoteSize <= 0 || remoteSize == total else { return cdn }
        return LocatedDownload(url: first, plan: request.plan(json: json, fgid: fgid, size: total, urls: urls))
    }

    private func performDelete(paths: [String], cookie: String, bdstoken: String) async throws -> Bool {
        let listData = try JSONSerialization.data(withJSONObject: paths)
        let listStr = String(data: listData, encoding: .utf8) ?? "[]"
        let url = URL(string: "https://pan.baidu.com/api/filemanager?async=2&onnest=fail&opera=delete&bdstoken=\(bdstoken)&newVerify=1&clienttype=0&app_id=\(Self.appId)&web=1")!
        let resp = try await httpClient.postForm(
            url,
            headers: [
                "Cookie": cookie,
                "User-Agent": Self.netdiskUserAgent,
                "Referer": "https://yun.baidu.com/disk/main"
            ],
            fields: [("filelist", listStr)]
        )
        let json = try resp.jsonObject()
        guard resp.isSuccessful, let errno = Int(PlatformHelpers.jsonString(json["errno"])) else {
            throw YunXError.network("百度未确认删除结果")
        }
        if errno == 0 {
            for item in json["info"] as? [[String: Any]] ?? [] {
                try checkErrno(item, fallback: "百度文件删除失败")
            }
            return true
        }
        try checkErrno(json, fallback: "百度删除文件失败")
        return false
    }

    private func fetchUploadServers(cookie: String, bdstoken: String, sign: String) async -> [String] {
        var urlStr = "https://d.pcs.baidu.com/rest/2.0/pcs/file?channel=chunlei&web=1&app_id=\(Self.appId)&clienttype=0&bdstoken=\(bdstoken)&method=locateupload&upload_version=2.0"
        if !sign.isEmpty { urlStr += "&uploadsign=\(urlEncode(sign))" }
        guard let url = URL(string: urlStr),
              let resp = try? await httpClient.get(url, headers: [
                "Cookie": cookie,
                "User-Agent": Self.netdiskUserAgent
              ]),
              let json = try? resp.jsonObject() else {
            return []
        }
        var servers = [String]()
        var seen = Set<String>()
        for key in ["servers", "bak_servers"] {
            guard let arr = json[key] as? [[String: Any]] else { continue }
            for item in arr {
                let raw = PlatformHelpers.jsonString(item["server"])
                guard let parsed = URL(string: raw),
                      parsed.scheme == "https",
                      let host = parsed.host,
                      host.hasSuffix(".pcs.baidu.com") else {
                    continue
                }
                let origin = "https://\(host)"
                if seen.insert(origin).inserted {
                    servers.append(origin)
                }
                if servers.count >= 3 { return servers }
            }
        }
        let host = PlatformHelpers.jsonString(json["host"])
        if servers.isEmpty && host.hasSuffix(".pcs.baidu.com") {
            servers.append("https://\(host)")
        }
        return servers
    }

    private func checkErrno(_ json: [String: Any], fallback: String) throws {
        let errno = PlatformHelpers.jsonInt(json["errno"] ?? json["error_code"])
        guard errno != 0 else { return }
        if errno == -6 {
            throw YunXError.authExpired("百度网盘登录态已过期 (errno=-6)")
        }
        let msg = PlatformHelpers.jsonString(json["err_msg"]).nilIfEmpty
            ?? PlatformHelpers.jsonString(json["show_msg"]).nilIfEmpty
            ?? fallback
        throw YunXError.server(code: String(errno), message: "\(msg) (errno=\(errno))")
    }

    private func mapBaiduExpire(_ period: Int) -> Int {
        switch period {
        case 0: return ShareExpire.forever
        case 1: return ShareExpire.oneDay
        case 7: return ShareExpire.sevenDays
        case 30: return ShareExpire.thirtyDays
        default: return ShareExpire.unknown
        }
    }

    private func resolvedPath(for file: ShareFile) -> String {
        if file.isdir {
            if file.fid.hasPrefix("/") { return file.fid }
            if file.fidToken.hasPrefix("/") { return file.fidToken }
        } else if file.fidToken.hasPrefix("/") {
            return file.fidToken
        }
        if !file.isdir, !file.fidToken.isEmpty {
            return file.fidToken
        }
        let base = file.pdirFid.isEmpty ? "/" : file.pdirFid
        return base == "/" ? "/\(file.fname)" : "\(base.hasSuffix("/") ? String(base.dropLast()) : base)/\(file.fname)"
    }

    private func resolvedFsId(for file: ShareFile) -> String {
        if file.isdir, !file.fidToken.isEmpty, !file.fidToken.hasPrefix("/") {
            return file.fidToken
        }
        return file.fid
    }

    private func urlEncode(_ raw: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
