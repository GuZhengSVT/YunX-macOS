// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (C139Api.kt / C139Constants.kt / C139Kouling.kt / C139DeviceInfo.kt)

import Foundation
import YunXCore
import YunXEngine

public final class C139Adapter: CloudDriveAdapter, @unchecked Sendable {
    public static let shareBase = "https://share-kd-njs.yun.139.com"
    public static let cloudBase = "https://personal-kd-njs.yun.139.com"
    public static let pcUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    public static let shareMobileUserAgent =
        "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/150.0.0.0 Mobile Safari/537.36"

    public let platform: CloudPlatform = .c139
    public let rootFolderId = "/"
    public let supportsGuestBrowse = true
    public let supportsGuestDownload = false
    public let supportsSaveToCloud = true
    public let supportsCreateShare = true
    public let passcodeMode: PasscodeMode = .serverGenerated
    public let supportsMultiSourceDownload = false

    private let httpClient: HTTPClient
    private let accountStore: AccountStore

    public init(httpClient: HTTPClient = .shared, accountStore: AccountStore) {
        self.httpClient = httpClient
        self.accountStore = accountStore
    }

    public static func isValidCookieShape(_ cookie: String) -> Bool {
        let map = PlatformHelpers.cookieMap(from: cookie)
        if let auth = map["authorization"], !auth.isEmpty { return true }
        return !(map["Os_SSo_Sid"] ?? "").isEmpty && !(map["RMKEY"] ?? "").isEmpty
    }

    public static func extractAuthorization(from account: CloudAccountRecord?) -> String? {
        guard let account else { return nil }
        if !account.credentials.authorization.isEmpty {
            return account.credentials.authorization
        }
        return PlatformHelpers.cookieMap(from: account.credentials.cookie)["authorization"]?.nilIfEmpty
    }

    public static func extractAccountFull(from cookie: String, authorization: String?) -> String {
        let map = PlatformHelpers.cookieMap(from: cookie)
        if let enc = map["ORCHES-I-ACCOUNT-ENCRYPT"], !enc.isEmpty,
           let d = Data(base64Encoded: enc, options: .ignoreUnknownCharacters),
           let s = String(data: d, encoding: .utf8), !s.isEmpty {
            return s
        }
        if let auth = authorization, !auth.isEmpty, let acc = accountFromAuthorization(auth) {
            return acc
        }
        return map["Login_UserNumber"] ?? ""
    }

    public static func accountFromAuthorization(_ authorization: String) -> String? {
        let b64 = authorization.replacingOccurrences(of: "Basic", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let d = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
              let decoded = String(data: d, encoding: .utf8) else {
            return nil
        }
        let parts = decoded.split(separator: ":")
        guard parts.count >= 2 else { return nil }
        let acc = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        return acc.isEmpty ? nil : acc
    }

    // MARK: - 凭证验证

    public func validateCredentials(_ creds: CloudAccountCredentials) async throws -> String {
        let cookie = creds.cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        let auth = creds.authorization.nilIfEmpty ?? PlatformHelpers.cookieMap(from: cookie)["authorization"]
        guard let auth, !auth.isEmpty else {
            throw YunXError.invalidArgument("移动云盘 Cookie 缺少 authorization（Basic ...）")
        }
        // 通过列根目录验证个人云盘 APISIX 会话真实有效
        let tempRecord = CloudAccountRecord(
            metadata: CloudAccountMetadata(id: "verify_\(UUID().uuidString)", platform: .c139),
            credentials: CloudAccountCredentials(cookie: cookie, authorization: auth)
        )
        _ = try await fetchCloudPage(parentId: "/", account: tempRecord, cursor: nil)
        let map = PlatformHelpers.cookieMap(from: cookie)
        return map["ORCHES-I-ACCOUNT-SIMPLIFY"]?.nilIfEmpty
            ?? Self.extractAccountFull(from: cookie, authorization: auth).nilIfEmpty
            ?? "移动云盘用户"
    }

    // MARK: - 139 个人云盘口令 XML 接口（AES-192-CBC）

    public func resolveKouling(
        _ command: C139Kouling,
        account: CloudAccountRecord?
    ) async throws -> (shareUrl: String, linkId: String, title: String, password: String) {
        let cookie = account?.credentials.cookie ?? ""
        let auth = Self.extractAuthorization(from: account)
        let fullAccount = Self.extractAccountFull(from: cookie, authorization: auth)
        let deviceId = accountStore.persistentDeviceId(key: "c139_device_id", byteCount: 16)

        let infoXmlReq = """
        <getOutLinkInfo>
          <getOutLinkInfoReq>
            <account>\(xmlEscape(fullAccount))</account>
            <linkID></linkID>
            <passwd>\(xmlEscape(command.password))</passwd>
            <isPasswd>\(command.password.isEmpty ? 0 : 1)</isPasswd>
            <linkCode>\(xmlCdata(command.code))</linkCode>
            <linkCodeType>\(command.codeType)</linkCodeType>
          </getOutLinkInfoReq>
        </getOutLinkInfo>
        """
        let infoRespXml = try await postShareCodeXml(
            url: URL(string: "\(Self.shareBase)/yun-share/richlifeApp/devapp/IOutLink")!,
            plainXml: infoXmlReq,
            authorization: auth,
            deviceId: deviceId
        )
        let info = try parseKoulingInfoXml(infoRespXml)
        let effectivePwd = command.password.isEmpty ? info.password : command.password

        let genXmlReq = """
        <getOutLinkGeneralV4>
          <getOutLinkGeneralReq>
            <account>\(xmlEscape(fullAccount))</account>
            <linkID></linkID>
            <passwd>\(xmlEscape(effectivePwd))</passwd>
            <isPasswd>\(effectivePwd.isEmpty ? 0 : 1)</isPasswd>
            <linkCode>\(xmlCdata(command.code))</linkCode>
            <linkCodeType>\(command.codeType)</linkCodeType>
          </getOutLinkGeneralReq>
        </getOutLinkGeneralV4>
        """
        let genRespXml = try await postShareCodeXml(
            url: URL(string: "\(Self.shareBase)/yun-share/richlifeApp/devapp/saes_CYOutLink.IOutLink")!,
            plainXml: genXmlReq,
            authorization: auth,
            deviceId: deviceId
        )
        let general = try parseKoulingGeneralXml(genRespXml)
        return (
            shareUrl: general.shareUrl,
            linkId: general.linkId,
            title: general.title.isEmpty ? info.title : general.title,
            password: effectivePwd
        )
    }

    // MARK: - 分享浏览与直链下载

    public func createShareSession(shareId: String, passcode: String, account: CloudAccountRecord?) async throws -> ShareSession {
        let general = try? await fetchOutLinkGeneral(linkId: shareId)
        let effectivePass = !passcode.isEmpty ? passcode : (general?.password ?? "")
        let title = (general?.title ?? "").nilIfEmpty ?? "移动云盘分享"
        return ShareSession(
            platform: .c139,
            shareId: shareId,
            stoken: "",
            title: title,
            passcode: effectivePass,
            isGuest: account == nil
        )
    }

    public func listShareFiles(session: ShareSession, dirId: String, account: CloudAccountRecord?) async throws -> [ShareFile] {
        let pCaID = dirId.isEmpty ? "root" : dirId
        let reqObj: [String: Any] = [
            "getOutLinkInfoReq": [
                "account": "",
                "linkID": session.shareId,
                "passwd": session.passcode,
                "caSrt": 1,
                "coSrt": 1,
                "srtDr": 0,
                "bNum": 1,
                "pCaID": pCaID,
                "eNum": 200
            ]
        ]
        let respJson = try await sharePostAnonymous(
            url: URL(string: "\(Self.shareBase)/yun-share/richlifeApp/devapp/IOutLink/getOutLinkInfoV6")!,
            plainObj: reqObj
        )
        let resultCode = PlatformHelpers.jsonString(respJson["resultCode"])
        if !resultCode.isEmpty && resultCode != "0" {
            if resultCode == "9188" {
                throw session.passcode.isEmpty
                    ? YunXError.passcodeRequired("请输入移动云盘提取码 (9188)")
                    : YunXError.wrongPasscode("移动云盘提取码错误 (9188)")
            }
            throw YunXError.server(code: resultCode, message: PlatformHelpers.jsonString(respJson["desc"]).nilIfEmpty ?? "获取移动云盘分享列表失败")
        }
        guard PlatformHelpers.jsonBool(respJson["success"] ?? true),
              let data = respJson["data"] as? [String: Any] else {
            return []
        }

        var items = [ShareFile]()
        if let caList = data["caLst"] as? [[String: Any]] {
            for item in caList {
                let id = PlatformHelpers.jsonString(item["caID"])
                guard !id.isEmpty else { continue }
                items.append(ShareFile(
                    fid: id,
                    fname: PlatformHelpers.jsonString(item["caName"]),
                    fsize: 0,
                    isdir: true,
                    pdirFid: pCaID,
                    fidToken: "",
                    modifyTime: PlatformHelpers.jsonString(item["udTime"]).nilIfEmpty ?? PlatformHelpers.jsonString(item["ctTime"])
                ))
            }
        }
        if let coList = data["coLst"] as? [[String: Any]] {
            for item in coList {
                let id = PlatformHelpers.jsonString(item["coID"])
                guard !id.isEmpty else { continue }
                let isDir = item["isdir"] != nil
                    ? PlatformHelpers.jsonBool(item["isdir"])
                    : PlatformHelpers.jsonInt(item["coType"] ?? 1) == 2
                items.append(ShareFile(
                    fid: id,
                    fname: PlatformHelpers.jsonString(item["coName"]),
                    fsize: PlatformHelpers.jsonInt64(item["coSize"]),
                    isdir: isDir,
                    pdirFid: pCaID,
                    fidToken: "",
                    modifyTime: PlatformHelpers.jsonString(item["udTime"]).nilIfEmpty ?? PlatformHelpers.jsonString(item["ctTime"])
                ))
            }
        }
        return items
    }

    public func getShareDownloadLink(
        session: ShareSession,
        file: ShareFile,
        account: CloudAccountRecord?,
        preferNoSave: Bool
    ) async throws -> DownloadLink {
        guard let account else {
            throw YunXError.loginRequired("移动云盘分享下载需要登录账号（支持直接取链免转存）")
        }
        let cookie = account.credentials.cookie
        let auth = Self.extractAuthorization(from: account)
        let fullAccount = Self.extractAccountFull(from: cookie, authorization: auth)
        let plainObj: [String: Any] = [
            "dlFromOutLinkReqV3": [
                "account": fullAccount,
                "linkID": session.shareId,
                "coIDLst": ["item": [file.fid]],
                "commonAccountInfo": [
                    "account": fullAccount,
                    "accountType": 1
                ]
            ]
        ]
        let respJson = try await sharePostEncrypted(
            url: URL(string: "\(Self.shareBase)/yun-share/richlifeApp/devapp/IOutLink/dlFromOutLinkV3")!,
            plainObj: plainObj,
            authorization: auth
        )
        let resultCode = PlatformHelpers.jsonString(respJson["resultCode"])
        if !resultCode.isEmpty && resultCode != "0" {
            throw YunXError.server(code: resultCode, message: PlatformHelpers.jsonString(respJson["desc"]).nilIfEmpty ?? "移动云盘取链失败")
        }
        guard PlatformHelpers.jsonBool(respJson["success"] ?? true),
              let data = respJson["data"] as? [String: Any] else {
            throw YunXError.server(code: "C139", message: "移动云盘未返回下载数据")
        }
        let urlStr = PlatformHelpers.jsonString(data["redrUrl"])
        guard !urlStr.isEmpty else {
            throw YunXError.server(code: "NOLINK", message: "移动云盘未返回 redrUrl 下载地址")
        }
        let rawName = PlatformHelpers.jsonString(data["fileName"]).nilIfEmpty
            ?? PlatformHelpers.jsonString(data["coName"]).nilIfEmpty
            ?? file.fname
        let size = PlatformHelpers.jsonInt64(data["coSize"]) > 0 ? PlatformHelpers.jsonInt64(data["coSize"]) : PlatformHelpers.jsonInt64(data["size"])
        return DownloadLink(
            fid: file.fid,
            filename: rawName.isEmpty ? file.fid : rawName,
            downloadUrl: urlStr,
            size: size > 0 ? size : file.fsize,
            headers: [
                "User-Agent": Self.pcUserAgent,
                "Referer": "https://yun.139.com/"
            ]
        )
    }

    public func saveFromShare(session: ShareSession, files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let auth = Self.extractAuthorization(from: account)
        let fullAccount = Self.extractAccountFull(from: account.credentials.cookie, authorization: auth)
        guard !fullAccount.isEmpty else {
            throw YunXError.authExpired("移动云盘缺少手机号/账号信息，无法转存")
        }
        let coIDs = files.filter { !$0.isdir }.map { "/\($0.fid)" }
        let caIDs = files.filter { $0.isdir }.map(\.fid)
        let reqObj: [String: Any] = [
            "createOuterLinkBatchOprTaskReq": [
                "msisdn": fullAccount,
                "ownerAccount": "",
                "taskType": 1,
                "taskInfo": [
                    "contentInfoList": coIDs,
                    "catalogInfoList": caIDs,
                    "newCatalogID": targetDirId.isEmpty ? "/" : targetDirId,
                    "linkID": session.shareId,
                    "newCatalogName": "手机图片",
                    "needPassword": true
                ],
                "linkID": session.shareId,
                "needPassword": true
            ],
            "commonAccountInfo": [
                "account": fullAccount,
                "accountType": 1
            ]
        ]
        let resp = try await sharePostEncrypted(
            url: URL(string: "\(Self.shareBase)/yun-share/richlifeApp/devapp/IBatchOprTask/createOuterLinkBatchOprTask")!,
            plainObj: reqObj,
            authorization: auth
        )
        let code = PlatformHelpers.jsonString(resp["resultCode"]).nilIfEmpty ?? PlatformHelpers.jsonString(resp["code"])
        if !code.isEmpty && code != "0" {
            throw YunXError.server(code: code, message: PlatformHelpers.jsonString(resp["desc"]).nilIfEmpty ?? "移动云盘转存任务创建失败")
        }
        let taskId = PlatformHelpers.jsonString((resp["data"] as? [String: Any])?["taskID"])
        if !taskId.isEmpty {
            for _ in 0..<20 {
                try await Task.sleep(nanoseconds: 500_000_000)
                let qObj: [String: Any] = [
                    "queryBatchOprTaskDetailReq": [
                        "taskID": taskId,
                        "msisdn": fullAccount,
                        "commonAccountInfo": ["account": fullAccount, "accountType": 1]
                    ]
                ]
                let qResp = try await sharePostEncrypted(
                    url: URL(string: "\(Self.shareBase)/yun-share/richlifeApp/devapp/IBatchOprTask/queryBatchOprTaskDetail")!,
                    plainObj: qObj,
                    authorization: auth
                )
                let data = qResp["data"] as? [String: Any]
                let task = data?["batchOprTask"] as? [String: Any]
                let progress = PlatformHelpers.jsonInt(task?["progress"])
                let status = PlatformHelpers.jsonInt(task?["taskStatus"])
                if progress >= 100 && status == 2 { return }
            }
        }
    }

    // MARK: - 个人网盘管理（明文 JSON + mcloud-sign + 全套 APISIX 头）

    public func listPersonalFiles(dirId: String, account: CloudAccountRecord) async throws -> [ShareFile] {
        let parent = dirId.isEmpty ? "/" : dirId
        var all = [ShareFile]()
        var seen = Set<String>()
        var cursor: String? = nil
        for _ in 0..<200 {
            let (pageFiles, next) = try await fetchCloudPage(parentId: parent, account: account, cursor: cursor)
            for f in pageFiles where !f.fid.isEmpty && seen.insert(f.fid).inserted {
                all.append(f)
            }
            guard let next, !next.isEmpty, next != cursor else { break }
            cursor = next
        }
        return all
    }

    public func getPersonalDownloadLink(file: ShareFile, account: CloudAccountRecord) async throws -> DownloadLink {
        let resp = try await cloudPost(
            url: URL(string: "\(Self.cloudBase)/hcy/file/getDownloadUrl")!,
            bodyObj: ["fileId": file.fid],
            account: account
        )
        try checkCloud(resp, fallback: "获取移动云盘直链失败")
        guard let data = resp["data"] as? [String: Any] else {
            throw YunXError.server(code: "NODATA", message: "移动云盘响应缺少 data")
        }
        let urlStr = PlatformHelpers.jsonString(data["url"])
        guard !urlStr.isEmpty else {
            throw YunXError.server(code: "NOLINK", message: "移动云盘未返回下载地址")
        }
        let size = PlatformHelpers.jsonInt64(data["size"])
        return DownloadLink(
            fid: file.fid,
            filename: PlatformHelpers.jsonString(data["name"]).nilIfEmpty ?? file.fname,
            downloadUrl: urlStr,
            size: size > 0 ? size : file.fsize,
            headers: [
                "User-Agent": Self.pcUserAgent,
                "Referer": "https://yun.139.com/"
            ]
        )
    }

    public func getQuota(account: CloudAccountRecord) async throws -> QuotaInfo {
        guard let auth = Self.extractAuthorization(from: account),
              let acc = Self.accountFromAuthorization(auth) else {
            throw YunXError.authExpired("移动云盘缺少账号信息")
        }
        let resp = try await cloudPost(
            url: URL(string: "https://user-njs.yun.139.com/user/disk/quota/detail")!,
            bodyObj: [
                "userDomainId": "",
                "commonAccountInfo": ["account": acc, "accountType": 1]
            ],
            account: account,
            needSkey: true
        )
        try checkCloud(resp, fallback: "获取移动云盘空间失败")
        let data = (resp["data"] as? [String: Any]) ?? [:]
        let total = PlatformHelpers.jsonInt64(data["diskSize"]) * 1024 * 1024
        let free = PlatformHelpers.jsonInt64(data["freeDiskSize"]) * 1024 * 1024
        let listUsed = (data["quotaList"] as? [[String: Any]])?.first.map {
            PlatformHelpers.jsonInt64($0["usedSize"]) * 1024 * 1024
        }
        let used = listUsed ?? max(0, total - free)
        return QuotaInfo(used: used, total: total)
    }

    public func createFolder(name: String, parentId: String, account: CloudAccountRecord) async throws -> String {
        let resp = try await cloudPost(
            url: URL(string: "\(Self.cloudBase)/hcy/file/create")!,
            bodyObj: [
                "parentFileId": parentId.isEmpty ? "/" : parentId,
                "name": name,
                "description": "",
                "type": "folder",
                "fileRenameMode": "force_rename"
            ],
            account: account
        )
        try checkCloud(resp, fallback: "移动云盘新建文件夹失败")
        let fid = PlatformHelpers.jsonString((resp["data"] as? [String: Any])?["fileId"])
        guard !fid.isEmpty else {
            throw YunXError.server(code: "MKDIR", message: "移动云盘未返回新建目录 fileId")
        }
        return fid
    }

    public func rename(file: ShareFile, newName: String, account: CloudAccountRecord) async throws {
        let resp = try await cloudPost(
            url: URL(string: "\(Self.cloudBase)/hcy/file/update")!,
            bodyObj: [
                "fileId": file.fid,
                "name": newName,
                "description": ""
            ],
            account: account
        )
        try checkCloud(resp, fallback: "移动云盘重命名失败")
    }

    public func move(files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let resp = try await cloudPost(
            url: URL(string: "\(Self.cloudBase)/hcy/file/batchMove")!,
            bodyObj: [
                "fileIds": files.map(\.fid),
                "toParentFileId": targetDirId.isEmpty ? "/" : targetDirId
            ],
            account: account
        )
        try checkCloud(resp, fallback: "移动云盘移动文件失败")
        let taskId = PlatformHelpers.jsonString((resp["data"] as? [String: Any])?["taskId"])
        if !taskId.isEmpty {
            try await pollCloudTask(taskId: taskId, account: account)
        }
    }

    public func delete(files: [ShareFile], account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let resp = try await cloudPost(
            url: URL(string: "\(Self.cloudBase)/hcy/recyclebin/batchTrash")!,
            bodyObj: ["fileIds": files.map(\.fid)],
            account: account
        )
        try checkCloud(resp, fallback: "移动云盘删除文件失败")
        let taskId = PlatformHelpers.jsonString((resp["data"] as? [String: Any])?["taskId"])
        if !taskId.isEmpty {
            try await pollCloudTask(taskId: taskId, account: account)
        }
    }

    public func createShare(request: CloudShareCreateRequest, account: CloudAccountRecord) async throws -> ShareInfo {
        guard !request.files.isEmpty else {
            throw YunXError.invalidArgument("请选择要分享的文件")
        }
        guard let auth = Self.extractAuthorization(from: account),
              let acc = Self.accountFromAuthorization(auth) else {
            throw YunXError.authExpired("移动云盘缺少账号信息")
        }
        let periodDays = try ShareExpire.daysOrNull(request.expiredType)
        let coIDs = request.files.filter { !$0.isdir }.map(\.fid)
        let caIDs = request.files.filter { $0.isdir }.map(\.fid)
        let title = request.title.isEmpty ? (request.files.first?.fname ?? "分享文件") : request.title
        var innerReq: [String: Any] = [
            "subLinkType": 0,
            "encrypt": 1,
            "coIDLst": coIDs,
            "caIDLst": caIDs,
            "pubType": 1,
            "dedicatedName": title,
            "periodUnit": 1,
            "viewerLst": [],
            "extInfo": ["isWatermark": 0, "shareChannel": "3001"],
            "commonAccountInfo": ["account": acc, "accountType": 1]
        ]
        if let periodDays {
            innerReq["period"] = periodDays
        }
        let resp = try await cloudPost(
            url: URL(string: "https://yun.139.com/orchestration/personalCloud-rebuild/outlink/v1.0/getOutLink")!,
            bodyObj: ["getOutLinkReq": innerReq],
            account: account,
            needSkey: true
        )
        let code = PlatformHelpers.jsonString(resp["code"])
        guard PlatformHelpers.jsonBool(resp["success"] ?? true), code == "0" || code == "0000" else {
            throw YunXError.server(code: code, message: PlatformHelpers.jsonString(resp["message"]).nilIfEmpty ?? "移动云盘创建分享失败")
        }
        let resSet = (((resp["data"] as? [String: Any])?["getOutLinkRes"] as? [String: Any])?["getOutLinkResSet"] as? [[String: Any]])
        guard let first = resSet?.first else {
            throw YunXError.server(code: "SHARE", message: "移动云盘未返回分享结果")
        }
        let shareUrl = PlatformHelpers.jsonString(first["linkUrl"])
        guard !shareUrl.isEmpty else {
            throw YunXError.server(code: "SHARE", message: "移动云盘未返回分享链接")
        }
        return ShareInfo(
            shareUrl: shareUrl,
            passcode: PlatformHelpers.jsonString(first["passwd"]),
            pwdId: PlatformHelpers.jsonString(first["linkID"]),
            title: title,
            expiredType: request.expiredType
        )
    }

    public func upload(file: UploadSource, io: UploadIo, parentId: String, account: CloudAccountRecord) async throws {
        io.progress(.preparing)
        let sha256 = try io.digest(.sha256)
        let partSize: Int64 = file.size > (30 * 1024 * 1024 * 1024) ? (512 * 1024 * 1024) : (100 * 1024 * 1024)
        let count = max(Int64(1), (file.size + partSize - 1) / partSize)
        var partSpecs = [[String: Any]]()
        partSpecs.reserveCapacity(Int(count))
        for index in 0..<count {
            let remaining = file.size - index * partSize
            partSpecs.append([
                "partNumber": Int(index + 1),
                "partSize": min(remaining, partSize),
                "parallelHashCtx": ["partOffset": index * partSize]
            ])
        }

        let createdResp = try await cloudPost(
            url: URL(string: "\(Self.cloudBase)/hcy/file/create")!,
            bodyObj: [
                "contentHash": sha256,
                "contentHashAlgorithm": "SHA256",
                "contentType": "application/octet-stream",
                "parallelUpload": false,
                "partInfos": Array(partSpecs.prefix(100)),
                "size": file.size,
                "parentFileId": parentId.isEmpty ? "/" : parentId,
                "name": file.name,
                "type": "file",
                "fileRenameMode": "auto_rename"
            ],
            account: account
        )
        try checkCloud(createdResp, fallback: "移动云盘创建上传任务失败")
        guard let data = createdResp["data"] as? [String: Any] else {
            throw YunXError.server(code: "UPLOAD", message: "移动云盘未返回上传任务 data")
        }
        if PlatformHelpers.jsonBool(data["exist"]) {
            throw YunXError.server(code: "EXIST", message: "远端已存在同名文件")
        }
        let fileId = PlatformHelpers.jsonString(data["fileId"])
        guard !fileId.isEmpty else {
            throw YunXError.server(code: "UPLOAD", message: "移动云盘未返回 fileId")
        }
        if PlatformHelpers.jsonBool(data["rapidUpload"]) {
            io.progress(.finishing, sent: file.size)
            return
        }
        let uploadId = PlatformHelpers.jsonString(data["uploadId"])
        guard !uploadId.isEmpty else {
            throw YunXError.server(code: "UPLOAD", message: "移动云盘未返回 uploadId")
        }

        var batch = data
        var first: Int64 = 0
        while first < count {
            if first > 0 {
                let sliceSpecs = Array(partSpecs.dropFirst(Int(first)).prefix(100))
                let batchResp = try await cloudPost(
                    url: URL(string: "\(Self.cloudBase)/hcy/file/getUploadUrl")!,
                    bodyObj: [
                        "fileId": fileId,
                        "uploadId": uploadId,
                        "partInfos": sliceSpecs
                    ],
                    account: account
                )
                try checkCloud(batchResp, fallback: "移动云盘批量获取分片上传地址失败")
                guard let batchData = batchResp["data"] as? [String: Any] else {
                    throw YunXError.server(code: "UPLOAD", message: "未返回分片地址批次")
                }
                batch = batchData
            }
            guard let addresses = batch["partInfos"] as? [[String: Any]], !addresses.isEmpty else {
                throw YunXError.server(code: "UPLOAD", message: "移动云盘未返回分片上传 URL")
            }
            for (i, part) in addresses.enumerated() {
                let partIndex = Int64(PlatformHelpers.jsonInt(part["partNumber"]) - 1)
                guard partIndex == first + Int64(i) else {
                    throw YunXError.server(code: "UPLOAD", message: "分片编号与请求顺序不一致")
                }
                let uploadUrl = PlatformHelpers.jsonString(part["uploadUrl"])
                guard !uploadUrl.isEmpty else {
                    throw YunXError.server(code: "UPLOAD", message: "移动云盘分片缺少 uploadUrl")
                }
                let start = partIndex * partSize
                let end = min(file.size, start + partSize)
                // 分片预签名 PUT 绝不能带 Authorization/网关头
                let resp = try await io.sendSlice(
                    url: uploadUrl,
                    method: "PUT",
                    headers: [
                        "Origin": "https://yun.139.com",
                        "Referer": "https://yun.139.com/"
                    ],
                    contentType: "application/octet-stream",
                    start: start,
                    end: end,
                    retries: 1
                )
                guard resp.isSuccessful else {
                    throw YunXError.server(code: "HTTP_\(resp.code)", message: "移动云盘分片上传失败 (HTTP \(resp.code))")
                }
            }
            first += Int64(addresses.count)
        }

        io.progress(.finishing, sent: file.size)
        let completeResp = try await cloudPost(
            url: URL(string: "\(Self.cloudBase)/hcy/file/complete")!,
            bodyObj: [
                "contentHash": sha256,
                "contentHashAlgorithm": "SHA256",
                "fileId": fileId,
                "uploadId": uploadId
            ],
            account: account
        )
        try checkCloud(completeResp, fallback: "移动云盘上传合并失败")
    }

    public func downloadHeaders(link: DownloadLink, account: CloudAccountRecord?) -> [String: String] {
        [
            "User-Agent": Self.pcUserAgent,
            "Referer": "https://yun.139.com/"
        ]
    }

    // MARK: - 内部加解密与请求构造

    private func fetchOutLinkGeneral(linkId: String) async throws -> (title: String, password: String)? {
        let reqObj: [String: Any] = [
            "getOutLinkGeneralReq": [
                "linkID": linkId,
                "isPasswd": 1,
                "account": ""
            ]
        ]
        let resp = try await sharePostAnonymous(
            url: URL(string: "\(Self.shareBase)/yun-share/richlifeApp/devapp/IOutLink/getOutLinkGeneral")!,
            plainObj: reqObj
        )
        let code = PlatformHelpers.jsonString(resp["resultCode"])
        if !code.isEmpty && code != "0" { return nil }
        guard PlatformHelpers.jsonBool(resp["success"] ?? true),
              let data = resp["data"] as? [String: Any],
              let general = data["getOutLinkGeneralResp"] as? [String: Any],
              let list = general["outLinkGeneral"] as? [[String: Any]],
              let first = list.first else {
            return nil
        }
        return (
            title: PlatformHelpers.jsonString(first["lkName"]),
            password: PlatformHelpers.jsonString(first["passwd"])
        )
    }

    private func fetchCloudPage(parentId: String, account: CloudAccountRecord, cursor: String?) async throws -> ([ShareFile], String?) {
        let cursorVal: Any = (cursor?.isEmpty == false && cursor != "null") ? cursor! : NSNull()
        let body: [String: Any] = [
            "pageInfo": ["pageSize": 100, "pageCursor": cursorVal],
            "orderBy": "updated_at",
            "orderDirection": "DESC",
            "parentFileId": parentId,
            "imageThumbnailStyleList": ["Small", "Large"]
        ]
        let resp = try await cloudPost(
            url: URL(string: "\(Self.cloudBase)/hcy/file/list")!,
            bodyObj: body,
            account: account
        )
        try checkCloud(resp, fallback: "获取移动云盘目录失败")
        guard let data = resp["data"] as? [String: Any] else { return ([], nil) }
        let thumbHeaders = [
            "User-Agent": Self.pcUserAgent,
            "Referer": "https://yun.139.com/"
        ]
        let items = (data["items"] as? [[String: Any]]) ?? []
        let files: [ShareFile] = items.compactMap { item in
            let fid = PlatformHelpers.jsonString(item["fileId"])
            guard !fid.isEmpty else { return nil }
            let thumb = thumbnailFrom(item: item, headers: thumbHeaders)
            return ShareFile(
                fid: fid,
                fname: PlatformHelpers.jsonString(item["name"]),
                fsize: PlatformHelpers.jsonInt64(item["size"]),
                isdir: PlatformHelpers.jsonString(item["type"]) == "folder",
                pdirFid: parentId,
                fidToken: fid,
                modifyTime: PlatformHelpers.jsonString(item["updatedAt"]),
                thumbnail: thumb
            )
        }
        let nextRaw = data["nextPageCursor"]
        let next: String?
        if nextRaw == nil || nextRaw is NSNull {
            next = nil
        } else {
            let s = PlatformHelpers.jsonString(nextRaw)
            next = (s.isEmpty || s == "null") ? nil : s
        }
        return (files, next)
    }

    private func pollCloudTask(taskId: String, account: CloudAccountRecord) async throws {
        for _ in 0..<20 {
            try await Task.sleep(nanoseconds: 500_000_000)
            let resp = try await cloudPost(
                url: URL(string: "\(Self.cloudBase)/hcy/task/get")!,
                bodyObj: ["taskId": taskId],
                account: account
            )
            try checkCloud(resp, fallback: "移动云盘异步任务查询失败")
            let info = (resp["data"] as? [String: Any])?["taskInfo"] as? [String: Any]
            let status = PlatformHelpers.jsonString(info?["status"]).lowercased()
            let progress = PlatformHelpers.jsonInt(info?["progress"])
            if status == "succeed" || status == "success" || status == "done" || progress >= 100 {
                return
            }
            if status == "failed" || status == "error" {
                throw YunXError.server(code: "TASK", message: "移动云盘任务执行失败")
            }
        }
    }

    private func thumbnailFrom(item: [String: Any], headers: [String: String]) -> FileThumbnail? {
        if let list = item["thumbnailUrls"] as? [[String: Any]] {
            var first: FileThumbnail?
            var large: FileThumbnail?
            for entry in list {
                guard let t = FileThumbnail.make(url: entry["url"] as? String, headers: headers) else { continue }
                if first == nil { first = t }
                if large == nil && PlatformHelpers.jsonString(entry["style"]).caseInsensitiveCompare("large") == .orderedSame {
                    large = t
                }
            }
            if let hit = large ?? first { return hit }
        }
        return FileThumbnail.make(url: item["bigthumbnailURL"] as? String, headers: headers)
            ?? FileThumbnail.make(url: item["midthumbnailURL"] as? String, headers: headers)
            ?? FileThumbnail.make(url: item["thumbnailURL"] as? String, headers: headers)
    }

    private func cloudPost(
        url: URL,
        bodyObj: [String: Any],
        account: CloudAccountRecord,
        needSkey: Bool = false
    ) async throws -> [String: Any] {
        guard let authorization = Self.extractAuthorization(from: account), !authorization.isEmpty else {
            throw YunXError.authExpired("移动云盘缺少 authorization 凭证")
        }
        let bodyData = try JSONSerialization.data(withJSONObject: bodyObj)
        let plainText = String(data: bodyData, encoding: .utf8) ?? "{}"
        var headers: [String: String] = [
            "Authorization": authorization,
            "mcloud-sign": C139Signing.mcloudSign(plainBody: plainText),
            "x-yun-channel-source": "10000034",
            "x-yun-app-channel": "10000034",
            "x-huawei-channelSrc": "10000034",
            "mcloud-version": "7.17.9",
            "mcloud-client": "10701",
            "mcloud-channel": "1000101",
            "mcloud-route": "001",
            "x-yun-module-type": "100",
            "x-yun-api-version": "v1",
            "x-yun-svc-type": "1",
            "x-SvcType": "1",
            "caller": "web",
            "x-inner-ntwk": "2",
            "CMS-DEVICE": "default",
            "x-m4c-src": "10002",
            "x-m4c-caller": "PC",
            "X-Deviceinfo": "||9|7.17.9|chrome|116.0.0.0|2cdaf7ada9e353c70eba99092e177991||windows 10||zh-CN|||",
            "x-yun-client-info": "||9|7.17.9|chrome|116.0.0.0|2cdaf7ada9e353c70eba99092e177991||windows 10||zh-CN|||dW5kZWZpbmVk||",
            "INNER-HCY-ROUTER-HTTPS": "1",
            "Sec-Fetch-Site": "same-site",
            "Sec-Fetch-Mode": "cors",
            "Sec-Fetch-Dest": "empty",
            "X-Requested-With": "mark.via",
            "Content-Type": "application/json;charset=UTF-8",
            "User-Agent": Self.pcUserAgent,
            "Origin": "https://yun.139.com",
            "Referer": "https://yun.139.com/",
            "Accept": "application/json, text/plain, */*"
        ]
        if !account.credentials.cookie.isEmpty {
            headers["Cookie"] = account.credentials.cookie
            if needSkey, let skey = PlatformHelpers.cookieMap(from: account.credentials.cookie)["skey"], !skey.isEmpty {
                headers["mcloud-skey"] = skey
            }
        }
        let resp = try await httpClient.post(url, headers: headers, body: bodyData)
        return try resp.jsonObject()
    }

    private func sharePostAnonymous(url: URL, plainObj: [String: Any]) async throws -> [String: Any] {
        let plainData = try JSONSerialization.data(withJSONObject: plainObj)
        let plainText = String(data: plainData, encoding: .utf8) ?? "{}"
        let encrypted = try C139Signing.encryptBody(plainText, key: C139Signing.shareAesKey)
        let resp = try await httpClient.post(
            url,
            headers: [
                "hcy-cool-flag": "1",
                "x-deviceinfo": "||3|12.27.0|||||chrome 150.0.0.0|360X444|zh-cn|||",
                "x-huawei-channelsrc": "10245500",
                "x-mm-source": "0002",
                "Content-Type": "application/json;charset=UTF-8",
                "User-Agent": Self.shareMobileUserAgent,
                "Origin": "https://yun.139.com",
                "Referer": "https://yun.139.com/",
                "Accept": "application/json, text/plain, */*"
            ],
            body: Data(encrypted.utf8)
        )
        let decryptedText = try C139Signing.decryptBody(resp.text, key: C139Signing.shareAesKey)
        guard let d = decryptedText.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            throw YunXError.server(code: "DECRYPT", message: "移动云盘分享响应解析失败")
        }
        return json
    }

    private func sharePostEncrypted(url: URL, plainObj: [String: Any], authorization: String?) async throws -> [String: Any] {
        let plainData = try JSONSerialization.data(withJSONObject: plainObj)
        let plainText = String(data: plainData, encoding: .utf8) ?? "{}"
        let encrypted = try C139Signing.encryptBody(plainText, key: C139Signing.shareAesKey)
        var headers: [String: String] = [
            "hcy-cool-flag": "1",
            "x-deviceinfo": "||3|12.27.0|||||chrome 150.0.0.0|360X444|zh-cn|||",
            "x-huawei-channelsrc": "10245500",
            "x-mm-source": "0002",
            "mcloud-sign": C139Signing.mcloudSign(plainBody: plainText),
            "Content-Type": "application/json;charset=UTF-8",
            "User-Agent": Self.shareMobileUserAgent,
            "Origin": "https://yun.139.com",
            "Referer": "https://yun.139.com/",
            "Accept": "application/json, text/plain, */*"
        ]
        if let authorization, !authorization.isEmpty {
            headers["Authorization"] = authorization
        }
        let resp = try await httpClient.post(url, headers: headers, body: Data(encrypted.utf8))
        let decryptedText = try C139Signing.decryptBody(resp.text, key: C139Signing.shareAesKey)
        guard let d = decryptedText.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            throw YunXError.server(code: "DECRYPT", message: "移动云盘分享响应解析失败")
        }
        return json
    }

    private func postShareCodeXml(url: URL, plainXml: String, authorization: String?, deviceId: String) async throws -> String {
        let appDevInfo = "1|127.0.0.1|1|13.2.4|Apple|macOS|\(deviceId)|02-00-00-00-00-00|android 14|1080X1920|zh||||021|0|"
        let encrypted = try C139Signing.encryptBody(plainXml, key: C139Signing.koulingAesKey)
        var headers: [String: String] = [
            "hcy-cool-flag": "1",
            "type-factory": "0",
            "Accept-Charset": "UTF-8",
            "Accept-Language": "zh-CN",
            "x-DeviceInfo": appDevInfo,
            "x-yun-client-info": appDevInfo,
            "x-yun-app-channel": "10000023",
            "x-huawei-channelSrc": "10000023",
            "x-MM-Source": "021",
            "x-SvcType": "1",
            "x-NetType": "1",
            "x-yun-user-agent": "android|macOS|android 14|mCloud13.2.4-021",
            "User-Agent": Self.shareMobileUserAgent,
            "Origin": "https://yun.139.com",
            "Referer": "https://yun.139.com/",
            "Content-Type": "text/xml; charset=UTF-8"
        ]
        if let authorization, !authorization.isEmpty {
            headers["Authorization"] = authorization
        }
        let resp = try await httpClient.post(url, headers: headers, body: Data(encrypted.utf8))
        guard resp.isSuccessful else {
            throw YunXError.server(code: "HTTP_\(resp.statusCode)", message: "移动云盘口令查询失败 (HTTP \(resp.statusCode))")
        }
        return try C139Signing.decryptBody(resp.text, key: C139Signing.koulingAesKey, fallbackPrefixes: ["<"])
    }

    private func parseKoulingInfoXml(_ xml: String) throws -> (title: String, password: String) {
        let doc = try XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever])
        guard let root = doc.rootElement() else {
            throw YunXError.server(code: "XML", message: "移动云盘口令响应 XML 无效")
        }
        try checkXmlResult(root)
        let title = (try? root.nodes(forXPath: "//getOutLinkInfoRes/lkName").first?.stringValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pwd = (try? root.nodes(forXPath: "//getOutLinkInfoRes/password").first?.stringValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (title, pwd)
    }

    private func parseKoulingGeneralXml(_ xml: String) throws -> (shareUrl: String, linkId: String, title: String) {
        let doc = try XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever])
        guard let root = doc.rootElement() else {
            throw YunXError.server(code: "XML", message: "移动云盘口令响应 XML 无效")
        }
        try checkXmlResult(root)
        let shareUrl = (try? root.nodes(forXPath: "//outLink/url").first?.stringValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !shareUrl.isEmpty else {
            throw YunXError.server(code: "KOULING", message: "移动云盘口令未解析到分享链接")
        }
        let linkId = (try? root.nodes(forXPath: "//outLink/linkID").first?.stringValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = (try? root.nodes(forXPath: "//outLink/lkName").first?.stringValue)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (shareUrl, linkId, title)
    }

    private func checkXmlResult(_ root: XMLElement) throws {
        let code = root.attribute(forName: "resultCode")?.stringValue ?? ""
        if !code.isEmpty && code != "0" {
            let desc = root.attribute(forName: "desc")?.stringValue ?? "口令解析失败"
            throw YunXError.server(code: code, message: desc)
        }
    }

    private func checkCloud(_ json: [String: Any], fallback: String) throws {
        let code = PlatformHelpers.jsonString(json["code"])
        if PlatformHelpers.jsonBool(json["success"] ?? true) && (code == "0000" || code == "0") {
            return
        }
        if code == "04000005" {
            throw YunXError.authExpired("移动云盘登录认证失败 (04000005)")
        }
        let msg = PlatformHelpers.jsonString(json["message"]).nilIfEmpty ?? fallback
        throw YunXError.server(code: code, message: msg)
    }

    private func xmlEscape(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&", with: "&amp;")
           .replacingOccurrences(of: "<", with: "&lt;")
           .replacingOccurrences(of: ">", with: "&gt;")
           .replacingOccurrences(of: "\"", with: "&quot;")
           .replacingOccurrences(of: "'", with: "&apos;")
    }

    private func xmlCdata(_ raw: String) -> String {
        "<![CDATA[\(raw.replacingOccurrences(of: "]]>", with: "]]]]><![CDATA[>"))]]>"
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
