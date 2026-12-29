// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ ae85eb0 (LanzouApi.kt / LanzouConstants.kt)

import Foundation
import YunXCore
import YunXEngine

public final class LanzouAdapter: CloudDriveAdapter, @unchecked Sendable {
    public static let webUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    public static let mydiskUrl = "https://pc.woozooo.com/mydisk.php"
    public static let mydiskFilesUrl = "https://pc.woozooo.com/mydisk.php?item=files&action=index"
    public static let douploadUrl = "https://pc.woozooo.com/doupload.php"
    public static let html5upUrl = "https://pc.woozooo.com/html5up.php"
    public static let accountsUrl = "https://accounts.woozooo.com/accounts.php"
    public static let origin = "https://pc.woozooo.com"

    public let platform: CloudPlatform = .lanzou
    public let rootFolderId = "-1"
    public let supportsGuestBrowse = true
    public let supportsGuestDownload = true
    public let supportsSaveToCloud = false
    public let supportsCreateShare = true
    public let supportsMoveFolder = false
    public let supportsQuota = false
    public let batchShareSupportsMultiple = false
    public let passcodeMode: PasscodeMode = .serverGenerated
    public let expireOptions: [Int] = []
    public let supportsMultiSourceDownload = false

    private let httpClient: HTTPClient
    private let accountStore: AccountStore
    private let hostCookies = LockedBox<[String: [String: String]]>([:])

    public init(httpClient: HTTPClient = .shared, accountStore: AccountStore) {
        self.httpClient = httpClient
        self.accountStore = accountStore
    }

    public static func isLanzouHost(_ host: String) -> Bool {
        host.range(of: #"^(?:[a-z0-9-]+\.)*(?:lanzou[a-z]?|lan[zs]o[ux]|lanzn)\.(?:com|net|org|cn)$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    public static func normalizeShareUrl(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let withScheme: String
        if trimmed.lowercased().hasPrefix("http://") {
            withScheme = "https://" + String(trimmed.dropFirst(7))
        } else if trimmed.lowercased().hasPrefix("https://") {
            withScheme = trimmed
        } else {
            withScheme = "https://www.lanzoui.com/\(trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
        }
        let noFrag = String(withScheme.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        return noFrag.hasSuffix("/") ? String(noFrag.dropLast()) : noFrag
    }

    // MARK: - 原生密码登录（accounts.woozooo.com）

    public func login(account: String, password: String) async throws -> CloudAccountCredentials {
        let name = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !password.isEmpty else {
            throw YunXError.invalidArgument("请输入蓝奏云账号和密码")
        }
        var jar = [String: [String: String]]()
        let headers: [String: String] = [
            "User-Agent": Self.webUserAgent,
            "Origin": "https://accounts.woozooo.com",
            "Referer": "https://accounts.woozooo.com/accounts.php?action=login&ref=pc.woozooo.com",
            "X-Requested-With": "XMLHttpRequest",
            "Accept": "application/json, text/javascript, */*; q=0.01"
        ]

        func cookieHeader(for host: String) -> String {
            var merged = [String: String]()
            if let dotIdx = host.firstIndex(of: ".") {
                let parent = String(host[dotIdx...])
                for (k, v) in jar[parent] ?? [:] { merged[k] = v }
            }
            for (k, v) in jar[host] ?? [:] { merged[k] = v }
            return PlatformHelpers.cookieString(from: merged)
        }

        func storeCookies(_ cookies: [HTTPCookie], defaultHost: String) {
            for c in cookies {
                let d = c.domain.isEmpty ? defaultHost : c.domain
                jar[d, default: [:]][c.name] = c.value
            }
        }

        func postLogin() async throws -> String {
            var reqHeaders = headers
            let ch = cookieHeader(for: "accounts.woozooo.com")
            if !ch.isEmpty { reqHeaders["Cookie"] = ch }
            let resp = try await httpClient.postForm(
                URL(string: Self.accountsUrl)!,
                headers: reqHeaders,
                fields: [
                    ("task", "uselogin"),
                    ("username", name),
                    ("password", password),
                    ("ref", "pc.woozooo.com")
                ]
            )
            storeCookies(resp.setCookies, defaultHost: "accounts.woozooo.com")
            return resp.text
        }

        var body = try await postLogin()
        for _ in 0..<4 {
            if !body.contains("arg1=") || body.contains("\"zt\"") { break }
            guard let arg1 = firstMatch(#"arg1\s*=\s*'([0-9A-Fa-f]{40})'"#, in: body),
                  let sc = LanzouSigning.acwScV2(arg1: arg1) else {
                break
            }
            jar["accounts.woozooo.com", default: [:]]["acw_sc__v2"] = sc
            body = try await postLogin()
        }

        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw YunXError.server(code: "LOGIN", message: "蓝奏云登录响应解析失败")
        }
        guard PlatformHelpers.jsonString(json["zt"]) == "1" else {
            let msg = PlatformHelpers.jsonString(json["msgs"]).nilIfEmpty ?? "蓝奏云账号或密码错误"
            throw YunXError.server(code: "LOGIN", message: msg)
        }
        let msgsUrlStr = PlatformHelpers.jsonString(json["msgs"])
        if let jumpUrl = URL(string: msgsUrlStr), !msgsUrlStr.isEmpty {
            let h = jumpUrl.host ?? "pc.woozooo.com"
            var jumpHeaders: [String: String] = ["User-Agent": Self.webUserAgent, "Referer": "https://accounts.woozooo.com/"]
            let ch = cookieHeader(for: h)
            if !ch.isEmpty { jumpHeaders["Cookie"] = ch }
            if let jResp = try? await httpClient.get(jumpUrl, headers: jumpHeaders) {
                storeCookies(jResp.setCookies, defaultHost: h)
            }
            var filesHeaders: [String: String] = ["User-Agent": Self.webUserAgent, "Referer": Self.mydiskUrl]
            let fc = cookieHeader(for: "pc.woozooo.com")
            if !fc.isEmpty { filesHeaders["Cookie"] = fc }
            if let fResp = try? await httpClient.get(URL(string: Self.mydiskFilesUrl)!, headers: filesHeaders) {
                storeCookies(fResp.setCookies, defaultHost: "pc.woozooo.com")
            }
        }

        var finalMap = [String: String]()
        for (_, m) in jar {
            for (k, v) in m where k != "acw_sc__v2" { finalMap[k] = v }
        }
        let cookieHeaderStr = PlatformHelpers.cookieString(from: finalMap)
        guard !cookieHeaderStr.isEmpty else {
            throw YunXError.server(code: "LOGIN", message: "蓝奏云未下发登录 Cookie")
        }
        let (uid, vei) = try await fetchLoginParams(cookie: cookieHeaderStr)
        return CloudAccountCredentials(
            cookie: cookieHeaderStr,
            account: name,
            password: password,
            uuid: vei,
            userId: uid
        )
    }

    // MARK: - 凭证验证与参数提取

    public func validateCredentials(_ creds: CloudAccountCredentials) async throws -> String {
        let cookie = creds.cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cookie.isEmpty else {
            throw YunXError.invalidArgument("蓝奏云 Cookie 为空")
        }
        _ = try await fetchLoginParams(cookie: cookie)
        let map = PlatformHelpers.cookieMap(from: cookie)
        return map["ylogin"]?.nilIfEmpty ?? creds.account.nilIfEmpty ?? "蓝奏云用户"
    }

    private func fetchLoginParams(cookie: String) async throws -> (uid: String, vei: String) {
        let resp = try await httpClient.get(
            URL(string: Self.mydiskFilesUrl)!,
            headers: [
                "Cookie": cookie,
                "User-Agent": Self.webUserAgent,
                "Referer": Self.mydiskUrl,
                "Origin": Self.origin
            ]
        )
        guard resp.isSuccessful else {
            throw YunXError.authExpired("蓝奏云登录态已失效，请重新登录")
        }
        let html = resp.text
        guard let uid = firstMatch(#"uid['"]?\s*[=:]\s*['"]?(\d{1,20})"#, in: html),
              let vei = firstMatch(#"vei['"]?\s*[=:]\s*['"]?([A-Za-z0-9_\-+/=]{1,256})"#, in: html),
              !uid.isEmpty, !vei.isEmpty else {
            throw YunXError.authExpired("蓝奏云个人盘页未提取到 uid/vei，请重新登录")
        }
        return (uid, vei)
    }

    private func requireSessionParams(account: CloudAccountRecord) async throws -> (cookie: String, uid: String, vei: String) {
        let cookie = account.credentials.cookie
        if !account.credentials.userId.isEmpty && !account.credentials.uuid.isEmpty {
            return (cookie, account.credentials.userId, account.credentials.uuid)
        }
        let (uid, vei) = try await fetchLoginParams(cookie: cookie)
        var updated = account.credentials
        updated.userId = uid
        updated.uuid = vei
        _ = try? accountStore.saveCloudAccount(
            platform: .lanzou,
            credentials: updated,
            nickname: account.metadata.nickname,
            accountLabel: account.metadata.accountLabel,
            explicitId: account.id
        )
        return (cookie, uid, vei)
    }

    // MARK: - 分享浏览与下载（全匿名）

    private struct FolderPageContext {
        let origin: String
        let shareUrl: String
        let lx: String
        let fid: String
        let t: String
        let k: String
    }

    public func createShareSession(shareId: String, passcode: String, account: CloudAccountRecord?) async throws -> ShareSession {
        let normalized = Self.normalizeShareUrl(shareId)
        let (finalUrl, html) = try await fetchPageFollowingLanzou(urlStr: normalized)
        guard let uri = URL(string: finalUrl), let scheme = uri.scheme, let host = uri.host else {
            throw YunXError.invalidArgument("蓝奏云分享链接无效")
        }
        let origin = "\(scheme)://\(host)"
        let title = extractTitle(from: html)
        let isFolder = html.contains("filemoreajax") || html.contains("class=\"filemore\"") || html.contains("file_more")
        let needsPwd = html.contains("请输入密码") || html.contains("id=\"pwbox\"") || html.contains("input_password") || html.contains("密码不正确") || html.contains("function down_p(")

        var extras: [String: String] = [
            "shareUrl": normalized,
            "finalUrl": finalUrl,
            "baseUrl": origin,
            "isFolder": isFolder ? "1" : "0",
            "needsPwd": needsPwd ? "1" : "0",
            "html": html
        ]
        if isFolder {
            let lx = jsVar(in: html, name: "lx") ?? ""
            let fid = jsVar(in: html, name: "fid") ?? String(uri.path.split(separator: "/").last ?? "")
            let t = jsVar(in: html, name: "t") ?? ""
            let k = jsVar(in: html, name: "k") ?? ""
            extras["lx"] = lx
            extras["fid"] = fid
            extras["t"] = t
            extras["k"] = k
        } else {
            let fid = firstMatch(#"(?:ajaxm|ajaxfile)\.php\?file=(\d+)"#, in: html)
                ?? firstMatch(#"name=['"]file['"]\s+value=['"](\d+)['"]"#, in: html)
                ?? firstMatch(#"file=(\d+)"#, in: html)
                ?? ""
            extras["fileId"] = fid
            let sizeMatch = regexGroups(#"(?:文件大小|大小)\s*[:：]\s*([\d.]+)\s*([KMGT]?)(?:i?B)?"#, in: html, caseInsensitive: true)
            let displaySize = sizeMatch.map { parseDisplaySize("\($0[1]) \($0[2])") } ?? 0
            extras["displaySize"] = String(displaySize)
        }
        return ShareSession(
            platform: .lanzou,
            shareId: normalized,
            stoken: origin,
            title: title.isEmpty ? "蓝奏云分享" : title,
            passcode: passcode,
            isGuest: true,
            extras: extras
        )
    }

    public func listShareFiles(session: ShareSession, dirId: String, account: CloudAccountRecord?) async throws -> [ShareFile] {
        let isFolder = session.extras["isFolder"] == "1"
        if !isFolder {
            let cleanId = URL(string: session.shareId)?.lastPathComponent ?? session.shareId
            let size = Int64(session.extras["displaySize"] ?? "") ?? 0
            return [
                ShareFile(
                    fid: cleanId.isEmpty ? session.shareId : cleanId,
                    fname: session.title,
                    fsize: size,
                    isdir: false
                )
            ]
        }

        let lx = session.extras["lx"] ?? ""
        let fid = session.extras["fid"] ?? ""
        let t = session.extras["t"] ?? ""
        let k = session.extras["k"] ?? ""
        guard !lx.isEmpty, !fid.isEmpty, !t.isEmpty, !k.isEmpty else {
            throw YunXError.server(code: "PARSE", message: "蓝奏云文件夹参数不完整")
        }
        let baseUrl = session.extras["baseUrl"] ?? session.stoken
        let shareUrl = session.extras["shareUrl"] ?? session.shareId

        var all = [ShareFile]()
        var seen = Set<String>()
        var pg = 1
        var retries = 0
        while pg <= 500 {
            if pg > 1 || retries > 0 {
                let ns: UInt64 = retries > 0 ? UInt64(600 * (retries + 1)) * 1_000_000 : 250_000_000
                try await Task.sleep(nanoseconds: ns)
            }
            let json: [String: Any]
            do {
                json = try await anonFormPost(
                    url: URL(string: "\(baseUrl)/filemoreajax.php")!,
                    fields: [
                        ("lx", lx), ("fid", fid), ("t", t), ("k", k),
                        ("pwd", session.passcode), ("pg", String(pg))
                    ],
                    referer: shareUrl,
                    origin: baseUrl
                )
            } catch {
                retries += 1
                if retries > 2 { throw YunXError.server(code: "429", message: "蓝奏云目录请求过于频繁，请稍后重试") }
                continue
            }

            let zt = PlatformHelpers.jsonInt(json["zt"])
            if zt == 4 {
                retries += 1
                if retries > 2 { throw YunXError.server(code: "4", message: "蓝奏云目录请求过于频繁 (zt=4)") }
                continue
            }
            retries = 0
            if zt == 2 { return all }
            if zt == 3 { throw YunXError.wrongPasscode("蓝奏云分享提取码错误 (zt=3)") }
            guard zt == 1 else {
                throw YunXError.server(code: String(zt), message: "蓝奏云文件夹列表解析失败 (zt=\(zt))")
            }
            guard let arr = json["text"] as? [[String: Any]], !arr.isEmpty else { break }
            var added = 0
            for item in arr {
                let reference = PlatformHelpers.jsonString(item["id"])
                guard !reference.isEmpty else { continue }
                let id = String(reference.split(separator: "?", maxSplits: 1).first ?? "")
                guard !id.isEmpty, seen.insert(id).inserted else { continue }
                let name = PlatformHelpers.jsonString(item["name_all"]).nilIfEmpty ?? PlatformHelpers.jsonString(item["name"])
                let tokenUrl = reference.contains("?") ? "\(baseUrl)/\(reference)" : ""
                all.append(ShareFile(
                    fid: id,
                    fname: name,
                    fsize: parseDisplaySize(PlatformHelpers.jsonString(item["size"])),
                    isdir: false,
                    pdirFid: "",
                    fidToken: tokenUrl,
                    modifyTime: PlatformHelpers.jsonString(item["time"])
                ))
                added += 1
            }
            if added == 0 { break }
            pg += 1
        }
        return all
    }

    public func getShareDownloadLink(
        session: ShareSession,
        file: ShareFile,
        account: CloudAccountRecord?,
        preferNoSave: Bool
    ) async throws -> DownloadLink {
        let baseOrigin = session.extras["baseUrl"] ?? session.stoken
        let memberUrl = file.fidToken.nilIfEmpty
        var referer = memberUrl ?? (session.extras["shareUrl"] ?? session.shareId)
        var html: String
        if let memberUrl {
            let (finalMemUrl, memHtml) = try await fetchPageFollowingLanzou(urlStr: memberUrl)
            referer = finalMemUrl
            html = memHtml
        } else {
            html = session.extras["html"] ?? ""
        }

        // 同源 iframe
        if let iframeRel = firstMatch(#"<iframe[^>]+src=['"]([^'"]+)['"]"#, in: html) {
            let iframeUrlStr = absolutize(base: baseOrigin, target: iframeRel)
            if let iframeURL = URL(string: iframeUrlStr),
               let refURL = URL(string: referer),
               let ih = iframeURL.host, let rh = refURL.host,
               ih.caseInsensitiveCompare(rh) == .orderedSame {
                html = try await fetchPageText(url: iframeURL, referer: referer)
                referer = iframeUrlStr
            } else if let iframeURL = URL(string: iframeUrlStr), iframeURL.host != nil {
                throw YunXError.server(code: "IFRAME", message: "蓝奏云下载页面跳转异常")
            }
        }

        let fileId = (memberUrl == nil ? session.extras["fileId"]?.nilIfEmpty : nil)
            ?? firstMatch(#"(?:ajaxm|ajaxfile)\.php\?file=(\d+)"#, in: html)
            ?? firstMatch(#"file=(\d+)"#, in: html)
        guard let fileId, !fileId.isEmpty else {
            throw YunXError.server(code: "PARSE", message: "蓝奏云未定位到文件 fileId")
        }

        let passwordRequired = session.extras["needsPwd"] == "1" || html.contains("function down_p(")
        if passwordRequired && session.passcode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw YunXError.passcodeRequired("该蓝奏云分享需要提取码")
        }
        let withPwd = passwordRequired && !session.passcode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let ajaxUrlStr = resolveAjaxUrl(html: html, origin: baseOrigin, fileId: fileId, withPwd: withPwd)

        let dataObjs = extractDataObjects(from: html)
        let downData = dataObjs.last { $0["action"] == "downprocess" && !($0["sign"] ?? "").isEmpty }
        guard let sign = (downData?["sign"]?.nilIfEmpty)
            ?? jsVar(in: html, name: "wp_sign")
            ?? jsVar(in: html, name: "sign")
            ?? inputValue(in: html, name: "sign"), !sign.isEmpty else {
            throw YunXError.server(code: "PARAMS", message: "蓝奏云缺少下载签名参数 sign")
        }

        var fields: [(String, String)] = [
            ("action", "downprocess"),
            ("sign", sign)
        ]
        if withPwd {
            fields.append(("p", session.passcode))
            fields.append(("kd", "1"))
        } else {
            let ajaxData = jsVar(in: html, name: "ajaxdata") ?? downData?["signs"] ?? ""
            let key = downData?["websignkey"]?.nilIfEmpty
                ?? ajaxData.nilIfEmpty
                ?? jsVar(in: html, name: "websignkey")
                ?? inputValue(in: html, name: "websignkey")
                ?? ""
            guard !key.isEmpty else {
                throw YunXError.server(code: "PARAMS", message: "蓝奏云缺少无密码下载参数 key")
            }
            if !ajaxData.isEmpty { fields.append(("signs", ajaxData)) }
            fields.append(("websignkey", key))
            fields.append(("websign", downData?["websign"] ?? jsVar(in: html, name: "websign") ?? ""))
            fields.append(("kd", "1"))
            fields.append(("ves", "1"))
        }

        let ajaxJson = try await anonFormPost(url: URL(string: ajaxUrlStr)!, fields: fields, referer: referer, origin: baseOrigin)
        try validateAjax(ajaxJson)
        let dom = PlatformHelpers.jsonString(ajaxJson["dom"])
        let rel = PlatformHelpers.jsonString(ajaxJson["url"])
        guard !dom.isEmpty, !rel.isEmpty, !rel.hasPrefix("/"), !rel.contains("://"),
              let domURL = URL(string: dom), let domScheme = domURL.scheme, let domHost = domURL.host else {
            throw YunXError.server(code: "LINK", message: "蓝奏云解析返回地址异常")
        }
        let jumpUrl = "\(domScheme)://\(domHost)/file/\(rel)"
        let (finalUrl, probedSize) = try await probeAndVerify(jump: jumpUrl, shareOrigin: baseOrigin)
        let name = file.fname.isEmpty ? PlatformHelpers.jsonString(ajaxJson["inf"]) : file.fname
        return DownloadLink(
            fid: file.fid,
            filename: name.isEmpty ? file.fid : name,
            downloadUrl: finalUrl,
            size: probedSize > 0 ? probedSize : file.fsize,
            headers: ["User-Agent": Self.webUserAgent]
        )
    }

    public func saveFromShare(session: ShareSession, files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        throw YunXError.unsupported("蓝奏云网页端不支持直接转存他人分享到个人网盘")
    }

    // MARK: - 个人网盘管理

    public func listPersonalFiles(dirId: String, account: CloudAccountRecord) async throws -> [ShareFile] {
        let (cookie, uid, vei) = try await requireSessionParams(account: account)
        let targetDir = dirId.isEmpty ? "-1" : Self.stripPrefix(dirId)
        var result = [ShareFile]()

        let folderJson = try await doupload(
            cookie: cookie, uid: uid, vei: vei,
            fields: [("task", "47"), ("folder_id", targetDir)],
            allowEnd: true
        )
        if let folderArr = folderJson["text"] as? [[String: Any]] {
            for item in folderArr {
                let fid = PlatformHelpers.jsonString(item["fol_id"]).nilIfEmpty ?? PlatformHelpers.jsonString(item["id"])
                guard !fid.isEmpty else { continue }
                let name = PlatformHelpers.jsonString(item["name"]).nilIfEmpty ?? PlatformHelpers.jsonString(item["name_all"])
                result.append(ShareFile(
                    fid: "d:\(fid)",
                    fname: name,
                    fsize: 0,
                    isdir: true,
                    pdirFid: dirId.isEmpty ? "-1" : dirId,
                    modifyTime: PlatformHelpers.jsonString(item["time"])
                ))
            }
        }

        var seen = Set<String>()
        for pg in 1...500 {
            let fileJson = try await doupload(
                cookie: cookie, uid: uid, vei: vei,
                fields: [("task", "5"), ("folder_id", targetDir), ("pg", String(pg))],
                allowEnd: true
            )
            guard let arr = fileJson["text"] as? [[String: Any]], !arr.isEmpty else { break }
            var added = 0
            for item in arr {
                let fid = PlatformHelpers.jsonString(item["id"])
                guard !fid.isEmpty, seen.insert(fid).inserted else { continue }
                let name = PlatformHelpers.jsonString(item["name_all"]).nilIfEmpty ?? PlatformHelpers.jsonString(item["name"])
                result.append(ShareFile(
                    fid: "f:\(fid)",
                    fname: name,
                    fsize: parseDisplaySize(PlatformHelpers.jsonString(item["size"])),
                    isdir: false,
                    pdirFid: dirId.isEmpty ? "-1" : dirId,
                    modifyTime: PlatformHelpers.jsonString(item["time"])
                ))
                added += 1
            }
            if added == 0 { break }
        }
        return result
    }

    public func getPersonalDownloadLink(file: ShareFile, account: CloudAccountRecord) async throws -> DownloadLink {
        let info = try await createShare(
            request: CloudShareCreateRequest(files: [file], title: file.fname, passcode: "", expiredType: ShareExpire.unknown),
            account: account
        )
        let session = try await createShareSession(shareId: info.shareUrl, passcode: info.passcode, account: nil)
        let resolvedFile = ShareFile(fid: session.shareId, fname: file.fname, fsize: file.fsize, isdir: false)
        return try await getShareDownloadLink(session: session, file: resolvedFile, account: nil, preferNoSave: false)
    }

    public func getQuota(account: CloudAccountRecord) async throws -> QuotaInfo {
        throw YunXError.unsupported("蓝奏云不提供网盘容量配额接口")
    }

    public func createFolder(name: String, parentId: String, account: CloudAccountRecord) async throws -> String {
        let (cookie, uid, vei) = try await requireSessionParams(account: account)
        let cleanParent = parentId.isEmpty ? "-1" : Self.stripPrefix(parentId)
        let json = try await doupload(
            cookie: cookie, uid: uid, vei: vei,
            fields: [
                ("task", "2"),
                ("parent_id", cleanParent),
                ("folder_name", name),
                ("folder_description", "")
            ]
        )
        let newId = PlatformHelpers.jsonString(json["text"])
        guard !newId.isEmpty, newId.allSatisfy(\.isNumber) else {
            throw YunXError.server(code: "MKDIR", message: "蓝奏云新建文件夹未返回数字 ID")
        }
        return "d:\(newId)"
    }

    public func rename(file: ShareFile, newName: String, account: CloudAccountRecord) async throws {
        let (cookie, uid, vei) = try await requireSessionParams(account: account)
        let rawId = Self.stripPrefix(file.fid)
        if file.isdir {
            _ = try await doupload(
                cookie: cookie, uid: uid, vei: vei,
                fields: [("task", "4"), ("folder_id", rawId), ("folder_name", newName), ("folder_description", "")]
            )
        } else {
            _ = try await doupload(
                cookie: cookie, uid: uid, vei: vei,
                fields: [("task", "46"), ("file_id", rawId), ("file_name", newName), ("type", "2")]
            )
        }
    }

    public func move(files: [ShareFile], targetDirId: String, account: CloudAccountRecord) async throws {
        if files.contains(where: \.isdir) {
            throw YunXError.unsupported("蓝奏云不支持移动文件夹")
        }
        let (cookie, uid, vei) = try await requireSessionParams(account: account)
        let dest = targetDirId.isEmpty ? "-1" : Self.stripPrefix(targetDirId)
        for f in files {
            _ = try await doupload(
                cookie: cookie, uid: uid, vei: vei,
                fields: [("task", "20"), ("folder_id", dest), ("file_id", Self.stripPrefix(f.fid))]
            )
        }
    }

    public func delete(files: [ShareFile], account: CloudAccountRecord) async throws {
        guard !files.isEmpty else { return }
        let (cookie, uid, vei) = try await requireSessionParams(account: account)
        for f in files {
            let rawId = Self.stripPrefix(f.fid)
            if f.isdir {
                _ = try await doupload(cookie: cookie, uid: uid, vei: vei, fields: [("task", "3"), ("folder_id", rawId)])
            } else {
                _ = try await doupload(cookie: cookie, uid: uid, vei: vei, fields: [("task", "6"), ("file_id", rawId)])
            }
        }
    }

    public func createShare(request: CloudShareCreateRequest, account: CloudAccountRecord) async throws -> ShareInfo {
        guard let first = request.files.first else {
            throw YunXError.invalidArgument("请选择要分享的文件或文件夹")
        }
        guard request.files.count == 1 else {
            throw YunXError.unsupported("蓝奏云仅支持单文件或单目录分享")
        }
        let (cookie, uid, vei) = try await requireSessionParams(account: account)
        let rawId = Self.stripPrefix(first.fid)
        let json: [String: Any]
        let pathField: String
        if first.isdir {
            json = try await doupload(cookie: cookie, uid: uid, vei: vei, fields: [("task", "18"), ("file_id", rawId)])
            pathField = "new_url"
        } else {
            json = try await doupload(cookie: cookie, uid: uid, vei: vei, fields: [("task", "22"), ("file_id", rawId)])
            pathField = "f_id"
        }
        guard let info = json["info"] as? [String: Any] else {
            throw YunXError.server(code: "SHARE", message: "蓝奏云创建分享未返回 info")
        }
        let rawPath = PlatformHelpers.jsonString(info[pathField])
        let domain = PlatformHelpers.jsonString(info["is_newd"])
        let pwd = PlatformHelpers.jsonString(info["pwd"])
        let baseDomain: String
        if domain.isEmpty {
            baseDomain = "https://pan.lanzoui.com"
        } else if domain.contains("://") {
            baseDomain = domain
        } else {
            baseDomain = "https://\(domain)"
        }
        let shareUrl: String
        if rawPath.contains("://") {
            shareUrl = rawPath
        } else if let originUrl = URL(string: baseDomain), let sc = originUrl.scheme, let host = originUrl.host {
            shareUrl = "\(sc)://\(host)/\(rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
        } else {
            shareUrl = "\(baseDomain)/\(rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
        }
        let warning = request.files.count > 1 ? "蓝奏云一次仅支持单个文件或目录分享，已为您生成第一项的分享链接" : nil
        return ShareInfo(
            shareUrl: shareUrl,
            passcode: pwd,
            pwdId: rawPath,
            title: first.fname.isEmpty ? "蓝奏云分享" : first.fname,
            expiredType: ShareExpire.unknown,
            warning: warning
        )
    }

    public func upload(file: UploadSource, io: UploadIo, parentId: String, account: CloudAccountRecord) async throws {
        let (cookie, uid, vei) = try await requireSessionParams(account: account)
        let cleanParent = parentId.isEmpty ? "-1" : Self.stripPrefix(parentId)
        io.progress(.preparing)
        let resp = try await io.sendMultipart(
            url: "\(Self.html5upUrl)?uid=\(uid)&vei=\(vei)",
            headers: [
                "Cookie": cookie,
                "User-Agent": Self.webUserAgent,
                "Referer": Self.mydiskUrl,
                "Origin": Self.origin
            ],
            fields: [
                ("task", "1"),
                ("vie", "2"),
                ("ve", "2"),
                ("id", "WU_FILE_0"),
                ("name", file.name),
                ("folder_id_bb_n", cleanParent)
            ],
            fieldName: "upload_file",
            fileName: file.name,
            start: 0,
            end: file.size,
            retries: 0
        )
        if resp.code == 401 || resp.code == 403 {
            throw YunXError.authExpired("蓝奏云登录已失效")
        }
        guard resp.isSuccessful else {
            throw YunXError.server(code: "HTTP_\(resp.code)", message: "蓝奏云上传失败 (HTTP \(resp.code))")
        }
        io.progress(.finishing, sent: file.size)
        guard let json = resp.jsonObject() else {
            throw YunXError.server(code: "UPLOAD", message: "蓝奏云上传响应无效")
        }
        let zt = PlatformHelpers.jsonInt(json["zt"], default: -1)
        guard zt == 1 else {
            if zt == 9 { throw YunXError.authExpired("蓝奏云登录已过期 (zt=9)") }
            if zt == 4 { throw YunXError.server(code: "4", message: "蓝奏云上传请求过于频繁 (zt=4)") }
            throw YunXError.server(code: String(zt), message: "蓝奏云上传失败 (zt=\(zt))")
        }
    }

    public func downloadHeaders(link: DownloadLink, account: CloudAccountRecord?) -> [String: String] {
        ["User-Agent": Self.webUserAgent]
    }

    // MARK: - 内部请求与混淆逆向助手

    private func doupload(
        cookie: String,
        uid: String,
        vei: String,
        fields: [(String, String)],
        allowEnd: Bool = false
    ) async throws -> [String: Any] {
        let resp = try await httpClient.postForm(
            URL(string: "\(Self.douploadUrl)?uid=\(uid)&vei=\(vei)")!,
            headers: [
                "Cookie": cookie,
                "User-Agent": Self.webUserAgent,
                "Referer": Self.mydiskUrl,
                "Origin": Self.origin,
                "X-Requested-With": "XMLHttpRequest"
            ],
            fields: fields
        )
        if resp.statusCode == 401 || resp.statusCode == 403 {
            throw YunXError.authExpired("蓝奏云登录态已过期")
        }
        let json = try resp.jsonObject()
        let zt = PlatformHelpers.jsonInt(json["zt"], default: -1)
        if zt == 1 || (zt == 2 && allowEnd) {
            return json
        }
        if zt == 9 { throw YunXError.authExpired("蓝奏云登录态已过期 (zt=9)") }
        if zt == 4 { throw YunXError.server(code: "4", message: "蓝奏云操作过于频繁 (zt=4)") }
        throw YunXError.server(code: String(zt), message: "蓝奏云接口返回错误 (zt=\(zt))")
    }

    private func fetchPageFollowingLanzou(urlStr: String) async throws -> (finalUrl: String, html: String) {
        var current = urlStr
        var challenged = Set<String>()
        for _ in 0..<8 {
            guard let url = URL(string: current), let host = url.host else {
                throw YunXError.invalidArgument("蓝奏云分享链接无效")
            }
            var headers: [String: String] = ["User-Agent": Self.webUserAgent, "Referer": current]
            let ch = cookieHeaderForHost(host)
            if !ch.isEmpty { headers["Cookie"] = ch }
            let resp = try await httpClient.get(url, headers: headers, allowRedirects: false)
            let loc = resp.header("Location")
            if (300...399).contains(resp.statusCode), !loc.isEmpty {
                let next = absolutize(base: current, target: loc)
                guard let nextHost = URL(string: next)?.host, Self.isLanzouHost(nextHost) else {
                    throw YunXError.invalidArgument("蓝奏云重定向至非官方域名")
                }
                current = next
                continue
            }
            let body = resp.text
            if let arg1 = firstMatch(#"\barg1\s*=\s*'([0-9A-Fa-f]{40})'"#, in: body),
               let sc = LanzouSigning.acwScV2(arg1: arg1) {
                guard challenged.insert(host).inserted else {
                    throw YunXError.server(code: "WAF", message: "蓝奏云人机验证未通过")
                }
                setHostCookie(host: host, name: "acw_sc__v2", value: sc)
                continue
            }
            if body.contains("文件已取消") || body.contains("不存在") {
                throw YunXError.server(code: "NOT_FOUND", message: "蓝奏云文件已取消分享或不存在")
            }
            if body.contains("请求过于频繁") || body.contains("稍后再试") {
                throw YunXError.server(code: "RATE", message: "蓝奏云请求过于频繁，请稍后重试")
            }
            return (current, body)
        }
        throw YunXError.server(code: "REDIRECT", message: "蓝奏云页面跳转次数过多")
    }

    private func fetchPageText(url: URL, referer: String) async throws -> String {
        var headers: [String: String] = ["User-Agent": Self.webUserAgent, "Referer": referer]
        if let h = url.host {
            let ch = cookieHeaderForHost(h)
            if !ch.isEmpty { headers["Cookie"] = ch }
        }
        let resp = try await httpClient.get(url, headers: headers)
        guard resp.isSuccessful else {
            throw YunXError.server(code: "HTTP_\(resp.statusCode)", message: "获取蓝奏云下载页失败")
        }
        return resp.text
    }

    private func anonFormPost(url: URL, fields: [(String, String)], referer: String, origin: String) async throws -> [String: Any] {
        var headers: [String: String] = [
            "User-Agent": Self.webUserAgent,
            "Referer": referer,
            "Origin": origin,
            "X-Requested-With": "XMLHttpRequest"
        ]
        if let h = url.host {
            let ch = cookieHeaderForHost(h)
            if !ch.isEmpty { headers["Cookie"] = ch }
        }
        let resp = try await httpClient.postForm(url, headers: headers, fields: fields)
        if resp.statusCode == 429 {
            throw YunXError.server(code: "429", message: "蓝奏云请求过于频繁")
        }
        return try resp.jsonObject()
    }

    private func probeAndVerify(jump: String, shareOrigin: String) async throws -> (finalUrl: String, size: Int64) {
        var urlStr = jump
        if let jHost = URL(string: jump)?.host {
            setHostCookie(host: jHost, name: "down_ip", value: "1")
        }
        var confirmedHosts = Set<String>()
        var challenges = Set<String>()
        var visited = Set<String>()

        for _ in 0..<8 {
            guard let url = URL(string: urlStr), let host = url.host, let scheme = url.scheme else {
                throw YunXError.server(code: "URL", message: "蓝奏云下载节点地址无效")
            }
            guard visited.insert(urlStr).inserted else {
                throw YunXError.server(code: "LOOP", message: "蓝奏云下载跳转死循环")
            }
            let ch = mergedCookieForHost(host, extra: "down_ip=1")
            var reqHeaders: [String: String] = [
                "User-Agent": Self.webUserAgent,
                "Referer": "\(shareOrigin)/"
            ]
            if !ch.isEmpty { reqHeaders["Cookie"] = ch }

            let headResp = try await httpClient.head(url, headers: reqHeaders, allowRedirects: false)
            if (300...399).contains(headResp.statusCode) {
                let loc = headResp.header("Location")
                guard !loc.isEmpty else {
                    throw YunXError.server(code: "REDIRECT", message: "蓝奏云 302 缺少 Location")
                }
                urlStr = absolutize(base: "\(scheme)://\(host)", target: loc)
                continue
            }
            if headResp.statusCode == 200 || headResp.statusCode == 206 {
                let ct = headResp.header("Content-Type")
                if ct.lowercased().contains("text/html") {
                    let body = try await fetchPageText(url: url, referer: shareOrigin)
                    if let arg1 = firstMatch(#"\barg1\s*=\s*'([0-9A-Fa-f]{40})'"#, in: body),
                       let sc = LanzouSigning.acwScV2(arg1: arg1) {
                        guard challenges.insert(host).inserted else {
                            throw YunXError.server(code: "WAF", message: "蓝奏云节点人机验证失败")
                        }
                        setHostCookie(host: host, name: "acw_sc__v2", value: sc)
                        visited.remove(urlStr)
                        continue
                    }
                    if body.contains("验证并下载"), confirmedHosts.insert(host).inserted {
                        if let verifiedUrl = try await submitVerify(nodeUrl: urlStr, html: body) {
                            urlStr = verifiedUrl
                            continue
                        }
                    }
                    throw YunXError.server(code: "VERIFY", message: "蓝奏云下载节点返回验证页面，无法提取直链")
                }
                var size = parseSizeHeader(headResp)
                if size <= 0 {
                    size = await rangeProbeSize(url: url, shareOrigin: shareOrigin)
                }
                return (urlStr, size)
            }
            if headResp.statusCode == 403 || headResp.statusCode == 404 || headResp.statusCode == 410 {
                throw YunXError.server(code: "HTTP_\(headResp.statusCode)", message: "蓝奏云直链已过期或不可用")
            }
            if headResp.statusCode == 429 {
                throw YunXError.server(code: "429", message: "蓝奏云节点请求过于频繁")
            }
            let fallbackSize = await rangeProbeSize(url: url, shareOrigin: shareOrigin)
            return (urlStr, fallbackSize)
        }
        throw YunXError.server(code: "URL", message: "蓝奏云下载解析超过最大跳转次数")
    }

    private func submitVerify(nodeUrl: String, html: String) async throws -> String? {
        guard let uri = URL(string: nodeUrl), let scheme = uri.scheme, let host = uri.host else { return nil }
        let blocks = extractDataObjects(from: html)
        let matchBlock = blocks.first { $0["file"] != nil }
        let fileParam = matchBlock?["file"] ?? firstMatch(#"name=['"]file['"][^>]*value=['"]([^'"]+)['"]"#, in: html)
        let signParam = matchBlock?["sign"] ?? jsVar(in: html, name: "sign") ?? inputValue(in: html, name: "sign")
        guard let fileVal = fileParam, !fileVal.isEmpty, let signVal = signParam, !signVal.isEmpty else {
            return nil
        }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let ajaxUrl = URL(string: "\(scheme)://\(host)/ajax.php")!
        let json = try await anonFormPost(
            url: ajaxUrl,
            fields: [("file", fileVal), ("el", "2"), ("sign", signVal)],
            referer: nodeUrl,
            origin: "\(scheme)://\(host)"
        )
        let zt = PlatformHelpers.jsonInt(json["zt"])
        let rel = PlatformHelpers.jsonString(json["url"])
        guard zt == 1, !rel.isEmpty, rel != "?SignError" else {
            return nil
        }
        return absolutize(base: "\(scheme)://\(host)", target: rel)
    }

    private func rangeProbeSize(url: URL, shareOrigin: String) async -> Int64 {
        var reqHeaders: [String: String] = [
            "User-Agent": Self.webUserAgent,
            "Referer": "\(shareOrigin)/",
            "Range": "bytes=0-0"
        ]
        if let h = url.host {
            let c = mergedCookieForHost(h, extra: "down_ip=1")
            if !c.isEmpty { reqHeaders["Cookie"] = c }
        }
        guard let resp = try? await httpClient.get(url, headers: reqHeaders) else { return 0 }
        return parseSizeHeader(resp)
    }

    private func parseSizeHeader(_ resp: HTTPResponse) -> Int64 {
        let cr = resp.header("Content-Range")
        if !cr.isEmpty,
           let last = cr.split(separator: "/").last,
           let total = Int64(last.trimmingCharacters(in: .whitespaces)) {
            return total
        }
        let cl = resp.header("Content-Length")
        if resp.statusCode == 200,
           !cl.isEmpty,
           let len = Int64(cl.trimmingCharacters(in: .whitespaces)) {
            return len
        }
        return 0
    }

    private func validateAjax(_ json: [String: Any]) throws {
        if PlatformHelpers.jsonInt(json["zt"]) == 1 { return }
        let inf = PlatformHelpers.jsonString(json["inf"])
        if inf.contains("密码") || inf.contains("提取码") {
            throw YunXError.wrongPasscode("蓝奏云提取码错误")
        }
        if inf.contains("不存在") || inf.contains("取消") || inf.contains("过期") || inf.contains("删除") {
            throw YunXError.server(code: "CANCELLED", message: "蓝奏云分享已取消或过期")
        }
        if inf.contains("频繁") || inf.contains("次数") || inf.contains("稍后") {
            throw YunXError.server(code: "RATE", message: "蓝奏云请求过于频繁")
        }
        throw YunXError.server(code: "AJAX", message: inf.isEmpty ? "蓝奏云下载解析失败" : inf)
    }

    private func resolveAjaxUrl(html: String, origin: String, fileId: String, withPwd: Bool) -> String {
        if let scriptUrl = firstMatch(#"['"]?url['"]?\s*:\s*['"]((?:\./)?[^'"]*ajax(?:m|file)\.php\?file=\d+[^'"]*)['"]"#, in: html), !scriptUrl.isEmpty {
            return absolutize(base: origin, target: scriptUrl)
        }
        if let d1 = jsVar(in: html, name: "domain1"), d1.contains("/ajax") { return d1 }
        if let d2 = jsVar(in: html, name: "domain2"), d2.contains("/ajax") { return d2 }
        if let abs = firstMatch(#"(https?://[^'"\s]+/(?:ajaxm|ajaxfile)\.php\?file=\d+)"#, in: html) { return abs }
        return withPwd ? "\(origin)/ajaxfile.php?file=\(fileId)" : "\(origin)/ajaxm.php?file=\(fileId)"
    }

    private func extractTitle(from html: String) -> String {
        if let t = firstMatch(#"<title>([^<]*)</title>"#, in: html) {
            let clean = t.replacingOccurrences(of: " - 蓝奏云", with: "").replacingOccurrences(of: "蓝奏云", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !clean.contains("密码") { return clean }
        }
        if let span = firstMatch(#"class=['"]n['"]>([^<]+)<"#, in: html), !span.isEmpty { return span.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let jsName = firstMatch(#"var\s+filename\s*=\s*['"]([^'"]+)['"]"#, in: html), !jsName.isEmpty { return jsName }
        return ""
    }

    // 页面可能先声明空占位、重复赋值。限定完整变量名，避免把 postsign 当成 sign。
    func jsVar(in html: String, name: String) -> String? {
        let key = NSRegularExpression.escapedPattern(for: name)
        let regex = RegexHelp.compile(#"(?<![A-Za-z0-9_$])\#(key)\s*=\s*(['"])([^'"]+)\1"#)
        return RegexHelp.allMatches(regex, in: html).last?[2]
    }

    private func inputValue(in html: String, name: String) -> String? {
        firstMatch(#"<input[^>]*name=['"]\#(name)['"][^>]*value=['"]([^'"]*)['"]"#, in: html)
            ?? firstMatch(#"<input[^>]*value=['"]([^'"]*)['"][^>]*name=['"]\#(name)['"]"#, in: html)
    }

    private func extractDataObjects(from html: String) -> [[String: String]] {
        guard let blockRegex = try? NSRegularExpression(pattern: #"\bdata\s*:\s*\{([^{}]*)\}"#, options: [.dotMatchesLineSeparators]) else {
            return []
        }
        let nsHtml = html as NSString
        let matches = blockRegex.matches(in: html, range: NSRange(location: 0, length: nsHtml.length))
        guard let propRegex = try? NSRegularExpression(pattern: #"(?:['"]([A-Za-z_]\w*)['"]|([A-Za-z_]\w*))\s*:\s*('(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|[A-Za-z_$][\w$]*|\d+)"#) else {
            return []
        }
        return matches.map { m in
            let body = nsHtml.substring(with: m.range(at: 1))
            let nsBody = body as NSString
            var dict = [String: String]()
            for pm in propRegex.matches(in: body, range: NSRange(location: 0, length: nsBody.length)) {
                let k1 = pm.range(at: 1).location != NSNotFound ? nsBody.substring(with: pm.range(at: 1)) : ""
                let k2 = pm.range(at: 2).location != NSNotFound ? nsBody.substring(with: pm.range(at: 2)) : ""
                let key = k1.isEmpty ? k2 : k1
                let raw = nsBody.substring(with: pm.range(at: 3))
                if (raw.hasPrefix("'") && raw.hasSuffix("'")) || (raw.hasPrefix("\"") && raw.hasSuffix("\"")) {
                    dict[key] = String(raw.dropFirst().dropLast())
                } else if raw.allSatisfy(\.isNumber) {
                    dict[key] = raw
                } else if let resolvedVar = jsVar(in: html, name: raw) {
                    dict[key] = resolvedVar
                }
            }
            return dict
        }
    }

    private func absolutize(base: String, target: String) -> String {
        guard let baseURL = URL(string: base) else { return target }
        return URL(string: target, relativeTo: baseURL)?.absoluteString ?? target
    }

    private func parseDisplaySize(_ text: String) -> Int64 {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let groups = regexGroups(#"([\d.]+)\s*([KMGT]?)"#, in: trimmed, caseInsensitive: true),
              let num = Double(groups[1]) else {
            return 0
        }
        let unit = groups[2].uppercased()
        let mul: Double
        switch unit {
        case "K": mul = 1024
        case "M": mul = 1024 * 1024
        case "G": mul = 1024 * 1024 * 1024
        case "T": mul = 1024 * 1024 * 1024 * 1024
        default: mul = 1
        }
        return Int64(num * mul)
    }

    private func setHostCookie(host: String, name: String, value: String) {
        hostCookies.withLock { $0[host.lowercased(), default: [:]][name] = value }
    }

    private func cookieHeaderForHost(_ host: String) -> String {
        hostCookies.withLock { map in
            guard let m = map[host.lowercased()], !m.isEmpty else { return "" }
            return PlatformHelpers.cookieString(from: m)
        }
    }

    private func mergedCookieForHost(_ host: String, extra: String) -> String {
        let base = cookieHeaderForHost(host)
        if base.isEmpty { return extra }
        if extra.isEmpty { return base }
        return "\(base); \(extra)"
    }

    private static func stripPrefix(_ fid: String) -> String {
        if fid.hasPrefix("d:") || fid.hasPrefix("f:") { return String(fid.dropFirst(2)) }
        return fid
    }

    private func firstMatch(_ pattern: String, in text: String) -> String? {
        regexGroups(pattern, in: text, caseInsensitive: false)?[1]
    }

    private func regexGroups(_ pattern: String, in text: String, caseInsensitive: Bool) -> [String]? {
        let opts: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        guard let regex = try? NSRegularExpression(pattern: pattern, options: opts),
              let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
            return nil
        }
        let ns = text as NSString
        return (0..<m.numberOfRanges).map { idx in
            let r = m.range(at: idx)
            return r.location == NSNotFound ? "" : ns.substring(with: r)
        }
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
