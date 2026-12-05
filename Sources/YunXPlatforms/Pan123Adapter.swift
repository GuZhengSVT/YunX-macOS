// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (Pan123Api.kt / Pan123Constants.kt / Pan123LoginSupport.kt)

import Foundation
import YunXCore
import YunXEngine

public final class Pan123Adapter: CloudDriveAdapter, @unchecked Sendable {
    public static let apiBase = "https://yun.123pan.cn"
    public static let downloadBase = "https://www.123865.com"
    public static let signInUrl = "https://user.123pan.cn/api/user/sign_in"
    public static let webUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36"
    public static let dartUserAgent = "Dart/3.12 (dart:io)"
    public static let downloadReferer = "https://yun.123pan.cn/"

    public let platform: CloudPlatform = .pan123
    public let rootFolderId = "0"
    public let supportsGuestBrowse = true
    public let supportsGuestDownload = false
    public let supportsSaveToCloud = true
    public let supportsCreateShare = true
    public let passcodeMode: PasscodeMode = .optional
    public let supportsMultiSourceDownload = false

    private let httpClient: HTTPClient
    private let accountStore: AccountStore

    public init(httpClient: HTTPClient = .shared, accountStore: AccountStore) {
        self.httpClient = httpClient
        self.accountStore = accountStore
    }

    private func loginUuid() -> String {
        accountStore.persistentDeviceId(key: "pan123_login_uuid", byteCount: 16)
    }

    public static func isValidJwtShape(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 20 else { return false }
        let parts = trimmed.split(separator: ".")
        return parts.count == 3 && !parts[0].isEmpty && !parts[1].isEmpty
    }

    // MARK: - 原生账号密码登录（user.123pan.cn）

    public func passwordLogin(account: String, password: String) async throws -> CloudAccountCredentials {
        let passport = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !passport.isEmpty, !password.isEmpty else {
            throw YunXError.invalidArgument("请输入 123 云盘账号和密码")
        }
        guard passport.count <= 254, password.count <= 256 else {
            throw YunXError.invalidArgument("账号或密码长度超出限制")
        }
        let resp = try await httpClient.postJson(
            URL(string: Self.signInUrl)!,
            headers: [
                "platform": "web",
                "app-version": "132",
                "loginuuid": loginUuid(),
                "Origin": "https://user.123pan.cn",
                "Referer": "https://user.123pan.cn/",
                "User-Agent": Self.webUserAgent,
                "Content-Type": "application/json; charset=utf-8"
            ],
            jsonObject: [
                "passport": passport,
                "password": password,
                "remember": false
            ]
        )
        let json = (try? resp.jsonObject()) ?? [:]
        let code = PlatformHelpers.jsonInt(json["code"], default: -1)
        let token = PlatformHelpers.jsonString((json["data"] as? [String: Any])?["token"])
        guard resp.isSuccessful && code == 200 && Self.isValidJwtShape(token) else {
            // 脱敏处理：绝不原样透传风控/网关敏感细节
            let msg: String
            switch code {
            case 401, 5113:
                msg = "123 云盘账号或密码错误"
            case 5106:
                msg = "需要通过 123 云盘网页完成人机验证后再登录"
            default:
                msg = resp.isSuccessful ? "123 云盘登录失败 (code=\(code))" : "123 云盘登录请求失败 (HTTP \(resp.statusCode))"
            }
            throw YunXError.server(code: String(code), message: msg)
        }
        return CloudAccountCredentials(
            accessToken: token,
            deviceId: loginUuid(),
            account: passport
        )
    }

    // MARK: - 凭证验证

    public func validateCredentials(_ creds: CloudAccountCredentials) async throws -> String {
        let token = creds.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidJwtShape(token) else {
            throw YunXError.invalidArgument("123 云盘凭证 token 无效")
        }
        let json = try await getAuth(url: URL(string: "\(Self.apiBase)/b/api/user/info")!, path: "/b/api/user/info", token: token)
        try checkOk(json, fallback: "123 云盘登录态已失效")
        let data = json["data"] as? [String: Any]
        return PlatformHelpers.jsonString(data?["Nickname"]).nilIfEmpty ?? "123云盘用户"
    }

    // MARK: - 分享浏览与下载

    public func createShareSession(shareId: String, passcode: String, account: CloudAccountRecord?) async throws -> ShareSession {
        let first = try await fetchSharePage(shareKey: shareId, sharePwd: passcode, parentFileId: "0", next: "0", page: 1)
        return ShareSession(
            platform: .pan123,
            shareId: shareId,
            stoken: first.next ?? "-1",
            title: "123云盘分享",
            passcode: passcode,
            isGuest: account == nil
        )
    }

    public func listShareFiles(session: ShareSession, dirId: String, account: CloudAccountRecord?) async throws -> [ShareFile] {
        let parent = dirId.isEmpty ? "0" : dirId
        var all = [ShareFile]()
        var seen = Set<String>()
        var next = "0"
        var page = 1
        for _ in 0..<200 {
            let res = try await fetchSharePage(shareKey: session.shareId, sharePwd: session.passcode, parentFileId: parent, next: next, page: page)
            var fresh = 0
            for f in res.files where !f.fid.isEmpty && seen.insert(f.fid).inserted {
                all.append(f)
                fresh += 1
            }
            guard let cursor = res.next, cursor != "-1", fresh > 0 else { break }
            next = cursor
            page += 1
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
            throw YunXError.loginRequired("123 云盘分享下载需要先登录账号")
        }
        let token = account.credentials.accessToken
        let (s3KeyFlag, etag, _) = decodeFidToken(file.fidToken)
        let fidNum = Int64(file.fid) ?? 0
        let json = try await postAuth(
            url: URL(string: "\(Self.downloadBase)/b/api/share/download/info")!,
            path: "/b/api/share/download/info",
            bodyObj: [
                "ShareKey": session.shareId,
                "FileID": fidNum > 0 ? fidNum : file.fid,
                "S3KeyFlag": s3KeyFlag,
                "Size": file.fsize,
                "Etag": etag
            ],
            token: token,
            platformHeader: "android",
            appVersion: "39"
        )
        try checkOk(json, fallback: "123 云盘分享取链失败")
        let data = json["data"] as? [String: Any]
        let rawUrl = PlatformHelpers.jsonString(data?["DownloadURL"])
        guard !rawUrl.isEmpty else {
            throw YunXError.server(code: "NOLINK", message: "123 云盘未返回 DownloadURL")
        }
        let decoded = decodeDownloadUrl(rawUrl) ?? rawUrl
        let finalUrl = await followRedirectUrl(decoded)
        return DownloadLink(
            fid: file.fid,
            filename: file.fname,
            downloadUrl: finalUrl,
            size: file.fsize,
            headers: [
                "Referer": Self.downloadReferer,
                "User-Agent": Self.dartUserAgent
            ]
        )
    }

    public func saveFromShare(session: ShareSession, files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let token = account.credentials.accessToken
        let parentId = Int64(targetDirId.isEmpty ? "0" : targetDirId) ?? 0
        for file in files {
            let (s3KeyFlag, etag, storageNode) = decodeFidToken(file.fidToken)
            let shareSubdomain = String(s3KeyFlag.split(separator: "-", maxSplits: 1).first ?? "")
            guard !shareSubdomain.isEmpty else {
                throw YunXError.invalidArgument("123 云盘文件缺少 mshare 节点信息")
            }
            let fileId = Int64(file.fid) ?? 0
            let bodyObj: [String: Any] = [
                "fileList": [[
                    "fileID": fileId,
                    "fileId": fileId,
                    "size": file.fsize,
                    "etag": etag,
                    "type": file.isdir ? 1 : 0,
                    "parentFileID": parentId,
                    "parentFileId": parentId,
                    "fileName": file.fname,
                    "driveID": 0,
                    "driveId": 0,
                    "s3keyFlag": s3KeyFlag,
                    "S3KeyFlag": s3KeyFlag,
                    "StorageNode": storageNode
                ]],
                "shareKey": session.shareId,
                "sharePwd": session.passcode,
                "currentLevel": 1,
                "superAdmin": NSNull()
            ]
            // mshare 子域接口无需签名，但必须携带 Authorization + LoginUuid + platform + Dart UA
            let resp = try await httpClient.postJson(
                URL(string: "https://\(shareSubdomain).mshare.123pan.cn/b/api/restful/goapi/v1/file/copy/save")!,
                headers: [
                    "Authorization": "Bearer \(token)",
                    "LoginUuid": loginUuid(),
                    "platform": "web",
                    "Content-Type": "application/json;charset=UTF-8",
                    "User-Agent": Self.dartUserAgent
                ],
                jsonObject: bodyObj
            )
            let json = try resp.jsonObject()
            try checkOk(json, fallback: "123 云盘转存失败")
            if let taskId = (json["data"] as? [String: Any])?["taskID"] as? NSNumber, taskId.int64Value > 0 {
                try await pollCopySave(taskId: taskId.int64Value, shareSubdomain: shareSubdomain, token: token)
            }
        }
    }

    // MARK: - 个人网盘管理

    public func listPersonalFiles(dirId: String, account: CloudAccountRecord) async throws -> [ShareFile] {
        let token = account.credentials.accessToken
        let parent = dirId.isEmpty ? "0" : dirId
        var all = [ShareFile]()
        var seen = Set<String>()
        var next = "0"
        for _ in 0..<200 {
            let url = URL(string: "\(Self.apiBase)/b/api/file/list/new?driveId=0&limit=100&next=\(next)&orderBy=update_time&orderDirection=desc&parentFileId=\(parent)&trashed=false&SearchData=&Page=1&OnlyLookAbnormalFile=0&event=homeListFile&operateType=1&inDirectSpace=false")!
            let json = try await getAuth(url: url, path: "/b/api/file/list/new", token: token)
            try checkOk(json, fallback: "获取 123 云盘目录失败")
            guard let data = json["data"] as? [String: Any] else { break }
            let pageFiles = parseInfoList(data)
            var fresh = 0
            for f in pageFiles where !f.fid.isEmpty && seen.insert(f.fid).inserted {
                all.append(f)
                fresh += 1
            }
            let cursor = PlatformHelpers.jsonString(data["Next"])
            if cursor == "-1" || cursor.isEmpty || fresh == 0 { break }
            next = cursor
        }
        return all
    }

    public func getPersonalDownloadLink(file: ShareFile, account: CloudAccountRecord) async throws -> DownloadLink {
        let token = account.credentials.accessToken
        let (s3KeyFlag, etag, _) = decodeFidToken(file.fidToken)
        let json = try await postAuth(
            url: URL(string: "\(Self.apiBase)/api/file/download_info")!,
            path: "/api/file/download_info",
            bodyObj: [
                "driveId": 0,
                "etag": etag,
                "fileId": Int64(file.fid) ?? 0,
                "s3keyFlag": s3KeyFlag,
                "type": 0,
                "fileName": file.fname,
                "size": file.fsize
            ],
            token: token
        )
        try checkOk(json, fallback: "获取 123 云盘下载链接失败")
        let data = json["data"] as? [String: Any]
        let raw = PlatformHelpers.jsonString(data?["DownloadUrl"])
        guard !raw.isEmpty else {
            throw YunXError.server(code: "NOLINK", message: "123 云盘未返回 DownloadUrl")
        }
        let decoded = decodeDownloadUrl(raw) ?? raw
        let finalUrl = await followRedirectUrl(decoded)
        return DownloadLink(
            fid: file.fid,
            filename: file.fname,
            downloadUrl: finalUrl,
            size: file.fsize,
            headers: [
                "Referer": Self.downloadReferer,
                "User-Agent": Self.dartUserAgent
            ]
        )
    }

    public func getQuota(account: CloudAccountRecord) async throws -> QuotaInfo {
        let json = try await getAuth(url: URL(string: "\(Self.apiBase)/b/api/user/info")!, path: "/b/api/user/info", token: account.credentials.accessToken)
        try checkOk(json, fallback: "获取 123 云盘空间失败")
        let data = json["data"] as? [String: Any]
        return QuotaInfo(
            used: PlatformHelpers.jsonInt64(data?["SpaceUsed"]),
            total: PlatformHelpers.jsonInt64(data?["SpacePermanent"]) + PlatformHelpers.jsonInt64(data?["SpaceTemp"])
        )
    }

    public func createFolder(name: String, parentId: String, account: CloudAccountRecord) async throws -> String {
        let json = try await postAuth(
            url: URL(string: "\(Self.apiBase)/b/api/file/upload_request")!,
            path: "/b/api/file/upload_request",
            bodyObj: [
                "driveId": 0,
                "parentFileId": Int64(parentId.isEmpty ? "0" : parentId) ?? 0,
                "fileName": name,
                "size": 0,
                "type": 1,
                "etag": "",
                "duplicate": 1,
                "NotReuse": true,
                "event": "newCreateFolder",
                "operateType": 1,
                "RequestSource": NSNull()
            ],
            token: account.credentials.accessToken
        )
        try checkOk(json, fallback: "123 云盘新建文件夹失败")
        let data = json["data"] as? [String: Any]
        let info = data?["Info"] as? [String: Any]
        let fid = PlatformHelpers.jsonString(info?["FileId"]).nilIfEmpty
            ?? PlatformHelpers.jsonString(data?["FileId"]).nilIfEmpty
            ?? PlatformHelpers.jsonString(data?["fileId"])
        guard !fid.isEmpty && fid != "0" else {
            throw YunXError.server(code: "MKDIR", message: "123 云盘未返回新建目录 ID")
        }
        return fid
    }

    public func rename(file: ShareFile, newName: String, account: CloudAccountRecord) async throws {
        let json = try await postAuth(
            url: URL(string: "\(Self.apiBase)/b/api/file/rename")!,
            path: "/b/api/file/rename",
            bodyObj: [
                "driveId": 0,
                "fileId": Int64(file.fid) ?? 0,
                "fileName": newName,
                "duplicate": 1,
                "event": "fileRename",
                "operatePlace": "right",
                "RequestSource": NSNull()
            ],
            token: account.credentials.accessToken
        )
        try checkOk(json, fallback: "123 云盘重命名失败")
    }

    public func move(files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let fileIdList: [[String: Any]] = files.map { ["FileId": Int64($0.fid) ?? 0] }
        let json = try await postAuth(
            url: URL(string: "\(Self.apiBase)/b/api/file/mod_pid")!,
            path: "/b/api/file/mod_pid",
            bodyObj: [
                "fileIdList": fileIdList,
                "parentFileId": Int64(targetDirId.isEmpty ? "0" : targetDirId) ?? 0,
                "event": "fileMove",
                "operatePlace": 1,
                "RequestSource": NSNull()
            ],
            token: account.credentials.accessToken
        )
        try checkOk(json, fallback: "123 云盘移动文件失败")
    }

    public func delete(files: [ShareFile], account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let trashList: [[String: Any]] = files.map { f in
            let (s3, etag, _) = decodeFidToken(f.fidToken)
            return [
                "FileId": Int64(f.fid) ?? 0,
                "FileName": f.fname,
                "Type": f.isdir ? 1 : 0,
                "Size": f.fsize,
                "S3KeyFlag": s3,
                "Etag": etag
            ]
        }
        let json = try await postAuth(
            url: URL(string: "\(Self.apiBase)/b/api/file/trash")!,
            path: "/b/api/file/trash",
            bodyObj: [
                "driveId": 0,
                "fileTrashInfoList": trashList,
                "operation": true,
                "event": "intoRecycle",
                "operatePlace": 1,
                "safeBox": false
            ],
            token: account.credentials.accessToken
        )
        try checkOk(json, fallback: "123 云盘删除文件失败")
    }

    public func createShare(request: CloudShareCreateRequest, account: CloudAccountRecord) async throws -> ShareInfo {
        guard !request.files.isEmpty else {
            throw YunXError.invalidArgument("请选择要分享的文件")
        }
        let expiration = try ShareExpire.pan123ExpirationISO(request.expiredType)
        let title = request.title.isEmpty ? (request.files.first?.fname ?? "分享文件") : request.title
        var bodyObj: [String: Any] = [
            "driveId": 0,
            "expiration": expiration,
            "fileIdList": request.files.count == 1
                ? (Int64(request.files[0].fid) ?? 0)
                : request.files.map { Int64($0.fid) ?? 0 },
            "shareName": title,
            "event": "shareCreate",
            "fileNum": request.files.count,
            "shareModality": 4,
            "trafficLimitSwitch": 1,
            "trafficLimit": 0,
            "trafficSwitch": 1,
            "fillPwdSwitch": 0
        ]
        if !request.passcode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            bodyObj["sharePwd"] = request.passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let json = try await postAuth(
            url: URL(string: "\(Self.apiBase)/b/api/share/create")!,
            path: "/b/api/share/create",
            bodyObj: bodyObj,
            token: account.credentials.accessToken
        )
        try checkOk(json, fallback: "123 云盘创建分享失败")
        guard let data = json["data"] as? [String: Any] else {
            throw YunXError.server(code: "SHARE", message: "123 云盘未返回分享结果")
        }
        let shareKey = PlatformHelpers.jsonString(data["ShareKey"])
        guard !shareKey.isEmpty else {
            throw YunXError.server(code: "SHARE", message: "123 云盘未返回 ShareKey")
        }
        let linkList = data["shareLinkList"] as? [String: Any]
        let listFirst = (linkList?["list"] as? [String])?.first
        let standBy = linkList?["standBy"] as? String
        let shareUrl = (listFirst?.nilIfEmpty ?? standBy?.nilIfEmpty) ?? "https://www.123pan.com/s/\(shareKey)"
        return ShareInfo(
            shareUrl: shareUrl,
            passcode: request.passcode,
            pwdId: shareKey,
            title: title,
            expiredType: request.expiredType
        )
    }

    public func upload(file: UploadSource, io: UploadIo, parentId: String, account: CloudAccountRecord) async throws {
        let token = account.credentials.accessToken
        io.progress(.preparing)
        let etag = try io.digest(.md5)
        let pre = try await postAuth(
            url: URL(string: "\(Self.apiBase)/b/api/file/upload_request")!,
            path: "/b/api/file/upload_request",
            bodyObj: [
                "driveId": 0,
                "duplicate": 1,
                "etag": etag,
                "fileName": file.name,
                "parentFileId": Int64(parentId.isEmpty ? "0" : parentId) ?? 0,
                "size": file.size,
                "type": 0
            ],
            token: token
        )
        try checkOk(pre, fallback: "123 云盘上传任务创建失败")
        guard let data = pre["data"] as? [String: Any] else {
            throw YunXError.server(code: "UPLOAD", message: "123 云盘上传响应缺少 data")
        }
        let info = data["Info"] as? [String: Any]
        let fileId = PlatformHelpers.jsonString(info?["FileId"]).nilIfEmpty
            ?? PlatformHelpers.jsonString(data["FileId"]).nilIfEmpty
            ?? PlatformHelpers.jsonString(data["fileId"])
        guard !fileId.isEmpty && fileId != "0" else {
            throw YunXError.server(code: "UPLOAD", message: "123 云盘未返回文件 ID")
        }
        if PlatformHelpers.jsonBool(data["Reuse"]) {
            io.progress(.finishing, sent: file.size)
            return
        }
        let key = PlatformHelpers.jsonString(data["Key"])
        guard !key.isEmpty else {
            throw YunXError.server(code: "UPLOAD", message: "123 云盘未返回对象键 Key")
        }

        let accessKey = PlatformHelpers.jsonString(data["AccessKeyId"])
        let secretKey = PlatformHelpers.jsonString(data["SecretAccessKey"])
        let uploadId = PlatformHelpers.jsonString(data["UploadId"])
        let useDirectS3 = uploadId.isEmpty && !accessKey.isEmpty && !secretKey.isEmpty
        if useDirectS3 {
            try await io.s3Multipart(
                endpoint: PlatformHelpers.jsonString(data["EndPoint"]),
                bucket: PlatformHelpers.jsonString(data["Bucket"]),
                objectKey: key,
                accessKey: accessKey,
                secretKey: secretKey,
                region: "123pan",
                securityToken: PlatformHelpers.jsonString(data["SessionToken"]),
                pathStyle: true
            )
            io.progress(.finishing, sent: file.size)
            let comp = try await postAuth(
                url: URL(string: "\(Self.apiBase)/b/api/file/upload_complete")!,
                path: "/b/api/file/upload_complete",
                bodyObj: ["fileId": Int64(fileId) ?? 0],
                token: token
            )
            try checkOk(comp, fallback: "123 云盘合并文件失败")
            return
        }

        guard !uploadId.isEmpty else {
            throw YunXError.server(code: "UPLOAD", message: "123 云盘未返回 UploadId 与 S3 凭据")
        }
        // StorageNode 键必须显式存在（缺失时为 JSON null）
        let storageNode: Any = data["StorageNode"] ?? NSNull()
        let bucket = PlatformHelpers.jsonString(data["Bucket"])
        let chunkSize: Int64 = 16 * 1024 * 1024
        let count = max(Int64(1), (file.size + chunkSize - 1) / chunkSize)
        for index in 0..<count {
            let partStart = Int(index) + 1
            let partEnd = partStart + 1
            let isSingle = count == 1
            let path = isSingle ? "/b/api/file/s3_upload_object/auth" : "/b/api/file/s3_repare_upload_parts_batch"
            let url = URL(string: "\(Self.apiBase)\(path)")!
            let resp = try await postAuth(
                url: url,
                path: path,
                bodyObj: [
                    "StorageNode": storageNode,
                    "bucket": bucket,
                    "key": key,
                    "uploadId": uploadId,
                    "partNumberStart": partStart,
                    "partNumberEnd": partEnd
                ],
                token: token
            )
            try checkOk(resp, fallback: "123 云盘获取分片上传地址失败")
            let urls = (resp["data"] as? [String: Any])?["presignedUrls"] as? [String: Any]
            let partUrl = PlatformHelpers.jsonString(urls?[String(partStart)])
            guard !partUrl.isEmpty else {
                throw YunXError.server(code: "UPLOAD", message: "123 云盘分片 \(partStart) 缺少预签名地址")
            }
            let start = index * chunkSize
            let end = min(file.size, start + chunkSize)
            let upResp = try await io.sendSlice(url: partUrl, method: "PUT", start: start, end: end, retries: 1)
            guard upResp.isSuccessful else {
                throw YunXError.server(code: "HTTP_\(upResp.code)", message: "123 云盘分片上传失败 (HTTP \(upResp.code))")
            }
        }

        io.progress(.finishing, sent: file.size)
        let compV2 = try await postAuth(
            url: URL(string: "\(Self.apiBase)/b/api/file/upload_complete/v2")!,
            path: "/b/api/file/upload_complete/v2",
            bodyObj: [
                "StorageNode": storageNode,
                "bucket": bucket,
                "key": key,
                "uploadId": uploadId,
                "fileId": Int64(fileId) ?? 0,
                "fileSize": file.size,
                "isMultipart": count > 1
            ],
            token: token
        )
        try checkOk(compV2, fallback: "123 云盘上传完成确认失败")
    }

    public func downloadHeaders(link: DownloadLink, account: CloudAccountRecord?) -> [String: String] {
        [
            "Referer": Self.downloadReferer,
            "User-Agent": Self.dartUserAgent
        ]
    }

    // MARK: - 内部请求与解码

    private func fetchSharePage(
        shareKey: String,
        sharePwd: String,
        parentFileId: String,
        next: String,
        page: Int
    ) async throws -> (files: [ShareFile], next: String?) {
        let encKey = shareKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? shareKey
        var urlStr = "\(Self.apiBase)/b/api/share/get?limit=100&next=\(next)&orderBy=file_name&orderDirection=asc&shareKey=\(encKey)&ParentFileId=\(parentFileId)&Page=\(page)"
        let cleanPwd = sharePwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanPwd.isEmpty {
            let encPwd = cleanPwd.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? cleanPwd
            urlStr += "&SharePwd=\(encPwd)"
        }
        let resp = try await httpClient.get(URL(string: urlStr)!, headers: ["User-Agent": Self.dartUserAgent])
        let json = try resp.jsonObject()
        let code = PlatformHelpers.jsonInt(json["code"], default: -1)
        if code != 0 {
            let msg = PlatformHelpers.jsonString(json["message"])
            if msg.contains("提取码") || msg.contains("密码") {
                throw cleanPwd.isEmpty
                    ? YunXError.passcodeRequired("请输入 123 云盘提取码")
                    : YunXError.wrongPasscode("123 云盘提取码错误")
            }
            try checkOk(json, fallback: "获取 123 云盘分享失败")
        }
        guard let data = json["data"] as? [String: Any] else { return ([], "-1") }
        if PlatformHelpers.jsonBool(data["Expired"]) {
            throw YunXError.server(code: "EXPIRED", message: "123 云盘分享链接已过期")
        }
        let files = parseInfoList(data)
        let cursor = PlatformHelpers.jsonString(data["Next"])
        return (files, cursor == "-1" ? nil : cursor)
    }

    private func pollCopySave(taskId: Int64, shareSubdomain: String, token: String) async throws {
        for _ in 0..<15 {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let url = URL(string: "https://\(shareSubdomain).mshare.123pan.cn/b/api/restful/goapi/v1/file/copy/save/get?taskID=\(taskId)")!
            let resp = try await httpClient.get(url, headers: [
                "Authorization": "Bearer \(token)",
                "LoginUuid": loginUuid(),
                "platform": "web",
                "User-Agent": Self.dartUserAgent
            ])
            let json = try resp.jsonObject()
            if PlatformHelpers.jsonInt(json["code"], default: -1) != 0 {
                let msg = PlatformHelpers.jsonString(json["message"])
                if !msg.isEmpty {
                    throw YunXError.server(code: "SAVE", message: msg)
                }
                continue
            }
            guard let data = json["data"] as? [String: Any] else { continue }
            let status = PlatformHelpers.jsonInt(data["status"], default: -1)
            let state = PlatformHelpers.jsonString(data["state"]).lowercased()
            if PlatformHelpers.jsonBool(data["finished"])
                || status == 2 || status == 3
                || state == "success" || state == "done" || state == "2"
                || data["fileId"] != nil || data["FileId"] != nil || data["newFileId"] != nil {
                return
            }
        }
    }

    private func parseInfoList(_ data: [String: Any]) -> [ShareFile] {
        guard let arr = data["InfoList"] as? [[String: Any]] else { return [] }
        return arr.compactMap { item in
            let fid = PlatformHelpers.jsonString(item["FileId"])
            guard !fid.isEmpty else { return nil }
            let isDir = PlatformHelpers.jsonInt(item["Type"]) == 1
            let token = "\(PlatformHelpers.jsonString(item["S3KeyFlag"]))|\(PlatformHelpers.jsonString(item["Etag"]))|\(PlatformHelpers.jsonString(item["StorageNode"]))"
            let thumbUrl = Self.buildThumbnailUrl(
                downloadUrl: PlatformHelpers.jsonString(item["DownloadUrl"]),
                platformThumbnail: PlatformHelpers.jsonString(item["Thumbnail"])
            )
            return ShareFile(
                fid: fid,
                fname: PlatformHelpers.jsonString(item["FileName"]),
                fsize: PlatformHelpers.jsonInt64(item["Size"]),
                isdir: isDir,
                pdirFid: PlatformHelpers.jsonString(item["ParentFileId"]),
                fidToken: token,
                modifyTime: PlatformHelpers.jsonString(item["UpdateAt"]),
                thumbnail: FileThumbnail.make(url: thumbUrl)
            )
        }
    }

    public static func buildThumbnailUrl(downloadUrl: String, platformThumbnail: String) -> String {
        let provided = platformThumbnail.trimmingCharacters(in: .whitespacesAndNewlines)
        if provided.lowercased().hasPrefix("https://") { return provided }
        let trimmed = downloadUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("https://") else { return "" }
        let hashParts = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let body = String(hashParts[0])
        let fragment = hashParts.count > 1 ? "#\(hashParts[1])" : ""
        let qParts = body.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let path = String(qParts[0])
        let query = qParts.count > 1 ? String(qParts[1]) : ""
        var params = query.split(separator: "&").map(String.init).filter {
            !$0.isEmpty && !$0.hasPrefix("w=") && !$0.hasPrefix("h=") && !$0.hasPrefix("trade_key=")
        }
        params.append("w=120")
        params.append("h=120")
        params.append("trade_key=123pan-thumbnail")
        return "\(path)?\(params.joined(separator: "&"))\(fragment)"
    }

    private func decodeFidToken(_ token: String) -> (String, String, String) {
        let parts = token.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        return (
            parts.count > 0 ? parts[0] : "",
            parts.count > 1 ? parts[1] : "",
            parts.count > 2 ? parts[2] : ""
        )
    }

    private func decodeDownloadUrl(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.contains("://") {
            guard let d = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters),
                  let str = String(data: d, encoding: .utf8),
                  str.lowercased().hasPrefix("http") else {
                return nil
            }
            return str
        }
        guard let range = trimmed.range(of: "params=") else { return nil }
        let tail = String(trimmed[range.upperBound...])
        let paramStr = String(tail.split(separator: "&", maxSplits: 1).first ?? "")
        guard let data = HashAndCipher.base64UrlDecode(paramStr),
              let str = String(data: data, encoding: .utf8),
              str.lowercased().hasPrefix("http") else {
            return nil
        }
        return str
    }

    private func followRedirectUrl(_ initialUrl: String) async -> String {
        var current = initialUrl
        for _ in 0..<5 {
            guard let u = URL(string: current),
                  let resp = try? await httpClient.get(u, headers: [
                    "Referer": Self.downloadReferer,
                    "User-Agent": Self.dartUserAgent
                  ]) else {
                break
            }
            let clHeader = resp.header("Content-Length")
            let cl = Int64(clHeader) ?? Int64(resp.data.count)
            guard cl <= 8192,
                  resp.text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{"),
                  let obj = try? resp.jsonObject(),
                  let next = (obj["data"] as? [String: Any])?["redirect_url"] as? String,
                  !next.isEmpty else {
                break
            }
            current = next
        }
        return current
    }

    private func getAuth(url: URL, path: String, token: String) async throws -> [String: Any] {
        let signed = Pan123Signing.makeSign(path: path)
        let resp = try await httpClient.get(url, headers: [
            "platform": "web",
            "app-version": "3",
            "authorization": "Bearer \(token)",
            "loginuuid": loginUuid(),
            "auth-key": signed.authKey,
            "auth-value": signed.authValue,
            "User-Agent": Self.webUserAgent,
            "Accept": "application/json, text/plain, */*"
        ])
        return try resp.jsonObject()
    }

    private func postAuth(
        url: URL,
        path: String,
        bodyObj: [String: Any],
        token: String,
        platformHeader: String = "web",
        appVersion: String = "3"
    ) async throws -> [String: Any] {
        let signed = Pan123Signing.makeSign(path: path)
        let resp = try await httpClient.postJson(
            url,
            headers: [
                "platform": platformHeader,
                "app-version": appVersion,
                "authorization": "Bearer \(token)",
                "loginuuid": loginUuid(),
                "auth-key": signed.authKey,
                "auth-value": signed.authValue,
                "Content-Type": "application/json;charset=UTF-8",
                "User-Agent": Self.webUserAgent
            ],
            jsonObject: bodyObj
        )
        return try resp.jsonObject()
    }

    private func checkOk(_ json: [String: Any], fallback: String) throws {
        let code = PlatformHelpers.jsonInt(json["code"], default: -1)
        if code == 0 { return }
        if code == 401 {
            throw YunXError.authExpired("123 云盘登录已过期 (401)")
        }
        let msg = PlatformHelpers.jsonString(json["message"]).nilIfEmpty ?? fallback
        throw YunXError.server(code: String(code), message: "\(msg) (code=\(code))")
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
