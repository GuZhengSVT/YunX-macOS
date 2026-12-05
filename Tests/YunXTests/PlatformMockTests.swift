import CryptoKit
import Foundation
import XCTest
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
                return Self.jsonResponse([
                    "zt": 1,
                    "dom": "https://vip.d0.baidupan.com",
                    "url": "file_token_123"
                ])
            }
            if urlStr.contains("fn?shareiframe=1") {
                return Self.htmlResponse("""
                <script>
                $.ajax({
                  url: '/ajaxm.php?file=9988',
                  data: { 'action':'downprocess','signs':'ajaxdata','sign':'abc_sign_val','ves':1 }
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
                return Self.jsonResponse([
                    "errno": 0,
                    "list": [[
                        "fs_id": 889900,
                        "server_filename": "report.docx",
                        "path": "/report.docx",
                        "size": 102400,
                        "isdir": 0,
                        "server_mtime": 1760000100
                    ]]
                ])
            }
            if url.contains("yun.baidu.com/api/quota") {
                return Self.jsonResponse(["errno": 0, "used": 1024, "total": 20480])
            }
            return Self.jsonResponse(["errno": 0])
        }

        let files = try await env.service.baiduAdapter.listPersonalFiles(dirId: "/", account: acct)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].fname, "report.docx")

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
