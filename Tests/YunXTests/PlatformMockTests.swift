import JavaScriptCore
import CryptoKit
import Foundation
import WebKit
import XCTest
@testable import YunXApp
@testable import YunXCore
@testable import YunXEngine
@testable import YunXPlatforms

private final class PlatformMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (status: Int, headers: [String: String], body: Data)

    private static let handlerBox = LockedBox<Handler?>(nil)

    static func setHandler(_ handler: Handler?) {
        handlerBox.withLock { $0 = handler }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handlerBox.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (status, headers, body) = try handler(request)
            let url = request.url ?? URL(string: "https://example.com")!
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                client?.urlProtocol(self, didLoad: body)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class PlatformMockTests: XCTestCase {

    private func makeEnv() throws -> (
        db: YunXDatabase,
        accountStore: AccountStore,
        settings: SettingsStore,
        tempCoordinator: TempTransferCoordinator,
        httpClient: HTTPClient,
        service: UnifiedResolveService
    ) {
        let db = try YunXDatabase(path: ":memory:")
        let secrets = InMemorySecretStore()
        let accountStore = AccountStore(database: db, secretStore: secrets)
        let suiteName = "yunx.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let settings = SettingsStore(defaults: defaults)
        let coordinator = TempTransferCoordinator(database: db, accountStore: accountStore)
        let httpClient = HTTPClient(protocolClasses: [PlatformMockURLProtocol.self])
        let service = UnifiedResolveService(
            httpClient: httpClient,
            accountStore: accountStore,
            settings: settings,
            tempCoordinator: coordinator,
            douyinHeadlessLoader: { url, _, _, _, _, _ in
                XCTAssertTrue(url.absoluteString.contains("douyin.com"))
                let json = """
                {
                  "title": "抖音测试图文",
                  "desc": "测试文案 #标签",
                  "author": "摄影师A",
                  "uid": "12345678",
                  "createTime": 1760000000,
                  "video": "",
                  "images": ["https://p3-sign.douyinpic.com/img1.webp", "https://p3-sign.douyinpic.com/img2.webp"],
                  "motions": ["https://v26.douyinvod.com/playwm/motion1.mp4", ""],
                  "cover": "https://p3-sign.douyinpic.com/cover.jpg"
                }
                """
                return HeadlessWebResult(html: "", finalURL: url.absoluteString, cookies: "", evalOutput: json)
            }
        )
        return (db, accountStore, settings, coordinator, httpClient, service)
    }

    override func tearDown() {
        PlatformMockURLProtocol.setHandler(nil)
        super.tearDown()
    }

    private static func jsonResponse(_ obj: Any, status: Int = 200, headers: [String: String] = [:]) -> (Int, [String: String], Data) {
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        var hdrs = ["Content-Type": "application/json; charset=utf-8"]
        for (k, v) in headers { hdrs[k] = v }
        return (status, hdrs, data)
    }

    private static func htmlResponse(_ text: String, status: Int = 200, headers: [String: String] = [:]) -> (Int, [String: String], Data) {
        var hdrs = ["Content-Type": "text/html; charset=utf-8"]
        for (k, v) in headers { hdrs[k] = v }
        return (status, hdrs, Data(text.utf8))
    }

    private static func requestBodyData(_ req: URLRequest) -> Data {
        if let body = req.httpBody { return body }
        guard let stream = req.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buf, maxLength: buf.count)
            if read > 0 { out.append(buf, count: read) } else { break }
        }
        return out
    }

    // MARK: - Cloud Platform Capabilities & Mock Flows

    @MainActor
    func testWebLoginRequiresServerValidationBeforeSaving() async throws {
        let env = try makeEnv()
        let online = LockedBox(false)
        PlatformMockURLProtocol.setHandler { request in
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            switch request.url?.host {
            case "pan.baidu.com":
                XCTAssertTrue(cookie.contains("BDUSS=one") && cookie.contains("STOKEN=two"))
                if !online.get() { return Self.jsonResponse([:], status: 503) }
                return Self.jsonResponse(["errno": 0, "result": ["username": "test"]])
            case "pan.quark.cn", "drive.uc.cn":
                XCTAssertTrue(cookie.contains("__pus=one") && cookie.contains("__puus=two"))
                return Self.jsonResponse(["success": online.get(), "data": ["nickname": "test"]])
            case "webapi.115.com":
                XCTAssertTrue(cookie.contains("UID=one") && cookie.contains("SEID=two"))
                return Self.jsonResponse(["state": online.get(), "data": "test"])
            case "personal-kd-njs.yun.139.com":
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "one")
                return Self.jsonResponse(["code": online.get() ? "0000" : "04000005", "success": online.get()])
            default:
                XCTFail("登录校验请求地址不正确")
                throw URLError(.badURL)
            }
        }
        for platform in [CloudPlatform.baidu, .quark, .uc, .pan115, .c139] {
            let site = try XCTUnwrap(WebLoginSite.cloud(platform))
            let adapter = try XCTUnwrap(env.service.cloudAdapter(for: platform))
            let session = WebLoginSession()
            for (name, value) in zip(site.requiredKeys, ["one", "two"]) {
                let cookie = try XCTUnwrap(HTTPCookie(properties: [
                    .domain: site.domains[0], .path: "/", .name: name, .value: value
                ]))
                await session.dataStore.httpCookieStore.setCookie(cookie)
            }
            let save = { (header: String) async throws in
                let credentials = CloudAccountCredentials(cookie: header)
                let nickname = try await adapter.validateCredentials(credentials)
                try env.accountStore.saveCloudAccount(platform: platform, credentials: credentials, nickname: nickname)
            }
            online.set(false)
            await session.check(site, manual: true, save: save)
            XCTAssertTrue(session.hasError)
            XCTAssertFalse(session.saved)
            if platform == .baidu { XCTAssertTrue(session.status.contains("503")) }
            XCTAssertTrue(try env.accountStore.listCloudAccounts(for: platform).isEmpty)
            online.set(true)
            await session.check(site, manual: true, save: save)
            XCTAssertTrue(session.saved, session.status)
            XCTAssertEqual(try env.accountStore.listCloudAccounts(for: platform).count, 1)
        }
    }

    func testXhsRejectsGuestAndLoginShellWithSuccessfulHTTPStatus() async throws {
        let env = try makeEnv()
        let adapter = try XCTUnwrap(env.service.videoAdapter(for: .xhs))
        PlatformMockURLProtocol.setHandler { req in
            switch req.value(forHTTPHeaderField: "Cookie") {
            case "web_session=guest":
                return Self.htmlResponse(#"<script>window.__INITIAL_STATE__={"user":{"loggedIn":false,"userInfo":{"userId":"visitor"}}}</script>"#)
            case "web_session=number":
                return Self.htmlResponse(#"<script>window.__INITIAL_STATE__={"user":{"loggedIn":1}}</script>"#)
            case "web_session=member":
                return Self.htmlResponse(#"<script>window.__INITIAL_STATE__={"user":{"loggedIn":true,"userInfo":{"nickname":"示例昵称"}}}</script>"#)
            default:
                return Self.htmlResponse("<html>请登录</html>")
            }
        }
        for value in ["guest", "number", "unknown"] {
            let result = try await adapter.validateCookie("web_session=\(value)")
            XCTAssertNil(result)
        }
        let loggedIn = try await adapter.validateCookie("web_session=member")
        XCTAssertEqual(loggedIn, "示例昵称")
    }

    func testLanzouAndILanzouCapabilityRestrictionsAndWaf() async throws {
        let env = try makeEnv()

        // 验证能力限制严格与上游一致
        XCTAssertFalse(env.service.lanzouAdapter.supportsMoveFolder)
        XCTAssertFalse(env.service.lanzouAdapter.batchShareSupportsMultiple)
        XCTAssertFalse(env.service.lanzouAdapter.supportsQuota)
        XCTAssertFalse(env.service.lanzouAdapter.supportsSaveToCloud)
        XCTAssertTrue(env.service.ilanzouAdapter.supportsSaveToCloud)
        XCTAssertFalse(env.service.ilanzouAdapter.supportsCreateShare)

        let lanzouAcct = try env.accountStore.saveCloudAccount(
            platform: .lanzou,
            credentials: CloudAccountCredentials(cookie: "phpdisk_info=abc; ylogin=1001"),
            nickname: "蓝奏用户"
        )
        let dummySession = ShareSession(platform: .lanzou, shareId: "abc", stoken: "", title: "f")
        let dummyFiles = [ShareFile(fid: "1", fname: "a.zip", fsize: 10, isdir: false)]

        do {
            try await env.service.lanzouAdapter.saveFromShare(session: dummySession, files: dummyFiles, targetDirId: "0", account: lanzouAcct)
            XCTFail("Lanzou saveFromShare 应当抛出 unsupported")
        } catch let err as YunXError {
            guard case .unsupported = err else { return XCTFail("应为 unsupported，实际 \(err)") }
        }

        do {
            _ = try await env.service.lanzouAdapter.createShare(
                request: CloudShareCreateRequest(
                    files: [
                        ShareFile(fid: "1", fname: "a", isdir: false),
                        ShareFile(fid: "2", fname: "b", isdir: false)
                    ],
                    title: "",
                    passcode: "",
                    expiredType: ShareExpire.forever
                ),
                account: lanzouAcct
            )
            XCTFail("Lanzou 多文件分享应当被禁止")
        } catch let err as YunXError {
            guard case .unsupported = err else { return XCTFail("应为 unsupported") }
        }

        let ilanzouAcct = try env.accountStore.saveCloudAccount(
            platform: .ilanzou,
            credentials: CloudAccountCredentials(account: "user1", appToken: "tok", uuid: "u1"),
            nickname: "优享用户"
        )
        do {
            _ = try await env.service.ilanzouAdapter.createShare(
                request: CloudShareCreateRequest(files: dummyFiles, title: "t", passcode: "", expiredType: ShareExpire.forever),
                account: ilanzouAcct
            )
            XCTFail("ILanzou createShare 应当抛出 unsupported")
        } catch let err as YunXError {
            guard case .unsupported = err else { return XCTFail("应为 unsupported") }
        }

        // 测试 Lanzou WAF acw_sc__v2 挑战响应与单文件分享解析
        let callCount = LockedBox(0)
        PlatformMockURLProtocol.setHandler { req in
            let urlStr = req.url?.absoluteString ?? ""
            if req.httpMethod == "HEAD" && urlStr.contains("file_token_123") {
                return (200, ["Content-Type": "application/octet-stream", "Content-Length": "4096"], Data())
            }
            if urlStr.contains("ajaxm.php") {
                XCTAssertTrue(String(decoding: Self.requestBodyData(req), as: UTF8.self).contains("sign=abc_sign_val"))
                return Self.jsonResponse([
                    "zt": 1,
                    "dom": "https://vip.d0.baidupan.com",
                    "url": "file_token_123"
                ])
            }
            if urlStr.contains("fn?shareiframe=1") {
                return Self.htmlResponse("""
                <script>
                var isngis = ''; var isngis = 'abc_sign_val'; var isngis = '';
                $.ajax({
                  url: '/ajaxm.php?file=9988',
                  data: { 'action':'downprocess','signs':'ajaxdata','sign':isngis,'ves':1 }
                });
                </script>
                """)
            }
            let c = callCount.withLock { $0 += 1; return $0 }
            if c == 1 {
                return Self.htmlResponse("<script>var arg1='3000176000856006061501533003610027803750';</script>")
            }
            return Self.htmlResponse("""
            <html><head><title>测试文件.zip - 蓝奏云</title></head>
            <body>
            <span class="p7">大小：</span>4.0 K<span class="p7"></span>
            <iframe src="/fn?shareiframe=1"></iframe>
            </body></html>
            """)
        }

        let lanzouOutcome = try await env.service.resolve(input: "https://wwa.lanzoui.com/iTestShare")
        guard case .cloudShare(let session, let files, let isGuest) = lanzouOutcome else {
            return XCTFail("应解析为 cloudShare")
        }
        XCTAssertEqual(session.platform, .lanzou)
        XCTAssertTrue(isGuest)
        XCTAssertEqual(files.first?.fname, "测试文件.zip")

        let dl = try await env.service.resolveCloudDownload(session: session, file: files[0])
        XCTAssertTrue(dl.link.downloadUrl.contains("file_token_123"))
        XCTAssertEqual(dl.link.size, 4096)
    }

    func testQuarkNoSaveAndFallbackPlusCleanup() async throws {
        let env = try makeEnv()
        let acct = try env.accountStore.saveCloudAccount(
            platform: .quark,
            credentials: CloudAccountCredentials(cookie: "__pus=p1; __puus=p2"),
            nickname: "夸克测试"
        )

        let directAttempted = LockedBox(false)
        let savedTempCreated = LockedBox(false)
        let deletedIds = LockedBox<[String]>([])

        PlatformMockURLProtocol.setHandler { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("drive-pc.quark.cn/1/clouddrive/config") {
                return Self.jsonResponse(["status": 200, "data": ["root_dir": "0"]])
            }
            if url.contains("share/sharepage/token") {
                return Self.jsonResponse(["status": 200, "data": ["stoken": "st_ok", "title": "夸克测试分享"]])
            }
            if url.contains("share/sharepage/detail") {
                return Self.jsonResponse([
                    "status": 200,
                    "data": [
                        "list": [[
                            "fid": "f_share_1",
                            "file_name": "demo.pdf",
                            "size": 2048,
                            "dir": false,
                            "pdir_fid": "0",
                            "share_fid_token": "tok_1"
                        ]]
                    ]
                ])
            }
            if url.contains("clouddrive/file?") && req.httpMethod == "POST" {
                savedTempCreated.withLock { $0 = true }
                return Self.jsonResponse(["status": 200, "data": ["fid": "tmp_dir_999"]])
            }
            if url.contains("share/sharepage/save") {
                return Self.jsonResponse(["status": 200, "data": ["task_id": "t_save_1"]])
            }
            if url.contains("clouddrive/task") {
                return Self.jsonResponse(["status": 200, "data": ["status": 2, "save_as": ["save_as_top_fids": ["saved_f1"]]]])
            }
            if url.contains("file/download") {
                let body = String(data: Self.requestBodyData(req), encoding: .utf8) ?? ""
                if body.contains("f_share_1") {
                    directAttempted.withLock { $0 = true }
                    return Self.jsonResponse(["status": 400, "code": 31001, "message": "需转存"], status: 400)
                }
                return Self.jsonResponse([
                    "status": 200,
                    "data": [["fid": "saved_f1", "file_name": "demo.pdf", "size": 2048, "download_url": "https://dl.quark.cn/file/demo.pdf"]]
                ])
            }
            if url.contains("file/delete") {
                let body = String(data: Self.requestBodyData(req), encoding: .utf8) ?? ""
                deletedIds.withLock { $0.append(body) }
                return Self.jsonResponse(["status": 200, "data": [:]])
            }
            return Self.jsonResponse(["status": 200, "data": [:]])
        }

        let resolved = try await env.service.resolve(input: "https://pan.quark.cn/s/abcdef123456")
        guard case .cloudShare(let session, let files, let isGuest) = resolved else {
            return XCTFail("夸克分享应解析成功")
        }
        XCTAssertFalse(isGuest)
        XCTAssertEqual(files.count, 1)

        // 先尝试免转存失败 -> 自动回退为临时目录转存，并向 TempTransferCoordinator 登记
        let linkRes = try await env.service.resolveCloudDownload(session: session, file: files[0])
        XCTAssertTrue(directAttempted.withLock { $0 })
        XCTAssertTrue(savedTempCreated.withLock { $0 })
        XCTAssertEqual(linkRes.link.downloadUrl, "https://dl.quark.cn/file/demo.pdf")
        XCTAssertEqual(linkRes.link.cleanupDirFid, "tmp_dir_999")
        XCTAssertNotNil(linkRes.link.tempTransferId)

        // 若更换了不同凭据导致指纹不一致，cleanup 必须拒绝误删并返回 authOrOwnershipMismatch
        _ = try env.accountStore.saveCloudAccount(
            platform: .quark,
            credentials: CloudAccountCredentials(cookie: "__pus=other; __puus=other2"),
            nickname: "新账号",
            explicitId: acct.id
        )
        let tempItem = try env.db.fetchTempItem(id: linkRes.link.tempTransferId!)!
        let outcome = await env.service.cleanup(item: tempItem)
        if case .authOrOwnershipMismatch = outcome {
            XCTAssertTrue(deletedIds.withLock { $0.isEmpty })
        } else {
            XCTFail("账号指纹变化后应返回 authOrOwnershipMismatch，实际：\(outcome)")
        }
    }

    func testBaiduDualChannelFallbackAndShare() async throws {
        let env = try makeEnv()
        let acct = try env.accountStore.saveCloudAccount(
            platform: .baidu,
            credentials: CloudAccountCredentials(cookie: "BDUSS=bd_tok; STOKEN=st_tok"),
            nickname: "百度用户"
        )

        PlatformMockURLProtocol.setHandler { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("pan.baidu.com/api/list") {
                // App 通道 clienttype=1 模拟失败，触发 Web 通道 clienttype=0 兜底
                if url.contains("clienttype=1") {
                    return Self.jsonResponse(["errno": -6])
                }
                if url.hasSuffix("dir=%2FAPP") {
                    return Self.jsonResponse([
                        "errno": 0,
                        "list": [[
                            "fs_id": 991122,
                            "server_filename": "demo.ipa",
                            "path": "/APP/demo.ipa",
                            "size": 4096,
                            "isdir": 0,
                            "server_mtime": 1760000300
                        ]]
                    ])
                }
                if url.hasSuffix("dir=%2F") {
                    return Self.jsonResponse([
                        "errno": 0,
                        "list": [
                            [
                                "fs_id": 776655,
                                "server_filename": "APP",
                                "path": "/APP",
                                "size": 0,
                                "isdir": 1,
                                "server_mtime": 1760000200
                            ],
                            [
                                "fs_id": 889900,
                                "server_filename": "report.docx",
                                "path": "/report.docx",
                                "size": 102400,
                                "isdir": 0,
                                "server_mtime": 1760000100
                            ]
                        ]
                    ])
                }
                return Self.jsonResponse(["errno": -7])
            }
            if url.contains("pan.baidu.com/api/gettemplatevariable") {
                return Self.jsonResponse(["errno": 0, "result": ["bdstoken": "mock_bdstoken"]])
            }
            if url.contains("yun.baidu.com/api/filemanager") && url.contains("opera=rename") {
                let body = String(data: Self.requestBodyData(req), encoding: .utf8) ?? ""
                XCTAssertTrue(body.removingPercentEncoding?.contains("/APP") == true)
                return Self.jsonResponse(["errno": 0])
            }
            if url.contains("pan.baidu.com/share/set") {
                let body = String(data: Self.requestBodyData(req), encoding: .utf8) ?? ""
                XCTAssertTrue(body.removingPercentEncoding?.contains("[776655]") == true)
                return Self.jsonResponse(["errno": 0, "shorturl": "https://pan.baidu.com/s/1folder", "shareid": "123"])
            }
            if url.contains("yun.baidu.com/api/quota") {
                return Self.jsonResponse(["errno": 0, "used": 1024, "total": 20480])
            }
            return Self.jsonResponse(["errno": 0])
        }

        let files = try await env.service.baiduAdapter.listPersonalFiles(dirId: "/", account: acct)
        XCTAssertEqual(files.count, 2)
        let folder = try XCTUnwrap(files.first(where: \.isdir))
        XCTAssertEqual(folder.fname, "APP")
        XCTAssertEqual(folder.fid, "/APP")
        XCTAssertEqual(folder.fidToken, "776655")

        let children = try await env.service.baiduAdapter.listPersonalFiles(dirId: folder.fid, account: acct)
        XCTAssertEqual(children.map(\.fname), ["demo.ipa"])
        XCTAssertEqual(children.first?.fid, "991122")

        try await env.service.baiduAdapter.rename(file: folder, newName: "Apps", account: acct)
        let share = try await env.service.baiduAdapter.createShare(
            request: CloudShareCreateRequest(files: [folder], title: "APP", passcode: "1234", expiredType: ShareExpire.sevenDays),
            account: acct
        )
        XCTAssertEqual(share.shareUrl, "https://pan.baidu.com/s/1folder")

        let quota = try await env.service.baiduAdapter.getQuota(account: acct)
        XCTAssertEqual(quota.used, 1024)
        XCTAssertEqual(quota.total, 20480)
    }

    func testPan115ThreeStepShareAndQuota() async throws {
        let env = try makeEnv()
        let acct = try env.accountStore.saveCloudAccount(
            platform: .pan115,
            credentials: CloudAccountCredentials(cookie: "UID=123456_A1_1; CID=cid; SEID=seid"),
            nickname: "115用户"
        )
        let steps = LockedBox<[String]>([])

        PlatformMockURLProtocol.setHandler { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("allow_protocol") {
                steps.withLock { $0.append("allow_protocol") }
                return Self.jsonResponse(["state": true])
            }
            if url.contains("/share/send") {
                let body = String(data: Self.requestBodyData(req), encoding: .utf8) ?? ""
                steps.withLock { $0.append(body.contains("ignore_warn=1") ? "send_1" : "send_0") }
                return Self.jsonResponse([
                    "state": true,
                    "data": ["share_code": "sc_115", "share_url": "https://115cdn.com/s/sc_115", "receive_code": "ab12"]
                ])
            }
            if url.contains("/share/updateshare") {
                steps.withLock { $0.append("updateshare") }
                return Self.jsonResponse(["state": true])
            }
            if url.contains("/files/index_info") {
                return Self.jsonResponse([
                    "state": true,
                    "data": ["space_info": ["all_use": ["size": 500], "all_total": ["size": 5000]]]
                ])
            }
            return Self.jsonResponse(["state": true])
        }

        let info = try await env.service.pan115Adapter.createShare(
            request: CloudShareCreateRequest(
                files: [ShareFile(fid: "f115", fname: "movie.mkv", isdir: false)],
                title: "",
                passcode: "",
                expiredType: ShareExpire.pan115SevenDays
            ),
            account: acct
        )
        XCTAssertEqual(info.shareUrl, "https://115cdn.com/s/sc_115")
        XCTAssertEqual(info.passcode, "ab12")
        XCTAssertEqual(info.expiredType, ShareExpire.pan115SevenDays)
        let recorded = steps.withLock { $0 }
        XCTAssertTrue(recorded.contains("send_0"))
        XCTAssertTrue(recorded.contains("send_1"))
        XCTAssertTrue(recorded.contains("updateshare"))

        let quota = try await env.service.pan115Adapter.getQuota(account: acct)
        XCTAssertEqual(quota.used, 500)
        XCTAssertEqual(quota.total, 5000)
    }

    func testRemainingCloudAdaptersShareAndPersonal() async throws {
        let env = try makeEnv()

        // UC + Xunlei + C139 + Pan123 + GuangYa + ILanzou 统一分享/列表烟测
        let pan123Acct = try env.accountStore.saveCloudAccount(
            platform: .pan123,
            credentials: CloudAccountCredentials(accessToken: "jwt_123"),
            nickname: "123用户"
        )
        let ilanzouAcct = try env.accountStore.saveCloudAccount(
            platform: .ilanzou,
            credentials: CloudAccountCredentials(account: "tester", appToken: "ilz_tok", uuid: "u_ilz"),
            nickname: "优享"
        )
        let xunleiAcct = try env.accountStore.saveCloudAccount(
            platform: .xunlei,
            credentials: CloudAccountCredentials(accessToken: "xl_acc", refreshToken: "xl_ref"),
            nickname: "迅雷"
        )

        PlatformMockURLProtocol.setHandler { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("pc-api.uc.cn/1/clouddrive/share/sharepage/token") {
                return Self.jsonResponse(["status": 200, "data": ["stoken": "uc_st", "title": "UC分享"]])
            }
            if url.contains("pc-api.uc.cn/1/clouddrive/transfer_share/detail") {
                return Self.jsonResponse(["status": 200, "data": ["list": [["fid": "uc_f1", "file_name": "uc.txt", "size": 12, "dir": false]]]])
            }
            if url.contains("yun.123pan.cn/b/api/share/get") {
                return Self.jsonResponse(["code": 0, "data": ["InfoList": [["FileId": 77, "FileName": "123.bin", "Size": 256, "Type": 0, "Etag": "e", "S3KeyFlag": "k"]]]])
            }
            if url.contains("yun.123pan.cn/b/api/user/info") {
                return Self.jsonResponse(["code": 0, "data": ["SpaceUsed": 200, "SpacePermanent": 1000, "SpaceTemp": 0]])
            }
            if url.contains("api-pan.xunlei.com/drive/v1/about") {
                return Self.jsonResponse(["quota": ["usage": "300", "limit": "900"]])
            }
            if url.contains("api.guangyapan.com/userres/v1/get_share_access_token") {
                return Self.jsonResponse(["code": 0, "data": ["accessToken": "gy_tok_123"]])
            }
            if url.contains("api.guangyapan.com/userres/v1/get_share_summary") {
                return Self.jsonResponse(["code": 0, "data": ["shareTitle": "光鸭目录", "isNeedCode": false, "rootParentId": "gy_root"]])
            }
            if url.contains("api.guangyapan.com/userres/v1/get_share_page_files_list") {
                return Self.jsonResponse(["code": 0, "data": ["list": [["fileId": "gy_f1", "fileName": "gy.png", "fileSize": 50, "fileType": 0]]]])
            }
            if url.contains("apix.ilanzou.com/unproved/share/list") {
                return Self.jsonResponse(["code": 200, "list": [["fileId": 55, "fileName": "ilz.apk", "fileSize": 10, "fileType": 1]]])
            }
            if url.contains("apis.ilanzou.com/proved/user/account/map") {
                return Self.jsonResponse(["code": 200, "map": ["userName": "tester", "totalSize": 2048, "usedSize": 512, "vipSize": 0, "rewardSize": 0]])
            }
            if url.contains("share-kd-njs.yun.139.com/yun-share/richlifeApp/devapp/IOutLink") {
                let respJson = #"{"resultCode":"0","success":true,"data":{"coLst":[],"caLst":[{"caID":"c1","caName":"文件夹","parentCatalogID":"root","udTime":"2026"}]}}"#
                let encrypted = try C139Signing.encryptBody(respJson, key: C139Signing.shareAesKey)
                return (200, ["Content-Type": "text/plain"], Data(encrypted.utf8))
            }
            return Self.jsonResponse(["code": 0])
        }

        if case .cloudShare(let ucSess, let ucFiles, _) = try await env.service.resolve(input: "https://drive.uc.cn/s/ucshare123") {
            XCTAssertEqual(ucSess.title, "UC分享")
            XCTAssertEqual(ucFiles.first?.fname, "uc.txt")
        } else { XCTFail("UC 解析失败") }

        let q123 = try await env.service.pan123Adapter.getQuota(account: pan123Acct)
        XCTAssertEqual(q123.used, 200)
        XCTAssertEqual(q123.total, 1000)

        let qXl = try await env.service.xunleiAdapter.getQuota(account: xunleiAcct)
        XCTAssertEqual(qXl.used, 300)
        XCTAssertEqual(qXl.total, 900)

        let gyFiles = try await env.service.guangYaAdapter.listShareFiles(
            session: try await env.service.guangYaAdapter.createShareSession(shareId: "gy123", passcode: "", account: nil),
            dirId: "",
            account: nil
        )
        XCTAssertEqual(gyFiles.first?.fname, "gy.png")

        let qIlz = try await env.service.ilanzouAdapter.getQuota(account: ilanzouAcct)
        XCTAssertEqual(qIlz.used, 512 * 1024)
        XCTAssertEqual(qIlz.total, 2048 * 1024)

        let ilzFiles = try await env.service.ilanzouAdapter.listShareFiles(
            session: try await env.service.ilanzouAdapter.createShareSession(shareId: "ilzShare1", passcode: "", account: nil),
            dirId: "",
            account: nil
        )
        XCTAssertEqual(ilzFiles.first?.fname, "ilz.apk")
        XCTAssertEqual(ilzFiles.first?.fsize, 10 * 1024)

        let c139Files = try await env.service.c139Adapter.listShareFiles(
            session: ShareSession(platform: .c139, shareId: "139s", stoken: "", title: "t"),
            dirId: "",
            account: nil
        )
        XCTAssertEqual(c139Files.first?.fname, "文件夹")
    }

    // MARK: - Video & Gallery Platform Mock Flows (All 7 Platforms)

    func testDouyinHeadlessAndHttpFallback() async throws {
        let env = try makeEnv()

        // 1. Headless WebView 路由（Live Photo 动图下标对齐 & .jpg 强制后缀）
        let dyOutcome = try await env.service.resolve(input: "https://www.douyin.com/note/7300000000000000001")
        guard case .video(let res) = dyOutcome else { return XCTFail("应返回 .video") }
        XCTAssertEqual(res.platform, .douyin)
        XCTAssertEqual(res.medias.count, 2)
        XCTAssertEqual(res.medias[0].motionUrl, "https://v26.douyinvod.com/playwm/motion1.mp4")
        XCTAssertTrue(res.medias[0].fileName.hasSuffix(".jpg"))
        XCTAssertEqual(res.medias[0].quality, "动图")
        XCTAssertTrue(res.medias[1].motionUrl.isEmpty)
        XCTAssertTrue(res.medias[1].fileName.hasSuffix(".webp"))

        // 2. WebView 失败时的 HTTP iesdouyin + ttwid + snssdk Range probe 兜底路由
        let fallbackAdapter = DouyinAdapter(httpClient: env.httpClient) { _, _, _, _, _, _ in
            throw VideoParseError(kind: .unknown, message: "simulated webview error")
        }
        PlatformMockURLProtocol.setHandler { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("ttwid/union/register") {
                return (200, ["Set-Cookie": "ttwid=mock_ttwid_1; Path=/"], Data("{\"status_code\":0}".utf8))
            }
            if url.contains("iesdouyin.com/share/") {
                let html = """
                <script>window._ROUTER_DATA = {"loaderData":{"video_(id)/page":{"videoInfoRes":{"item_list":[{"desc":"兜底视频","create_time":1760000000,"author":{"nickname":"AuthorB","uid":"99"},"video":{"play_addr":{"uri":"v0200_mock","url_list":["https://cdn.example.com/playwm/v.mp4"]},"cover":{"url_list":["http://cdn.example.com/c.jpg"]}}}]}}}};</script>
                """
                return Self.htmlResponse(html)
            }
            if url.contains("aweme.snssdk.com") {
                if url.contains("ratio=1080p") {
                    return (206, ["Content-Range": "bytes 0-1/5000000"], Data("ab".utf8))
                }
                return (206, ["Content-Range": "bytes 0-1/1000000"], Data("ab".utf8))
            }
            return Self.htmlResponse("", status: 404)
        }
        let fbResult = try await fallbackAdapter.parse(
            link: DetectedVideoLink(platform: .douyin, kind: "video", id: "7300000000000000002", url: "https://www.douyin.com/video/7300000000000000002"),
            cookie: ""
        )
        XCTAssertEqual(fbResult.medias.count, 1)
        XCTAssertEqual(fbResult.medias[0].size, 5_000_000)
        XCTAssertTrue(fbResult.medias[0].url.contains("ratio=1080p"))
        XCTAssertEqual(fbResult.coverUrl, "https://cdn.example.com/c.jpg")
    }

    func testKuaishouWeiboAndAcFun() async throws {
        let env = try makeEnv()

        // 1. Kuaishou
        PlatformMockURLProtocol.setHandler { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("v.kuaishou.com") {
                return (200, ["Content-Type": "text/html"], Data("<script>window.INIT_STATE = {\"k1\":{\"photo\":{\"caption\":\"快手测试\",\"userName\":\"作者\u{3164}C\",\"userId\":\"u3\",\"timestamp\":1760000000000,\"mainMvUrls\":[{\"url\":\"http://cdn.ks.com/v.mp4\"}],\"coverUrls\":[{\"url\":\"https://cdn.ks.com/c.jpg\"}]}}};</script>".utf8))
            }
            return Self.htmlResponse("", status: 404)
        }
        if case .video(let ks) = try await env.service.resolve(input: "https://v.kuaishou.com/abcde1") {
            XCTAssertEqual(ks.platform, .kuaishou)
            XCTAssertEqual(ks.author, "作者C")
            XCTAssertEqual(ks.medias.first?.url, "https://cdn.ks.com/v.mp4")
        } else { XCTFail("快手解析失败") }

        // 2. Weibo (tv mid2id + 并行 HEAD 选大图 + videoSrc 原样保留)
        PlatformMockURLProtocol.setHandler { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("m.weibo.cn/statuses/show") {
                return Self.jsonResponse([
                    "ok": 1,
                    "data": [
                        "raw_text": "微博图文",
                        "user": ["screen_name": "大V", "id": 777],
                        "pics": [[
                            "largest": ["url": "https://wx1.sinaimg.cn/large/pic1.jpg"],
                            "videoSrc": "https://video.weibo.com/media/play?livephoto=a.mov"
                        ]]
                    ]
                ])
            }
            if req.httpMethod == "HEAD" {
                if url.contains("/mw2000/") {
                    return (200, ["Content-Type": "image/jpeg", "Content-Length": "900000"], Data())
                }
                if url.contains("/orj1080/") {
                    return (200, ["Content-Type": "image/jpeg", "Content-Length": "400000"], Data())
                }
                return (200, ["Content-Type": "text/html", "Content-Length": "9999999"], Data())
            }
            return Self.jsonResponse([:])
        }
        if case .video(let wb) = try await env.service.resolve(input: "https://weibo.com/tv/show/1034:4900000000000001?mid=4900000000000001") {
            XCTAssertEqual(wb.platform, .weibo)
            XCTAssertEqual(wb.medias.first?.size, 900000)
            XCTAssertTrue(wb.medias.first?.url.contains("/mw2000/") == true)
            XCTAssertEqual(wb.medias.first?.motionUrl, "https://video.weibo.com/media/play?livephoto=a.mov")
        } else { XCTFail("微博解析失败") }

        // 3. AcFun (双重反转义 + HLS)
        PlatformMockURLProtocol.setHandler { _ in
            let innerPlay = #"{"adaptationSet":[{"representation":[{"url":"https://tx.acfun.cn/a.m3u8","qualityLabel":"1080P"},{"url":"https://tx.acfun.cn/b.m3u8","qualityLabel":"1080P"},{"url":"https://tx.acfun.cn/c.m3u8","qualityLabel":"720P+"},{"url":"https://tx.acfun.cn/720.m3u8","qualityLabel":"720P"}]}]}"#
                .replacingOccurrences(of: "\"", with: "\\\\\\\"")
            let html = "<script>window.videoInfo = {\"title\":\"A站视频\",\"description\":\"描述\",\"user\":{\"name\":\"UP\",\"id\":42},\"currentVideoInfo\":{\"ksPlayJson\":\"\(innerPlay)\"}};</script>"
            return Self.htmlResponse(html)
        }
        if case .video(let ac) = try await env.service.resolve(input: "https://www.acfun.cn/v/ac123456") {
            XCTAssertEqual(ac.platform, .acfun)
            XCTAssertEqual(ac.medias.first?.isHls, true)
            XCTAssertEqual(ac.medias.first?.url, "https://tx.acfun.cn/720.m3u8")
        } else { XCTFail("AcFun 解析失败") }
    }

    func testBilibiliXhsAndPixiv() async throws {
        let env = try makeEnv()

        // 1. Bilibili: 严格 Boolean 校验 + DASH vs 渐进式回退
        PlatformMockURLProtocol.setHandler { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("x/web-interface/nav") {
                // 测试 isLogin 为整数 1 时必须被严格拒绝（仅接受 JSON boolean true）
                let cookie = req.value(forHTTPHeaderField: "Cookie") ?? ""
                if cookie.contains("fake=1") {
                    return Self.jsonResponse(["code": 0, "data": ["isLogin": 1, "uname": "spoof"]])
                }
                return Self.jsonResponse(["code": 0, "data": ["isLogin": true, "uname": "真B站用户"]])
            }
            if url.contains("x/web-interface/view") {
                return Self.jsonResponse([
                    "code": 0,
                    "data": [
                        "bvid": "BV1xx411c7mD",
                        "cid": 223344,
                        "title": "B站测试",
                        "owner": ["name": "UP主", "mid": 100]
                    ]
                ])
            }
            if url.contains("fnval=4048") {
                return Self.jsonResponse([
                    "code": 0,
                    "data": [
                        "dash": [
                            "video": [["id": 80, "baseUrl": "https://upos.bilivideo.com/v1080.m4s"], ["id": 120, "baseUrl": "https://upos.bilivideo.com/v4k.m4s"]],
                            "audio": [["id": 30280, "baseUrl": "https://upos.bilivideo.com/a320.m4s"]]
                        ]
                    ]
                ])
            }
            return Self.jsonResponse([
                "code": 0,
                "data": ["quality": 64, "durl": [["url": "https://upos.bilivideo.com/prog.mp4", "size": 123456]]]
            ])
        }

        let spoofNick = try await env.service.videoAdapter(for: .bilibili)?.validateCookie("fake=1")
        XCTAssertNil(spoofNick)
        let validNick = try await env.service.videoAdapter(for: .bilibili)?.validateCookie("SESSDATA=ok")
        XCTAssertEqual(validNick, "真B站用户")

        // 匿名解析应得渐进式 MP4
        if case .video(let anonBili) = try await env.service.resolve(input: "https://www.bilibili.com/video/BV1xx411c7mD") {
            XCTAssertTrue(anonBili.medias[0].audioUrl.isEmpty)
            XCTAssertEqual(anonBili.medias[0].url, "https://upos.bilivideo.com/prog.mp4")
        } else { XCTFail("B站匿名解析失败") }

        // 登录后应得 4K DASH 合轨流 + 必填 Referer
        _ = try env.accountStore.saveVideoAccount(platform: .bilibili, cookie: "SESSDATA=ok", nickname: "真B站用户")
        if case .video(let dashBili) = try await env.service.resolve(input: "https://www.bilibili.com/video/BV1xx411c7mD") {
            XCTAssertEqual(dashBili.medias[0].quality, "DASH 4K")
            XCTAssertEqual(dashBili.medias[0].url, "https://upos.bilivideo.com/v4k.m4s")
            XCTAssertEqual(dashBili.medias[0].audioUrl, "https://upos.bilivideo.com/a320.m4s")
            XCTAssertEqual(dashBili.medias[0].headers["Referer"], "https://www.bilibili.com/")
        } else { XCTFail("B站 DASH 解析失败") }

        // 2. XHS: 登录墙、JS undefined 清洗、sns-img-bd 无水印升级与 404 回退计数、http -> https
        PlatformMockURLProtocol.setHandler { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("xiaohongshu.com/explore") && !url.contains("explore/6500") {
                return (302, ["Location": "https://www.xiaohongshu.com/login"], Data())
            }
            if url.contains("explore/6500") {
                let html = """
                <script>window.__INITIAL_STATE__ = {"note":{"noteDetailMap":{"6500123456":{"note":{"title":"小红书图集","desc":undefined,"time":1760000000000,"user":{"nickname":"Momo","userId":"6000aabb"},"imageList":[{"urlDefault":"http://sns-webpic-qc.xhscdn.com/20260101/hash1/notes_pre_post/imgA!nd_dft_webp"},{"urlDefault":"http://sns-webpic-qc.xhscdn.com/20260101/hash2/notes_pre_post/imgB!nd_dft_webp"}]}}}}};</script>
                """
                return Self.htmlResponse(html)
            }
            if req.httpMethod == "HEAD" && url.contains("imgB") {
                return (404, [:], Data())
            }
            if req.httpMethod == "HEAD" && url.contains("imgA") {
                return (200, ["Content-Type": "image/jpeg"], Data())
            }
            return Self.htmlResponse("")
        }
        let xhsInvalid = try await env.service.videoAdapter(for: .xhs)?.validateCookie("web_session=guest")
        XCTAssertNil(xhsInvalid)

        env.settings.mediaNamingDetailed = true
        if case .video(let xhsRes) = try await env.service.resolve(input: "https://www.xiaohongshu.com/explore/6500123456?xsec_token=tk1") {
            XCTAssertEqual(xhsRes.medias.count, 2)
            XCTAssertEqual(xhsRes.medias[0].url, "https://sns-img-bd.xhscdn.com/notes_pre_post/imgA")
            XCTAssertEqual(xhsRes.medias[1].url, "https://sns-webpic-qc.xhscdn.com/20260101/hash2/notes_pre_post/imgB!nd_dft_webp")
            XCTAssertNotNil(xhsRes.notice)
            XCTAssertTrue(xhsRes.medias[0].fileName.hasPrefix("xhs_Momo(@6000aabb)_"))
        } else { XCTFail("小红书解析失败") }
        env.settings.mediaNamingDetailed = false

        // 3. Pixiv: EditThisCookie 归一化、validateCookie 重定向校验、Ugoira 拒绝与 /pages 原图
        let normalized = VideoHttpHelper.normalizePastedCookie("[{\"name\":\"PHPSESSID\",\"value\":\"p_123\"},{\"name\":\"device_token\",\"value\":\"dt_9\"}]")
        XCTAssertEqual(normalized, "PHPSESSID=p_123; device_token=dt_9")

        PlatformMockURLProtocol.setHandler { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("/dashboard/works") {
                let cookie = req.value(forHTTPHeaderField: "Cookie") ?? ""
                if cookie.contains("PHPSESSID=valid") { return (200, [:], Data("ok".utf8)) }
                return (302, ["Location": "http://www.pixiv.net/?return_to=%2Fdashboard%2Fworks"], Data())
            }
            if url.contains("/ajax/illust/999001/pages") {
                return Self.jsonResponse(["error": false, "body": [["urls": ["original": "https://i.pximg.net/img-original/img/p0.png"]]]])
            }
            if url.contains("/ajax/illust/999001") {
                return Self.jsonResponse(["error": false, "body": ["illustType": 0, "illustTitle": "插画A", "userName": "画师X", "userId": "88", "createDate": "2026-03-01T10:00:00+09:00"]])
            }
            if url.contains("/ajax/illust/999002") {
                return Self.jsonResponse(["error": false, "body": ["illustType": 2, "illustTitle": "动图U"]])
            }
            return Self.jsonResponse([:])
        }

        let pxInvalid = try await env.service.videoAdapter(for: .pixiv)?.validateCookie("Cookie: PHPSESSID=bad")
        XCTAssertNil(pxInvalid)
        let pxValid = try await env.service.videoAdapter(for: .pixiv)?.validateCookie("{\"PHPSESSID\":\"valid\"}")
        XCTAssertEqual(pxValid, "")

        if case .video(let pxRes) = try await env.service.resolve(input: "https://www.pixiv.net/artworks/999001") {
            XCTAssertEqual(pxRes.medias.first?.url, "https://i.pximg.net/img-original/img/p0.png")
            XCTAssertEqual(pxRes.medias.first?.headers["Referer"], "https://www.pixiv.net/")
        } else { XCTFail("Pixiv 插画解析失败") }

        do {
            _ = try await env.service.resolve(input: "https://www.pixiv.net/artworks/999002")
            XCTFail("Pixiv Ugoira 必须被显式拒绝")
        } catch let err as VideoParseError {
            XCTAssertEqual(err.kind, .unsupported)
        }
    }

    // MARK: - GitHub, StarSea, Routing & UpdateChecker

    func testGitHubStarSeaMagnetAndUpdateChecker() async throws {
        let env = try makeEnv()

        // Magnet 优先识别
        if case .magnet(let url, let name) = try await env.service.resolve(input: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=Ubuntu+Desktop") {
            XCTAssertTrue(url.hasPrefix("magnet:"))
            XCTAssertEqual(name, "Ubuntu+Desktop")
        } else { XCTFail("磁力识别失败") }

        // GitHub 401 自动清除无效 Token + README 相对链接改写 + StarSea 口令路由
        try env.accountStore.setGitHubToken("ghp_expired_tok")
        PlatformMockURLProtocol.setHandler { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("api.github.com/repos/foo/bar") {
                if req.value(forHTTPHeaderField: "Authorization") != nil {
                    return Self.jsonResponse(["message": "Bad credentials"], status: 401)
                }
                if url.hasSuffix("/repos/foo/bar") {
                    return Self.jsonResponse([
                        "name": "bar",
                        "full_name": "foo/bar",
                        "description": "desc",
                        "default_branch": "main",
                        "owner": ["login": "foo"],
                        "stargazers_count": 10,
                        "forks_count": 2,
                        "fork": true,
                        "parent": ["full_name": "upstream/bar"]
                    ])
                }
                if url.contains("/readme") {
                    let md = "![shot](docs/s.png) [Guide](docs/guide.md)"
                    return (200, ["Content-Type": "text/plain"], Data(md.utf8))
                }
            }
            if url.contains("starsea-api.qwq.pics/api/resolve") {
                return Self.jsonResponse(["success": true, "data": ["platform": "uc", "pwdId": "uc_from_starsea"]])
            }
            if url.contains("pc-api.uc.cn/1/clouddrive/share/sharepage/token") {
                return Self.jsonResponse(["status": 200, "data": ["stoken": "uc_st", "title": "星海口令转UC"]])
            }
            if url.contains("pc-api.uc.cn/1/clouddrive/transfer_share/detail") {
                return Self.jsonResponse(["status": 200, "data": ["list": [["fid": "u1", "file_name": "hello.zip", "size": 100, "dir": false]]]])
            }
            if url.contains("api.github.com/repos/GuZhengSVT/YunX-macOS/releases") {
                return Self.jsonResponse([
                    ["tag_name": "v1.2.0-beta.1", "name": "Beta", "draft": false, "prerelease": true, "assets": []],
                    ["tag_name": "v1.1.0", "name": "Stable 1.1", "draft": false, "prerelease": false, "assets": [["name": "YunX-macOS-arm64.dmg", "browser_download_url": "https://github.com/GuZhengSVT/YunX-macOS/releases/download/v1.1.0/YunX-macOS-arm64.dmg"]]]
                ])
            }
            return Self.jsonResponse([:])
        }

        if case .githubRepo(let ghSess, let ctx, let rootEntries) = try await env.service.resolve(input: "https://github.com/foo/bar") {
            XCTAssertEqual(ghSess.platform, .github)
            XCTAssertEqual(ctx.repoInfo?.parentFullName, "upstream/bar")
            XCTAssertTrue(ctx.readmeMarkdown.contains("raw.githubusercontent.com/foo/bar/main/docs/s.png"))
            XCTAssertTrue(ctx.readmeMarkdown.contains("github.com/foo/bar/blob/main/docs/guide.md"))
            XCTAssertNil(env.accountStore.githubToken()) // 401 自动清除并免登录回退重请求
            XCTAssertEqual(rootEntries.count, 2)
        } else { XCTFail("GitHub 解析失败") }

        // StarSea 口令解析路由到 UC
        if case .cloudShare(let ssSess, let ssFiles, _) = try await env.service.resolve(input: "/~abcd1234~:/") {
            XCTAssertEqual(ssSess.platform, .uc)
            XCTAssertEqual(ssFiles.first?.fname, "hello.zip")
        } else { XCTFail("StarSea 口令路由失败") }
        let history = try env.db.fetchHistory()
        XCTAssertEqual(history.count, 2)
        XCTAssertTrue(history.contains { $0.link == "https://drive.uc.cn/s/uc_from_starsea" && $0.detail == "1 项文件" })
        XCTAssertTrue(history.contains { $0.title == "foo/bar" && $0.source == .github })

        // UpdateChecker 正式版与预发布开关
        let checker = UpdateChecker(httpClient: env.httpClient, settings: env.settings)
        env.settings.acceptPrereleaseUpdate = false
        let stable = try await checker.checkForUpdates(currentVersion: "1.0.0")
        XCTAssertEqual(stable?.version, "1.1.0")
        XCTAssertTrue(stable?.dmgAssetUrl.hasSuffix(".dmg") == true)

        env.settings.acceptPrereleaseUpdate = true
        let beta = try await checker.checkForUpdates(currentVersion: "1.0.0")
        XCTAssertEqual(beta?.version, "1.2.0-beta.1")
    }
}

extension PlatformMockTests {
    func testHistoryRoutingMirrorAndServiceFailures() async throws {
        let env = try makeEnv()
        let video = "https://www.douyin.com/note/7300000000000000001"
        _ = try await env.service.resolve(input: "作品 \(video)", passcode: "ignored")
        let first = try XCTUnwrap(env.db.fetchHistory().first)
        XCTAssertEqual(first.author, "摄影师A @12345678")
        XCTAssertEqual(first.detail, "2 张图片")
        XCTAssertEqual(first.link, video)
        XCTAssertTrue(first.pwd.isEmpty)
        _ = try await env.service.resolve(input: video + "?source=other")
        _ = try await env.service.resolve(input: "https://example.com/demo.zip")
        _ = try await env.service.resolve(input: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567")
        XCTAssertEqual(try env.db.fetchHistory().count, 1)
        let raw = "https://raw.githubusercontent.com/test/project/main/File.txt"
        env.settings.githubMirrorPrefix = " https://mirror.example.org "
        guard case .githubDirectFile(let link, let fallback) = try await env.service.resolve(input: raw) else {
            return XCTFail("GitHub 文件路由失败")
        }
        XCTAssertEqual(link.downloadUrl, "https://mirror.example.org/" + raw)
        XCTAssertEqual(fallback, raw)
        let file = ShareFile(fid: "github:asset:" + raw, fname: "File.txt", isdir: false, fidToken: raw)
        let batch = try await env.service.resolveCloudDownload(session: ShareSession(platform: .github, shareId: "test/project"), file: file)
        XCTAssertEqual(batch.link.downloadUrl, link.downloadUrl)
        XCTAssertEqual(batch.fallbackUrl, raw)
        let records = try env.db.fetchHistory()
        XCTAssertTrue(records.contains { $0.link == raw && $0.title == "File.txt" })
        env.settings.resolveHistoryEnabled = false
        _ = try await env.service.resolve(input: raw + "2")
        XCTAssertEqual(try env.db.fetchHistory(), records)
        env.settings.resolveHistoryEnabled = true
        PlatformMockURLProtocol.setHandler { _ in Self.htmlResponse("unavailable", status: 502) }
        for input in ["/~abcd1234~:/", "迅雷口令测试"] {
            do {
                _ = try await env.service.resolve(input: input)
                XCTFail("服务端错误应提示重试")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("暂时不可用"))
            }
        }
        XCTAssertEqual(try env.db.fetchHistory(), records)
        try env.db.db.execute("DROP TABLE resolve_history;")
        _ = try await env.service.resolve(input: raw)
    }

    func testDouyinDOMMotionStaysInSlide() async throws {
        let env = try makeEnv()
        let adapter = DouyinAdapter(httpClient: env.httpClient) { url, _, _, _, script, _ in
            let js = try XCTUnwrap(JSContext())
            js.evaluateScript("""
                const window = {};
                function movie(url) {
                    return { currentSrc: '', src: '', getAttribute: () => '', querySelector: () => ({src: url}) };
                }
                function picture(id, clips) {
                    return { src: 'https://test.douyinpic.com/' + id + '?biz_tag=aweme_images',
                        closest: () => clips == null ? null : ({ querySelectorAll: () => clips }) };
                }
                const document = {
                    title: '第一张静图 - 抖音',
                    querySelector: () => null,
                    querySelectorAll: () => [
                        picture('one', null), picture('two', []),
                        picture('two', [movie('https://static.douyinstatic.com/test'), movie('https://v.douyinvod.com/video/tos/live.mp4')]),
                        picture('three', []), picture('WEBPC_RELATED', [movie('https://example.org/unrelated')])
                    ]
                };
                """)
            let data = try XCTUnwrap(js.evaluateScript(script)?.toString())
            XCTAssertNil(js.exception)
            return HeadlessWebResult(html: "", finalURL: url.absoluteString, cookies: "", evalOutput: data)
        }
        let link = try XCTUnwrap(VideoLinkParser.parse("https://www.douyin.com/note/7300000000000000001"))
        let result = try await adapter.parse(link: link, cookie: "")
        XCTAssertEqual(result.medias.map(\.motionUrl), ["", "https://v.douyinvod.com/video/tos/live.mp4", ""])
    }

    func testBaiduLoginAndCleanupAfterFailedLocate() async throws {
        let env = try makeEnv()
        let adapter = env.service.baiduAdapter
        let creds = CloudAccountCredentials(cookie: "BDUSS=test; STOKEN=ok")
        PlatformMockURLProtocol.setHandler { _ in Self.jsonResponse(["result": ["username": "invalid"]]) }
        do {
            _ = try await adapter.validateCredentials(creds)
            XCTFail("缺少 errno 的回包不能通过登录验证")
        } catch { XCTAssertTrue(try env.accountStore.listCloudAccounts(for: .baidu).isEmpty) }
        let deletions = LockedBox(0)
        PlatformMockURLProtocol.setHandler { req in
            let path = req.url?.path ?? ""
            switch path {
            case "/api/gettemplatevariable":
                return Self.jsonResponse(["errno": 0, "result": ["username": "", "bdstoken": "token", "uk": "42"]])
            case "/api/list":
                return Self.jsonResponse(["errno": 0, "list": [["isdir": 1, "path": "/YunX临时转存", "server_filename": "YunX临时转存"]]])
            case "/share/transfer":
                return Self.jsonResponse(["errno": 0, "extra": ["list": [["to_fs_id": 345, "to": "/YunX临时转存/f.txt"]]]])
            case "/api/report/user": return Self.jsonResponse(["errno": 0, "uinfo": "YQ=="])
            case "/rest/2.0/pcs/file": return Self.jsonResponse(["errno": -1])
            case "/api/filemanager":
                XCTAssertTrue(req.url?.query?.contains("bdstoken=token") == true)
                XCTAssertTrue(String(decoding: Self.requestBodyData(req), as: UTF8.self).contains("f.txt"))
                deletions.withLock { $0 += 1 }
                return Self.jsonResponse(["errno": 0, "info": [["errno": -10]]])
            default: return Self.jsonResponse([:], status: 500)
            }
        }
        let nick = try await adapter.validateCredentials(creds)
        XCTAssertEqual(nick, "百度用户")
        let account = try env.accountStore.saveCloudAccount(platform: .baidu, credentials: creds, nickname: nick)
        let share = ShareSession(platform: .baidu, shareId: "x", extras: ["baidu_share_id": "22", "baidu_uk": "23"])
        do {
            _ = try await adapter.getShareDownloadLink(session: share, file: ShareFile(fid: "a", fname: "f.txt", isdir: false),
                                                       account: account, preferNoSave: false)
            XCTFail("取链失败应向调用者返回错误")
        } catch {
            XCTAssertEqual(deletions.get(), 1)
            XCTAssertEqual(try env.db.fetchAllTempItems().first?.cleanupState, .failedRetryable)
        }
    }

    func testBaiduP2PQueueAndFallback() async throws {
        let env = try makeEnv()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        env.settings.setDownloadDirectory(base.appendingPathComponent("output"))
        env.settings.downloadRetryCount = 0
        env.settings.baiduP2P.enabled = true
        let account = try env.accountStore.saveCloudAccount(platform: .baidu,
            credentials: .init(cookie: "BDUSS=test; STOKEN=ok"), nickname: "test")
        let content = Data("trusted-content".utf8)
        let cdn = "https://d.baidupcs.com/sample.bin"
        let stages = LockedBox<[String]>([])
        let mode = LockedBox(0)

        PlatformMockURLProtocol.setHandler { req in
            let path = req.url?.path ?? ""
            let credential = req.value(forHTTPHeaderField: "Cookie")
            switch path {
            case "/api/gettemplatevariable": return Self.jsonResponse(["errno": 0, "result": ["uk": "98765432"]])
            case "/api/report/user": return Self.jsonResponse(["errno": 0, "uinfo": "dGVzdA=="])
            case "/rest/2.0/pcs/file":
                XCTAssertTrue(req.url?.query?.contains("method=locatedownload") == true)
                return Self.jsonResponse(["errno": 0, "urls": [["encrypt": 0, "rank": 1, "url": cdn]]])
            case "/cms/fgid":
                return Self.jsonResponse(["error_code": 0, "fgid": "0123456789abcdef0123456789abcdef", "fsize": content.count])
            case "/cms/config":
                stages.withLock { $0.append("off") }
                XCTAssertTrue(req.url?.query?.contains("open_p2p_upload=0") == true)
                XCTAssertNotNil(credential)
                return Self.jsonResponse(["error_code": mode.get() == 2 ? 1 : 0])
            case "/seed":
                stages.withLock { $0.append("seed") }
                XCTAssertNil(credential)
                let peers = Data([16, 0, 50, 13, 16, 136, 144, 160, 64, 48, 80, 114, 4, 8, 0, 16, 1])
                let packet = try BaiduPeerProtocol.packet(peers, code: BaiduPeerProtocol.responseCode, timestamp: 20, logID: 10)
                return (200, [:], packet)
            case "/pop/tpdata":
                stages.withLock { $0.append("peer") }
                XCTAssertNil(credential)
                XCTAssertEqual(req.value(forHTTPHeaderField: "Range"), "bytes=0-14")
                return (206, ["Content-Range": "bytes 0-14/15", "Content-Crc": String(HashAndCipher.crc32(content))],
                        mode.get() == 0 ? content : Data(repeating: 0, count: 15))
            case "/sample.bin":
                stages.withLock { $0.append("cdn") }
                XCTAssertNotNil(credential)
                return (206, ["Content-Range": "bytes 0-14/15", "Content-MD5": HashAndCipher.md5Data(content).base64EncodedString()], content)
            default:
                XCTFail("意外的测试请求 \(path)")
                return Self.jsonResponse([:], status: 400)
            }
        }
        let manager = DownloadManager(database: env.db, settings: env.settings, httpClient: env.httpClient, cacheBaseURL: base)
        let file = ShareFile(fid: "123", fname: "sample.bin", fsize: 15, isdir: false, fidToken: "/sample.bin")
        let link = try await env.service.baiduAdapter.getPersonalDownloadLink(file: file, account: account)
        let plan = try XCTUnwrap(link.baiduPlan)
        XCTAssertEqual(link.downloadUrl, cdn)
        for i in 0...2 {
            stages.set([])
            mode.set(i)
            let id = try await manager.enqueue(url: cdn, fileName: file.fname, headers: link.headers, platform: "baidu",
                                               baiduPlan: plan, startImmediately: false)
            XCTAssertEqual(try env.db.baiduPlan(for: id), plan)
            manager.start(taskId: id)
            for _ in 0..<300 {
                if let task = try env.db.fetchTask(id: id), task.status == .completed || task.status == .failed { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let task = try XCTUnwrap(env.db.fetchTask(id: id))
            XCTAssertEqual(task.status, .completed, task.errorMsg)
            await manager.pause(taskId: id)
            XCTAssertEqual(try env.db.fetchTask(id: id)?.status, .completed)
            XCTAssertNil(try env.db.baiduPlan(for: id))
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: task.savePath)), content)
            XCTAssertEqual(stages.get(), [["off", "seed", "peer"], ["off", "seed", "peer", "cdn"], ["off", "cdn"]][i])
        }
        env.settings.baiduP2P.enabled = false
        let ordinary = try await env.service.baiduAdapter.getPersonalDownloadLink(file: file, account: account)
        XCTAssertNil(ordinary.baiduPlan)
        XCTAssertEqual(ordinary.downloadUrl, cdn)
    }
}

extension PlatformMockTests {
    func testBaiduPartialResumeKeepsBlocksOnCDNFallback() async throws {
        let env = try makeEnv()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let block = Int(BaiduPeerDownloader.blockSize)
        let total = block + 9
        let cdn = "https://appall.baidupcs.com/file"
        let plan = BaiduP2PPlan(fgid: "example", uid: "99", fileSize: Int64(total),
                               devuid: "abc", deviceId: "12", localTime: 1, serverTime: 2,
                               sl: 120, fsl: -1, keys: [], cdnURLs: [cdn])
        let requests = LockedBox<[String]>([])
        let recover = LockedBox(false)
        PlatformMockURLProtocol.setHandler { req in
            XCTAssertEqual(req.url?.absoluteString, cdn)
            let range = req.value(forHTTPHeaderField: "Range") ?? ""
            requests.withLock { $0.append(range) }
            if range == "bytes=0-\(block - 1)" {
                return (206, ["Content-Range": "bytes 0-\(block - 1)/\(total)"], Data(repeating: 3, count: block))
            }
            let md5 = recover.get() ? HashAndCipher.md5Data(Data(repeating: 9, count: 9)).base64EncodedString() : "invalid"
            return (206, ["Content-Range": "bytes \(block)-\(total - 1)/\(total)", "Content-MD5": md5], Data(repeating: 9, count: 9))
        }
        let downloader = BaiduPeerDownloader(plan: plan, settings: env.settings.baiduP2P, cookie: "BDUSS=a; STOKEN=b",
                                             client: env.httpClient, budget: GlobalInflightBudget(), limiter: SpeedLimiter { 0 })
        do {
            _ = try await downloader.download(directory: folder, workers: 1, cdnOnly: true) { _, _, _ in }
            XCTFail("错误的 Content-MD5 不能写入文件")
        } catch {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("part_0")).count, block)
        }
        recover.set(true)
        let files = try await downloader.download(directory: folder, workers: 8, cdnOnly: true) { _, _, _ in }
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(try Data(contentsOf: files[0]), Data(repeating: 3, count: block) + Data(repeating: 9, count: 9))
        XCTAssertEqual(requests.get(), ["bytes=0-\(block - 1)", "bytes=\(block)-\(total - 1)", "bytes=\(block)-\(total - 1)"])
    }
}

// Upstream cases: CYQawa/YunX @ ae85eb0 (VideoLinkParserWechatTest, WechatMpParserTest, LanzouJsVarTest).
extension PlatformMockTests {
    func testWeChatRoutingAndDirectMediaPrivacy() async throws {
        let env = try makeEnv()
        XCTAssertEqual(Set(env.service.videoAdapters.keys), Set(VideoPlatform.allCases))
        XCTAssertFalse(VideoPlatform.wechatMP.needsLogin)
        XCTAssertEqual(VideoLinkParser.parse("文章 https://mp.weixin.qq.com/s/RVRo0sOLJMMc56NB4_c-gQ。")?.id, "RVRo0sOLJMMc56NB4_c-gQ")
        XCTAssertNil(VideoLinkParser.parse("https://example.com/mp.weixin.qq.com/s/123456"))
        XCTAssertNil(VideoLinkParser.parse("https://fake-mmbiz.qpic.cn/test"))
        let link = "https://mp.weixin.qq.com/s?__biz=abc==&mid=123&idx=1&sn=abc"
        let article = try XCTUnwrap(ResolveHistoryRecord.make(link: link))
        XCTAssertEqual(article.platform, "WECHAT_MP")
        let forwarded = try XCTUnwrap(ResolveHistoryRecord.make(link: link + "&pass_ticket=x&key=y&uin=123#wechat_redirect"))
        XCTAssertEqual(forwarded.id, article.id)
        XCTAssertEqual(forwarded.link, article.link)
        XCTAssertEqual(article.id, ResolveHistoryRecord.resourceID(for: link + "&scene=25"))
        XCTAssertNotEqual(article.id, ResolveHistoryRecord.resourceID(for: link.replacingOccurrences(of: "idx=1", with: "idx=2")))

        PlatformMockURLProtocol.setHandler { _ in
            XCTFail("直链或视频号分享页不应访问网络")
            throw URLError(.badURL)
        }
        for url in ["https://weixin.qq.com/sph/AbCdEf123456", "https://channels.weixin.qq.com/finder-preview/pages/sph?id=AbCdEf123456"] {
            XCTAssertEqual(VideoLinkParser.parse(url)?.id, "AbCdEf123456")
            do {
                _ = try await env.service.resolve(input: url)
                XCTFail("视频号分享页不应返回封面")
            } catch let error as VideoParseError {
                XCTAssertEqual(error.kind, .unsupported)
                XCTAssertTrue(error.message.contains("直链"))
            }
        }
        let finder = "https://finder.video.qq.com/251/20302/stodownload?encfilekey=a%2Bb&amp;token=xyz&amp;sign=%2Fabc+def"
        for (url, ext) in [(finder, "mp4"), ("https://mpvideo.qpic.cn/a/1", "mp4"),
                           ("https://mmbiz.qpic.cn/sz_mmbiz_png/abc/0?wx_fmt=png", "png")] {
            guard case .video(let result) = try await env.service.resolve(input: url) else { return XCTFail() }
            let media = try XCTUnwrap(result.medias.first)
            XCTAssertTrue(media.fileName.hasSuffix(".\(ext)"))
            XCTAssertEqual(media.url, url.replacingOccurrences(of: "&amp;", with: "&"))
            XCTAssertEqual(media.headers["Referer"], url == finder ? "https://channels.weixin.qq.com/" : "https://mp.weixin.qq.com/")
            XCTAssertNil(media.headers["Cookie"])
            XCTAssertNil(ResolveHistoryRecord.make(link: url))
        }
        XCTAssertTrue(try env.db.fetchHistory().isEmpty)
    }

    func testWeChatArticleCoversImagesAndEmbeddedVideo() async throws {
        let env = try makeEnv()
        PlatformMockURLProtocol.setHandler { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertTrue(request.value(forHTTPHeaderField: "User-Agent")?.contains("Mobile") == true)
            return Self.htmlResponse("""
            <script>
            var msg_title = '示例 &amp; 文章'; var nickname = "作者"; var ct = '1780000000';
            var msg_cdn_url = "https://mmbiz.qpic.cn/wide/640?wx_fmt=jpeg";
            window.cgiDataNew = {cdn_url_235_1: '', cdn_url_1_1: 'https://mmbiz.qpic.cn/square/0?wx_fmt=gif',
                picture_page_info_list: [{cdn_url: 'https://mmbiz.qpic.cn/ignored/0'}] };
            </script>
            <div id="js_content"><img data-src="'.concat(r,'"/>
            <img data-src="http://mmbiz.qpic.cn/body/750?wx_fmt=png&amp;x=1" />
            <img data-src="https://mmbiz.qpic.cn/body/0?wx_fmt=png&amp;x=1" />
            <img data-src='https://mmbiz.qpic.cn/wide/0?wx_fmt=jpeg'/>
            <video src="https://mpvideo.qpic.cn/movie?one=1&amp;two=2"></video>
            </div>
            """)
        }
        let url = "https://mp.weixin.qq.com/s/RVRo0sOLJMMc56NB4_c-gQ"
        guard case .video(let result) = try await env.service.resolve(input: url) else { return XCTFail() }
        XCTAssertEqual(result.title, "示例 & 文章")
        XCTAssertEqual(result.author, "作者")
        XCTAssertEqual(result.timestampSeconds, 1780000000)
        XCTAssertEqual(result.medias.map(\.url), [
            "https://mmbiz.qpic.cn/wide/0?wx_fmt=jpeg", "https://mmbiz.qpic.cn/square/0?wx_fmt=gif",
            "https://mmbiz.qpic.cn/body/0?wx_fmt=png&x=1", "https://mpvideo.qpic.cn/movie?one=1&two=2"
        ])
        XCTAssertEqual(result.medias.map { ($0.fileName as NSString).pathExtension }, ["jpg", "gif", "png", "mp4"])
        XCTAssertEqual(result.medias.last?.kind, .video)
        XCTAssertTrue(MediaNaming.folderName(for: result).hasPrefix("wx_"))
        XCTAssertEqual(try env.db.fetchHistory().map(\.link), [url])
    }

    func testWeChatPictureMessageFallbackAndEmptyPage() async throws {
        let env = try makeEnv()
        let html = LockedBox("""
        <script>window.cgiDataNew = { picture_page_info_list: [
          {cdn_url: 'https://mmbiz.qpic.cn/one/1080?wx_fmt=webp'}, {cdn_url: 'https://mmbiz.qpic.cn/two/0'}
        ], watermark_info: {cdn_url: 'https://mmbiz.qpic.cn/WATERMARKED/0'} };</script>
        """)
        PlatformMockURLProtocol.setHandler { _ in Self.htmlResponse(html.get()) }
        let url = "https://mp.weixin.qq.com/s?__biz=abc==&mid=123&idx=1&sn=abc"
        guard case .video(let gallery) = try await env.service.resolve(input: url) else { return XCTFail() }
        XCTAssertTrue(gallery.isImageNote)
        XCTAssertEqual(gallery.medias.map(\.url), ["https://mmbiz.qpic.cn/one/0?wx_fmt=webp", "https://mmbiz.qpic.cn/two/0"])
        html.set(#"<meta property="og:title" content="备用标题"><img src="https://mmbiz.qpic.cn/fallback/640?wx_fmt=jpeg">"#)
        guard case .video(let fallback) = try await env.service.resolve(input: url) else { return XCTFail() }
        XCTAssertEqual(fallback.title, "备用标题")
        XCTAssertEqual(fallback.medias.first?.url, "https://mmbiz.qpic.cn/fallback/0?wx_fmt=jpeg")
        html.set("<html>纯文字</html>")
        do {
            _ = try await env.service.resolve(input: url)
            XCTFail("纯文字文章不应产生下载项")
        } catch let error as VideoParseError { XCTAssertEqual(error.kind, .unsupported) }
    }

    func testLanzouLastNonEmptyVariable() throws {
        let adapter = try makeEnv().service.lanzouAdapter
        let html = "var isngis=''; let isngis='v1'; isngis=\"v2\"; isngis=''; var postsign='c'; $sign='secret';"
        XCTAssertEqual(adapter.jsVar(in: html, name: "isngis"), "v2")
        XCTAssertNil(adapter.jsVar(in: html, name: "sign"))
        XCTAssertEqual(adapter.jsVar(in: html, name: "$sign"), "secret")
        XCTAssertNil(adapter.jsVar(in: "var sign='';", name: "sign"))
        XCTAssertEqual(adapter.jsVar(in: "var wp_sign='abc123';", name: "wp_sign"), "abc123")
    }
}

extension PlatformMockTests {
    func testBilibiliPartsKeepOriginalNumbersAndFallbackPerPart() async throws {
        let env = try makeEnv()
        _ = try env.accountStore.saveVideoAccount(platform: .bilibili, cookie: "SESSDATA=test", nickname: "测试")
        let requests = LockedBox<[String]>([])
        PlatformMockURLProtocol.setHandler { request in
            let url = try XCTUnwrap(request.url)
            if url.path.hasSuffix("view") {
                return Self.jsonResponse(["code": 0, "data": ["bvid": "BV1xx411c7mD", "title": "演示", "cid": 999, "pages": [
                    ["cid": 10, "page": 1, "part": "序/章"], ["cid": 20, "page": 2],
                    ["cid": "30", "part": "第三节"], ["cid": 0]
                ]]])
            }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            let cid = try XCTUnwrap(query?.first { $0.name == "cid" }?.value)
            let dash = query?.contains { $0.name == "fnval" && $0.value == "4048" } == true
            requests.withLock { $0.append(cid + (dash ? "dash" : "file")) }
            if cid == "10" && dash {
                return Self.jsonResponse(["code": 0, "data": ["dash": [
                    "video": [["id": 80, "baseUrl": "http://cdn.test/video.m4s"]],
                    "audio": [["id": 30280, "base_url": "https://cdn.test/audio.m4s"]]
                ]]])
            }
            if cid == "30" && !dash {
                return Self.jsonResponse(["code": 0, "data": ["quality": 64, "durl": [["url": "https://cdn.test/3.mp4"]]]])
            }
            return Self.jsonResponse(["code": -1, "message": "不可播放"])
        }
        guard case .video(let result) = try await env.service.resolve(input: "https://www.bilibili.com/zh-Hant/video/av77?p=3") else { return XCTFail() }
        XCTAssertEqual(requests.get(), ["10dash", "20dash", "20file", "30dash", "30file"])
        XCTAssertEqual(result.medias.map(\.fileName), ["演示_P1_序_章.mp4", "演示_P3_第三节.mp4"])
        XCTAssertEqual(result.medias.map(\.audioUrl), ["https://cdn.test/audio.m4s", ""])
        XCTAssertEqual(result.medias.map(\.quality), ["DASH 1080P", "720P"])
        XCTAssertEqual(result.medias.first?.audioHeaders["Cookie"], "SESSDATA=test")
        XCTAssertTrue(result.notice?.contains("P2") == true)
        XCTAssertTrue(MediaNaming.detailed(result: result).medias.last?.fileName.contains("_P3_第三节") == true)
        XCTAssertEqual(try env.db.fetchHistory().first?.link, "https://www.bilibili.com/video/BV1xx411c7mD")
    }

    func testBilibiliAllPartsFailedKeepsFirstReason() async throws {
        let env = try makeEnv()
        PlatformMockURLProtocol.setHandler { request in
            if request.url?.path.hasSuffix("view") == true {
                return Self.jsonResponse(["code": 0, "data": ["bvid": "BV1xx411c7mD", "pages": [["cid": 22], ["cid": 23]]]])
            }
            let query = request.url?.query ?? ""
            XCTAssertTrue(query.contains("fnval=1&"))
            return Self.jsonResponse(["code": -1, "message": query.contains("cid=22") ? "首个错误" : "后续错误"])
        }
        do {
            _ = try await env.service.resolve(input: "https://www.bilibili.com/video/BV1xx411c7mD")
            XCTFail()
        } catch {
            XCTAssertEqual(error.localizedDescription, "首个错误")
        }
        XCTAssertTrue(try env.db.fetchHistory().isEmpty)
    }

    func testXhsAllStreamQualitiesInExploreAndDiscovery() async throws {
        let env = try makeEnv()
        let discovery = LockedBox(false)
        PlatformMockURLProtocol.setHandler { request in
            let note = """
            {"title":"作品","video":{"media":{"stream":{
             "h265":[{"masterUrl":"http://v.test/a","height":720},{"masterUrl":"https://v.test/b","height":1080}],
             "h264":[{"master_url":"https://v.test/c","height":"1080"},{"masterUrl":"https://v.test/a","height":720},
                     {"masterUrl":"https://v.test/d","height":1080}],
             "av1":[{"masterUrl":""},{"masterUrl":"https://v.test/e","height":9000}],
             "h266":[{"masterUrl":"https://v.test/f","height":2160}]
            }}}}
            """
            if request.url?.path.contains("explore") == true {
                if discovery.get() { return Self.htmlResponse("<html></html>") }
                return Self.htmlResponse("<script>window.__INITIAL_STATE__={\"note\":{\"noteDetailMap\":{\"1234567890\":{\"note\":\(note)}}}};</script>")
            }
            return Self.htmlResponse("<script>window.__INITIAL_STATE__={\"noteData\":{\"data\":{\"noteData\":\(note)}}};</script>")
        }
        for fallback in [false, true] {
            discovery.set(fallback)
            guard case .video(let result) = try await env.service.resolve(input: "https://www.xiaohongshu.com/explore/1234567890") else { return XCTFail() }
            XCTAssertTrue(result.hasQualityOptions)
            XCTAssertEqual(result.medias.map(\.quality), ["2160P", "1080P · H.265", "1080P · H.264", "1080P · H.264 (2)", "720P", "AV1"])
            XCTAssertEqual(result.medias.first?.fileName, "作品.mp4")
            XCTAssertEqual(result.medias.first?.url, "https://v.test/f")
            XCTAssertEqual(result.medias[1].fileName, "作品_1080P_H265.mp4")
            XCTAssertEqual(Set(result.medias.map(\.fileName)).count, 6)
            XCTAssertEqual(Set(MediaNaming.detailed(result: result).medias.map(\.fileName)).count, 6)
            XCTAssertEqual(try env.db.fetchHistory().first?.detail, "1 个视频 · 6 种画质")
        }
    }
}
