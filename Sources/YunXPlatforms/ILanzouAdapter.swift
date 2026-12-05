// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (ILanzouApi.kt / ILanzouConstants.kt)

import Foundation
import YunXCore
import YunXEngine

public final class ILanzouAdapter: CloudDriveAdapter, @unchecked Sendable {
    public static let apiBase = "https://apis.ilanzou.com"
    public static let shareApiBase = "https://apix.ilanzou.com"
    public static let webSite = "https://www.ilanzou.com"
    public static let qiniuUpload = "https://upload.qiniup.com"
    public static let qiniuBucket = "wpanstore-lanzou"
    public static let aesKey = Data("lanZouY-disk-app".utf8)
    public static let webUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    public let platform: CloudPlatform = .ilanzou
    public let rootFolderId = "0"
    public let supportsGuestBrowse = true
    public let supportsGuestDownload = true
    public let supportsSaveToCloud = true
    public let supportsCreateShare = false
    public let supportsMoveFolder = true
    public let supportsQuota = true
    public let passcodeMode: PasscodeMode = .unsupported
    public let expireOptions: [Int] = []
    public let supportsMultiSourceDownload = false

    private let httpClient: HTTPClient
    private let accountStore: AccountStore

    public init(httpClient: HTTPClient = .shared, accountStore: AccountStore) {
        self.httpClient = httpClient
        self.accountStore = accountStore
    }

    public static func newUuid() -> String {
        let chars = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<16).map { _ in chars.randomElement()! })
    }

    // MARK: - 原生账号密码登录

    public func login(account: String, password: String) async throws -> CloudAccountCredentials {
        let name = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !password.isEmpty else {
            throw YunXError.invalidArgument("请输入蓝奏云优享版账号和密码")
        }
        guard name.count <= 254, password.count <= 256 else {
            throw YunXError.invalidArgument("账号或密码过长")
        }
        let uuid = Self.newUuid()
        let url = buildPersonalURL(path: "\(Self.apiBase)/unproved/login", uuid: uuid, appToken: nil, extra: true)
        let respJson = try await execPersonalWithWafRetry(
            url: url,
            method: "POST",
            bodyObj: ["loginName": name, "loginPwd": password],
            isLogin: true
        )
        let token = PlatformHelpers.jsonString((respJson["data"] as? [String: Any])?["appToken"])
        guard token.count >= 16 else {
            throw YunXError.server(code: "LOGIN", message: "蓝奏云优享版登录未返回有效 appToken")
        }
        let info = try? await fetchAccountInfo(appToken: token, uuid: uuid)
        return CloudAccountCredentials(
            account: name,
            password: password,
            appToken: token,
            uuid: uuid,
            userId: info?.userId ?? ""
        )
    }

    // MARK: - 凭证验证与自动重登

    public func validateCredentials(_ creds: CloudAccountCredentials) async throws -> String {
        let token = creds.appToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw YunXError.invalidArgument("蓝奏云优享版缺少 appToken")
        }
        let uuid = creds.uuid.isEmpty ? Self.newUuid() : creds.uuid
        let info = try await fetchAccountInfo(appToken: token, uuid: uuid)
        return info.nickname.isEmpty ? "优享版用户" : info.nickname
    }

    // MARK: - 分享浏览、下载与转存

    public func createShareSession(shareId: String, passcode: String, account: CloudAccountRecord?) async throws -> ShareSession {
        return ShareSession(
            platform: .ilanzou,
            shareId: shareId,
            stoken: account?.credentials.uuid.nilIfEmpty ?? Self.newUuid(),
            title: "蓝奏云优享版分享",
            passcode: "",
            isGuest: account == nil
        )
    }

    public func listShareFiles(session: ShareSession, dirId: String, account: CloudAccountRecord?) async throws -> [ShareFile] {
        let uuid = session.stoken.isEmpty ? Self.newUuid() : session.stoken
        var all = [ShareFile]()
        var seen = Set<String>()
        let cleanDirId = dirId.isEmpty ? "" : Self.stripPrefix(dirId)

        for page in 1...1000 {
            var params: [(String, String)] = []
            if !cleanDirId.isEmpty {
                params.append(("folderId", cleanDirId))
            }
            params.append(("offset", String(page)))
            params.append(("limit", "60"))
            let url = buildShareURL(path: "\(Self.shareApiBase)/unproved/share/list", uuid: uuid, shareId: session.shareId, params: params)
            let json = try await execShare(url: url)
            guard let list = json["list"] as? [[String: Any]], !list.isEmpty else { break }
            var added = 0
            for item in list {
                if let file = parseItem(item), seen.insert(file.fid).inserted {
                    all.append(file)
                    added += 1
                }
            }
            if added == 0 { break }
            let totalPage = PlatformHelpers.jsonInt(json["totalPage"])
            if totalPage > 0 && page >= totalPage { break }
            if totalPage <= 0 && list.count < 60 { break }
        }
        return all
    }

    public func getShareDownloadLink(
        session: ShareSession,
        file: ShareFile,
        account: CloudAccountRecord?,
        preferNoSave: Bool
    ) async throws -> DownloadLink {
        let uuid = session.stoken.isEmpty ? Self.newUuid() : session.stoken
        let userId = account?.credentials.userId ?? ""
        let rawId = Self.stripPrefix(file.fid)
        let tsMs = Int64(Date().timeIntervalSince1970 * 1000)
        let params: [(String, String)] = [
            ("downloadId", try aesHex("\(rawId)|\(userId)")),
            ("enable", "1"),
            ("devType", "6"),
            ("uuid", uuid),
            ("timestamp", try aesHex(String(tsMs))),
            ("auth", try aesHex("\(rawId)|\(tsMs)")),
            ("shareId", session.shareId)
        ]
        let query = params.map { "\($0.0)=\(encodeToken($0.1))" }.joined(separator: "&")
        let url = URL(string: "\(Self.shareApiBase)/unproved/file/redirect?\(query)")!
        return try await resolveRedirectDownload(
            url: url,
            baseOrigin: Self.shareApiBase,
            fid: file.fid,
            fileName: file.fname,
            fileSize: file.fsize
        )
    }

    public func saveFromShare(session: ShareSession, files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let fileIds = files.filter { !$0.isdir }.map { Self.stripPrefix($0.fid) }
        let folderIds = files.filter(\.isdir).map { Self.stripPrefix($0.fid) }
        let targetId = targetDirId.isEmpty ? "0" : Self.stripPrefix(targetDirId)
        let resp = try await callPersonalWithRelogin(account: account) { appToken, uuid in
            let url = self.buildPersonalURL(path: "\(Self.apiBase)/proved/file/transfer", uuid: uuid, appToken: appToken, extra: true)
            return try await self.execPersonalWithWafRetry(
                url: url,
                method: "POST",
                bodyObj: [
                    "targetFileId": fileIds.joined(separator: ","),
                    "targetFolderId": folderIds.joined(separator: ","),
                    "folderId": targetId,
                    "shareId": session.shareId
                ]
            )
        }
        let transferKey = PlatformHelpers.jsonString((resp["data"] as? [String: Any])?["transferKey"]).nilIfEmpty
            ?? PlatformHelpers.jsonString((resp["map"] as? [String: Any])?["transferKey"]).nilIfEmpty
            ?? PlatformHelpers.jsonString(resp["transferKey"]).nilIfEmpty
            ?? PlatformHelpers.jsonString(resp["data"])
        if !transferKey.isEmpty {
            for _ in 0..<20 {
                try await Task.sleep(nanoseconds: 500_000_000)
                let numResp = try await callPersonalWithRelogin(account: account) { appToken, uuid in
                    let url = self.buildPersonalURL(
                        path: "\(Self.apiBase)/proved/file/transfer/num",
                        uuid: uuid,
                        appToken: appToken,
                        extra: true,
                        params: [("transferKey", transferKey)]
                    )
                    return try await self.execPersonalWithWafRetry(url: url, method: "GET")
                }
                let num = PlatformHelpers.jsonInt((numResp["map"] as? [String: Any])?["num"])
                if num >= 1 { return }
            }
        }
    }

    // MARK: - 个人网盘管理

    public func listPersonalFiles(dirId: String, account: CloudAccountRecord) async throws -> [ShareFile] {
        let folderId = dirId.isEmpty ? "0" : Self.stripPrefix(dirId)
        var all = [ShareFile]()
        var seen = Set<String>()
        for page in 1...1000 {
            let json = try await callPersonalWithRelogin(account: account) { appToken, uuid in
                let url = self.buildPersonalURL(
                    path: "\(Self.apiBase)/proved/record/file/list",
                    uuid: uuid,
                    appToken: appToken,
                    extra: true,
                    params: [("offset", String(page)), ("limit", "60"), ("folderId", folderId), ("type", "0")]
                )
                return try await self.execPersonalWithWafRetry(url: url, method: "GET")
            }
            guard let list = json["list"] as? [[String: Any]], !list.isEmpty else { break }
            var added = 0
            for item in list {
                if let f = parseItem(item), seen.insert(f.fid).inserted {
                    all.append(f)
                    added += 1
                }
            }
            if added == 0 { break }
            let totalPage = PlatformHelpers.jsonInt(json["totalPage"])
            if totalPage > 0 && page >= totalPage { break }
            if totalPage <= 0 && list.count < 60 { break }
        }
        return all
    }

    public func getPersonalDownloadLink(file: ShareFile, account: CloudAccountRecord) async throws -> DownloadLink {
        let uuid = account.credentials.uuid.isEmpty ? Self.newUuid() : account.credentials.uuid
        let rawId = Self.stripPrefix(file.fid)
        let tsMs = Int64(Date().timeIntervalSince1970 * 1000)
        let encTs = try aesHex(String(tsMs))
        let userId = account.credentials.userId
        let url = buildPersonalURL(
            path: "\(Self.apiBase)/unproved/file/redirect",
            uuid: uuid,
            appToken: account.credentials.appToken,
            extra: false,
            params: [
                ("enable", "1"),
                ("downloadId", try aesHex("\(rawId)|\(userId)")),
                ("auth", try aesHex("\(rawId)|\(tsMs)")),
                ("timestamp", encTs)
            ],
            timestampOverride: encTs
        )
        return try await resolveRedirectDownload(
            url: url,
            baseOrigin: Self.apiBase,
            fid: file.fid,
            fileName: file.fname,
            fileSize: file.fsize
        )
    }

    public func getQuota(account: CloudAccountRecord) async throws -> QuotaInfo {
        let json = try await callPersonalWithRelogin(account: account) { appToken, uuid in
            let url = self.buildPersonalURL(path: "\(Self.apiBase)/proved/user/account/map", uuid: uuid, appToken: appToken, extra: true)
            return try await self.execPersonalWithWafRetry(url: url, method: "GET")
        }
        let map = (json["map"] as? [String: Any]) ?? [:]
        // 优享版容量接口单位为 KiB
        let used = PlatformHelpers.jsonInt64(map["usedSize"]) * 1024
        let total = (PlatformHelpers.jsonInt64(map["totalSize"])
            + PlatformHelpers.jsonInt64(map["vipSize"])
            + PlatformHelpers.jsonInt64(map["rewardSize"])) * 1024
        return QuotaInfo(used: used, total: total)
    }

    public func createFolder(name: String, parentId: String, account: CloudAccountRecord) async throws -> String {
        let cleanParent = parentId.isEmpty ? "0" : Self.stripPrefix(parentId)
        let json = try await callPersonalWithRelogin(account: account) { appToken, uuid in
            let url = self.buildPersonalURL(path: "\(Self.apiBase)/proved/file/folder/save", uuid: uuid, appToken: appToken, extra: true)
            return try await self.execPersonalWithWafRetry(
                url: url,
                method: "POST",
                bodyObj: [
                    "folderDesc": "",
                    "folderId": cleanParent,
                    "folderName": name
                ]
            )
        }
        let first = (json["list"] as? [[String: Any]])?.first
        let id = PlatformHelpers.jsonString(first?["id"])
        guard !id.isEmpty && id != "0" else {
            throw YunXError.server(code: "MKDIR", message: "蓝奏云优享版未返回目录 ID")
        }
        return "d:\(id)"
    }

    public func rename(file: ShareFile, newName: String, account: CloudAccountRecord) async throws {
        let rawId = Self.stripPrefix(file.fid)
        _ = try await callPersonalWithRelogin(account: account) { appToken, uuid in
            if file.isdir {
                let url = self.buildPersonalURL(path: "\(Self.apiBase)/proved/file/folder/edit", uuid: uuid, appToken: appToken, extra: true)
                return try await self.execPersonalWithWafRetry(
                    url: url,
                    method: "POST",
                    bodyObj: ["folderDesc": "", "folderId": rawId, "folderName": newName]
                )
            } else {
                let url = self.buildPersonalURL(path: "\(Self.apiBase)/proved/file/edit", uuid: uuid, appToken: appToken, extra: true)
                return try await self.execPersonalWithWafRetry(
                    url: url,
                    method: "POST",
                    bodyObj: ["fileDesc": "", "fileId": rawId, "fileName": newName]
                )
            }
        }
    }

    public func move(files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let folderIds = files.filter(\.isdir).map { Self.stripPrefix($0.fid) }
        let fileIds = files.filter { !$0.isdir }.map { Self.stripPrefix($0.fid) }
        let dest = targetDirId.isEmpty ? "0" : Self.stripPrefix(targetDirId)
        _ = try await callPersonalWithRelogin(account: account) { appToken, uuid in
            let url = self.buildPersonalURL(path: "\(Self.apiBase)/proved/file/folder/move", uuid: uuid, appToken: appToken, extra: true)
            return try await self.execPersonalWithWafRetry(
                url: url,
                method: "POST",
                bodyObj: [
                    "folderIds": folderIds.joined(separator: ","),
                    "fileIds": fileIds.joined(separator: ","),
                    "targetId": dest
                ]
            )
        }
    }

    public func delete(files: [ShareFile], account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let folderIds = files.filter(\.isdir).map { Self.stripPrefix($0.fid) }
        let fileIds = files.filter { !$0.isdir }.map { Self.stripPrefix($0.fid) }
        _ = try await callPersonalWithRelogin(account: account) { appToken, uuid in
            let url = self.buildPersonalURL(path: "\(Self.apiBase)/proved/file/delete", uuid: uuid, appToken: appToken, extra: true)
            return try await self.execPersonalWithWafRetry(
                url: url,
                method: "POST",
                bodyObj: [
                    "folderIds": folderIds.joined(separator: ","),
                    "fileIds": fileIds.joined(separator: ","),
                    "status": 0
                ]
            )
        }
    }

    public func createShare(request: CloudShareCreateRequest, account: CloudAccountRecord) async throws -> ShareInfo {
        throw YunXError.unsupported("蓝奏云优享版未公开个人盘创建分享接口")
    }

    public func upload(file: UploadSource, io: UploadIo, parentId: String, account: CloudAccountRecord) async throws {
        let folderId = parentId.isEmpty ? "0" : Self.stripPrefix(parentId)
        io.progress(.preparing)
        let md5 = try io.digest(.md5)
        let sizeKiB = max(Int64(1), (file.size + 1023) / 1024)

        let pre = try await callPersonalWithRelogin(account: account) { appToken, uuid in
            let preUrl = self.buildPersonalURL(path: "\(Self.apiBase)/proved/7n/getUpToken", uuid: uuid, appToken: appToken, extra: true)
            return try await self.execPersonalWithWafRetry(
                url: preUrl,
                method: "POST",
                bodyObj: [
                    "fileId": "",
                    "fileName": file.name,
                    "fileSize": sizeKiB,
                    "folderId": folderId,
                    "md5": md5,
                    "type": 1
                ]
            )
        }
        let upToken = PlatformHelpers.jsonString(pre["upToken"])
        guard !upToken.isEmpty else {
            throw YunXError.server(code: "UPLOAD", message: "蓝奏云优享版未返回七牛 upToken")
        }
        if upToken == "-1" {
            let rapidId = PlatformHelpers.jsonString((pre["map"] as? [String: Any])?["fileId"])
            guard !rapidId.isEmpty else {
                throw YunXError.server(code: "RAPID", message: "秒传命中但未返回 fileId")
            }
            io.progress(.finishing, sent: file.size)
            return
        }

        var effectiveAccount = account.credentials.account
        if effectiveAccount.isEmpty {
            let uuid = account.credentials.uuid.isEmpty ? Self.newUuid() : account.credentials.uuid
            effectiveAccount = (try? await fetchAccountInfo(appToken: account.credentials.appToken, uuid: uuid).account) ?? ""
        }
        guard !effectiveAccount.isEmpty else {
            throw YunXError.authExpired("蓝奏云优享版上传对象键缺少账号名")
        }

        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy/MM/dd"
        let dateStr = formatter.string(from: Date())
        let ms = Int64(Date().timeIntervalSince1970 * 1000)
        let key = "disk/\(dateStr)/\(effectiveAccount)/\(ms).rar"

        let qiniuHeaders: [String: String] = [
            "User-Agent": Self.webUserAgent,
            "Origin": Self.webSite,
            "Referer": "\(Self.webSite)/"
        ]
        let partSize: Int64 = 8 * 1024 * 1024
        let callbackToken: String
        if file.size <= partSize {
            let formResp = try await io.sendMultipart(
                url: Self.qiniuUpload,
                headers: qiniuHeaders,
                fields: [
                    ("token", upToken),
                    ("key", key),
                    ("fname", file.name)
                ],
                fieldName: "file",
                fileName: file.name,
                start: 0,
                end: file.size,
                retries: 0
            )
            guard formResp.isSuccessful else {
                throw YunXError.server(code: "HTTP_\(formResp.code)", message: "七牛表单直传失败 (HTTP \(formResp.code))")
            }
            callbackToken = PlatformHelpers.jsonString(formResp.jsonObject()?["token"])
        } else {
            var authHeaders = qiniuHeaders
            authHeaders["Authorization"] = "UpToken \(upToken)"
            let encKey = HashAndCipher.base64UrlEncode(Data(key.utf8), keepPadding: true)
            let base = "\(Self.qiniuUpload)/buckets/\(Self.qiniuBucket)/objects/\(encKey)/uploads"
            let initResp = try await io.sendText(url: base, method: "POST", headers: authHeaders, contentType: "application/octet-stream", body: "", retries: 0)
            guard initResp.isSuccessful,
                  let uploadId = initResp.jsonObject()?["uploadId"] as? String,
                  !uploadId.isEmpty else {
                throw YunXError.server(code: "QINIU", message: "七牛分片上传初始化失败")
            }
            var parts = [[String: Any]]()
            var offset: Int64 = 0
            while offset < file.size {
                let stop = min(file.size, offset + partSize)
                let num = parts.count + 1
                let partResp = try await io.sendSlice(
                    url: "\(base)/\(uploadId)/\(num)",
                    method: "PUT",
                    headers: authHeaders,
                    start: offset,
                    end: stop,
                    retries: 1
                )
                guard partResp.isSuccessful,
                      let etag = partResp.jsonObject()?["etag"] as? String,
                      !etag.isEmpty else {
                    throw YunXError.server(code: "QINIU", message: "七牛分片 \(num) 上传失败")
                }
                parts.append(["partNumber": num, "etag": etag])
                offset = stop
            }
            io.progress(.finishing, sent: file.size)
            let commitData = try JSONSerialization.data(withJSONObject: ["fname": file.name, "parts": parts])
            let commitBody = String(data: commitData, encoding: .utf8) ?? "{}"
            let commitResp = try await io.sendText(
                url: "\(base)/\(uploadId)",
                method: "POST",
                headers: authHeaders,
                contentType: "application/json",
                body: commitBody,
                retries: 0
            )
            guard commitResp.isSuccessful else {
                throw YunXError.server(code: "QINIU", message: "七牛分片合并失败")
            }
            callbackToken = PlatformHelpers.jsonString(commitResp.jsonObject()?["token"])
        }

        guard !callbackToken.isEmpty else {
            throw YunXError.server(code: "QINIU", message: "七牛未返回回调确认 token")
        }
        io.progress(.finishing, sent: file.size)
        let uuid = account.credentials.uuid.isEmpty ? Self.newUuid() : account.credentials.uuid
        let timeFmt = DateFormatter()
        timeFmt.calendar = Calendar(identifier: .gregorian)
        timeFmt.locale = Locale(identifier: "en_US_POSIX")
        timeFmt.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSS"

        for _ in 0..<30 {
            try io.checkAlive()
            let resUrl = buildPersonalURL(
                path: "\(Self.apiBase)/unproved/7n/results",
                uuid: uuid,
                appToken: nil,
                extra: true,
                params: [
                    ("tokenList", callbackToken),
                    ("tokenTime", timeFmt.string(from: Date()))
                ]
            )
            let pollJson = try await execPersonalWithWafRetry(url: resUrl, method: "POST")
            if let list = pollJson["list"] as? [[String: Any]], let first = list.first, PlatformHelpers.jsonInt(first["status"]) == 1 {
                return
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw YunXError.server(code: "UPLOAD_TIMEOUT", message: "蓝奏云优享版等待文件落库超时")
    }

    public func downloadHeaders(link: DownloadLink, account: CloudAccountRecord?) -> [String: String] {
        [
            "User-Agent": Self.webUserAgent,
            "Origin": Self.webSite,
            "Referer": "\(Self.webSite)/"
        ]
    }

    // MARK: - 内部请求与加密助手

    private func fetchAccountInfo(appToken: String, uuid: String) async throws -> (userId: String, account: String, nickname: String) {
        let url = buildPersonalURL(path: "\(Self.apiBase)/proved/user/account/map", uuid: uuid, appToken: appToken, extra: true)
        let json = try await execPersonalWithWafRetry(url: url, method: "GET")
        guard let map = json["map"] as? [String: Any] else {
            throw YunXError.authExpired("蓝奏云优享版未返回用户信息")
        }
        let userId = PlatformHelpers.jsonString(map["userId"])
        let account = PlatformHelpers.jsonString(map["account"])
        let nick = PlatformHelpers.jsonString(map["nickName"]).nilIfEmpty
            ?? PlatformHelpers.jsonString(map["nickname"]).nilIfEmpty
            ?? account
        guard !userId.isEmpty else {
            throw YunXError.authExpired("蓝奏云优享版登录态无效")
        }
        return (userId, account, nick)
    }

    private func callPersonalWithRelogin(
        account: CloudAccountRecord,
        work: (String, String) async throws -> [String: Any]
    ) async throws -> [String: Any] {
        let uuid = account.credentials.uuid.isEmpty ? Self.newUuid() : account.credentials.uuid
        do {
            return try await work(account.credentials.appToken, uuid)
        } catch YunXError.authExpired(let msg) {
            // 若存有明文账号密码则自动重登续期
            guard !account.credentials.account.isEmpty, !account.credentials.password.isEmpty else {
                throw YunXError.authExpired(msg)
            }
            let relogin = try await login(account: account.credentials.account, password: account.credentials.password)
            _ = try? accountStore.saveCloudAccount(
                platform: .ilanzou,
                credentials: relogin,
                nickname: account.metadata.nickname,
                accountLabel: account.metadata.accountLabel,
                explicitId: account.id
            )
            return try await work(relogin.appToken, relogin.uuid)
        }
    }

    private func resolveRedirectDownload(
        url: URL,
        baseOrigin: String,
        fid: String,
        fileName: String,
        fileSize: Int64
    ) async throws -> DownloadLink {
        let resp = try await httpClient.get(url, headers: browserHeaders(isJson: false), allowRedirects: false)
        let loc = resp.header("Location")
        if (300...399).contains(resp.statusCode), !loc.isEmpty {
            let resolved: String
            if let base = URL(string: baseOrigin), let abs = URL(string: loc, relativeTo: base)?.absoluteString {
                resolved = abs
            } else {
                resolved = loc
            }
            return DownloadLink(
                fid: fid,
                filename: fileName,
                downloadUrl: resolved,
                size: fileSize,
                headers: [
                    "User-Agent": Self.webUserAgent,
                    "Origin": Self.webSite,
                    "Referer": "\(Self.webSite)/"
                ]
            )
        }
        let json = try resp.jsonObject()
        let code = PlatformHelpers.jsonInt(json["code"], default: -1)
        if code == -1 || code == -2 {
            throw YunXError.authExpired("蓝奏云优享版登录已过期")
        }
        let directUrl = PlatformHelpers.jsonString(json["url"]).nilIfEmpty
            ?? PlatformHelpers.jsonString((json["data"] as? [String: Any])?["url"])
        guard !directUrl.isEmpty else {
            throw YunXError.server(code: String(code), message: PlatformHelpers.jsonString(json["msg"]).nilIfEmpty ?? "未获取到优享版下载直链")
        }
        return DownloadLink(
            fid: fid,
            filename: fileName,
            downloadUrl: directUrl,
            size: fileSize,
            headers: [
                "User-Agent": Self.webUserAgent,
                "Origin": Self.webSite,
                "Referer": "\(Self.webSite)/"
            ]
        )
    }

    private func parseItem(_ item: [String: Any]) -> ShareFile? {
        let fileType = PlatformHelpers.jsonInt(item["fileType"])
        if fileType == 2 {
            let fid = PlatformHelpers.jsonString(item["folderId"])
            guard !fid.isEmpty && fid != "0" else { return nil }
            return ShareFile(
                fid: "d:\(fid)",
                fname: PlatformHelpers.jsonString(item["folderName"]),
                fsize: 0,
                isdir: true,
                pdirFid: "",
                fidToken: "",
                modifyTime: PlatformHelpers.jsonString(item["updTime"]).nilIfEmpty ?? PlatformHelpers.jsonString(item["addTime"])
            )
        } else {
            let fid = PlatformHelpers.jsonString(item["fileId"])
            guard !fid.isEmpty && fid != "0" else { return nil }
            return ShareFile(
                fid: "f:\(fid)",
                fname: PlatformHelpers.jsonString(item["fileName"]),
                fsize: PlatformHelpers.jsonInt64(item["fileSize"]) * 1024,
                isdir: false,
                pdirFid: "",
                fidToken: "",
                modifyTime: PlatformHelpers.jsonString(item["updTime"]).nilIfEmpty ?? PlatformHelpers.jsonString(item["addTime"])
            )
        }
    }

    private func execShare(url: URL) async throws -> [String: Any] {
        let resp = try await httpClient.get(url, headers: browserHeaders(isJson: false))
        let json = try resp.jsonObject()
        let code = PlatformHelpers.jsonInt(json["code"], default: -1)
        guard code == 200 else {
            throw YunXError.server(code: String(code), message: PlatformHelpers.jsonString(json["msg"]).nilIfEmpty ?? "蓝奏云优享版分享接口返回失败 (\(code))")
        }
        return json
    }

    private func execPersonalWithWafRetry(
        url: URL,
        method: String,
        bodyObj: [String: Any]? = nil,
        isLogin: Bool = false
    ) async throws -> [String: Any] {
        for attempt in 0..<2 {
            let resp: HTTPResponse
            if method == "POST" {
                let bodyData = try bodyObj.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
                resp = try await httpClient.post(url, headers: browserHeaders(isJson: bodyObj != nil), body: bodyData)
            } else {
                resp = try await httpClient.get(url, headers: browserHeaders(isJson: false))
            }
            let ct = resp.header("Content-Type").lowercased()
            if resp.statusCode == 409 && ct.contains("text/html") && attempt == 0 {
                continue
            }
            if resp.statusCode == 401 || resp.statusCode == 403 {
                throw YunXError.authExpired("蓝奏云优享版登录已失效 (HTTP \(resp.statusCode))")
            }
            guard resp.isSuccessful else {
                throw YunXError.server(code: "HTTP_\(resp.statusCode)", message: "蓝奏云优享版请求失败 (HTTP \(resp.statusCode))")
            }
            guard let json = try? resp.jsonObject() else {
                if ct.contains("text/html") && attempt == 0 { continue }
                throw YunXError.server(code: "JSON", message: "蓝奏云优享版响应解析失败")
            }
            let code = PlatformHelpers.jsonInt(json["code"], default: -1)
            if code == 200 { return json }
            if !isLogin && (code == -1 || code == -2) {
                throw YunXError.authExpired("蓝奏云优享版 appToken 已失效 (code=\(code))")
            }
            let msg = PlatformHelpers.jsonString(json["msg"]).nilIfEmpty ?? "蓝奏云优享版请求错误 (code=\(code))"
            throw YunXError.server(code: String(code), message: msg)
        }
        throw YunXError.server(code: "WAF", message: "蓝奏云优享版风控拦截 (HTTP 409)")
    }

    private func browserHeaders(isJson: Bool) -> [String: String] {
        var h: [String: String] = [
            "User-Agent": Self.webUserAgent,
            "Origin": Self.webSite,
            "Referer": "\(Self.webSite)/",
            "Accept": "application/json, text/plain, */*",
            "Accept-Language": "zh-CN,zh;q=0.9",
            "sec-ch-ua": "\"Google Chrome\";v=\"131\", \"Chromium\";v=\"131\", \"Not_A Brand\";v=\"24\"",
            "sec-ch-ua-mobile": "?0",
            "sec-ch-ua-platform": "\"Windows\"",
            "sec-fetch-dest": "empty",
            "sec-fetch-mode": "cors",
            "sec-fetch-site": "same-site"
        ]
        if isJson {
            h["Content-Type"] = "application/json; charset=utf-8"
        }
        return h
    }

    private func buildPersonalURL(
        path: String,
        uuid: String,
        appToken: String?,
        extra: Bool,
        params: [(String, String)] = [],
        timestampOverride: String? = nil
    ) -> URL {
        let tsHex = timestampOverride ?? ((try? aesHex(String(Int64(Date().timeIntervalSince1970 * 1000)))) ?? "")
        var parts: [(String, String)] = [
            ("uuid", uuid),
            ("devType", "6"),
            ("devCode", uuid),
            ("devModel", "chrome"),
            ("devVersion", "125"),
            ("appVersion", ""),
            ("timestamp", tsHex)
        ]
        if let appToken, !appToken.isEmpty {
            parts.append(("appToken", appToken))
        }
        if extra { parts.append(("extra", "2")) }
        parts.append(contentsOf: params)
        let query = parts.map { "\($0.0)=\(encodeToken($0.1))" }.joined(separator: "&")
        return URL(string: "\(path)?\(query)")!
    }

    private func buildShareURL(
        path: String,
        uuid: String,
        shareId: String,
        params: [(String, String)]
    ) -> URL {
        let tsHex = (try? aesHex(String(Int64(Date().timeIntervalSince1970 * 1000)))) ?? ""
        var parts: [(String, String)] = [
            ("uuid", uuid),
            ("devType", "6"),
            ("devCode", uuid),
            ("devModel", "Chrome"),
            ("devVersion", "125"),
            ("appVersion", ""),
            ("timestamp", tsHex),
            ("extra", "2"),
            ("shareId", shareId)
        ]
        parts.append(contentsOf: params)
        let query = parts.map { "\($0.0)=\(encodeToken($0.1))" }.joined(separator: "&")
        return URL(string: "\(path)?\(query)")!
    }

    private func encodeToken(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~:")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func aesHex(_ plain: String) throws -> String {
        let cipher = try HashAndCipher.aesCrypt(data: Data(plain.utf8), key: Self.aesKey, iv: nil, encrypt: true, ecb: true)
        return HashAndCipher.hexLower(cipher)
    }

    private static func stripPrefix(_ fid: String) -> String {
        if fid.hasPrefix("d:") || fid.hasPrefix("f:") { return String(fid.dropFirst(2)) }
        return fid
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
