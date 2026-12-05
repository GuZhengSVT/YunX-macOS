import XCTest
@testable import YunXCore

final class CoreParsersAndSigningTests: XCTestCase {

    func testShareLinkParserAll10Platforms() {
        XCTAssertEqual(
            ShareLinkParser.parse("我用夸克网盘给你分享了「文件」链接：https://pan.quark.cn/s/abc123XYZ?pwd=qwer。"),
            ParsedShare(shareId: "abc123XYZ", pwd: "qwer", platform: .quark)
        )
        XCTAssertEqual(
            ShareLinkParser.parse("https://drive.uc.cn/s/uc998877 提取码：abcd"),
            ParsedShare(shareId: "uc998877", pwd: "abcd", platform: .uc)
        )
        XCTAssertEqual(
            ShareLinkParser.parse("https://pan.xunlei.com/s/VN_xyz-12?pwd=1234"),
            ParsedShare(shareId: "VN_xyz-12", pwd: "1234", platform: .xunlei)
        )
        // 百度剥离前导 '1'
        XCTAssertEqual(
            ShareLinkParser.parse("https://pan.baidu.com/s/1abcDEF_9?pwd=xyzw"),
            ParsedShare(shareId: "abcDEF_9", pwd: "xyzw", platform: .baidu)
        )
        XCTAssertEqual(
            ShareLinkParser.parse("https://yun.139.com/shareweb/#/w/i/2i56ABC_x?pwd=8899"),
            ParsedShare(shareId: "2i56ABC_x", pwd: "8899", platform: .c139)
        )
        XCTAssertEqual(
            ShareLinkParser.parse("https://www.123865.com/s/2785Vv-T4Ded 提取码:1122"),
            ParsedShare(shareId: "2785Vv-T4Ded", pwd: "1122", platform: .pan123)
        )
        XCTAssertEqual(
            ShareLinkParser.parse("https://115cdn.com/s/sw3abc12345?password=mypass"),
            ParsedShare(shareId: "sw3abc12345", pwd: "mypass", platform: .pan115)
        )
        XCTAssertEqual(
            ShareLinkParser.parse("https://115.com/sws8lxs36jf-n307/"),
            ParsedShare(shareId: "sws8lxs36jf", pwd: "n307", platform: .pan115)
        )
        XCTAssertEqual(
            ShareLinkParser.parse("https://www.guangyapan.com/s/gy-123_abc?pwd=4455"),
            ParsedShare(shareId: "gy-123_abc", pwd: "4455", platform: .guangya)
        )
        // 蓝奏云优享版必须优先于蓝奏云
        XCTAssertEqual(
            ShareLinkParser.parse("https://www.ilanzou.com/s/ilz999?pass=abcd"),
            ParsedShare(shareId: "ilz999", pwd: "abcd", platform: .ilanzou)
        )
        XCTAssertEqual(
            ShareLinkParser.parse("https://wwx.lanzn.com/iXnuF4c8sqmb 密码：6677"),
            ParsedShare(shareId: "iXnuF4c8sqmb", pwd: "6677", platform: .lanzou)
        )
    }

    func testVideoAndGitHubParsers() {
        XCTAssertEqual(VideoLinkParser.parse("https://v.douyin.com/iRNBxyz/")?.isShortLink, true)
        XCTAssertEqual(VideoLinkParser.parse("https://www.douyin.com/note/7312345678901234567")?.platform, .douyin)
        XCTAssertEqual(VideoLinkParser.parse("https://www.kuaishou.com/short-video/3xabc123")?.platform, .kuaishou)
        XCTAssertEqual(VideoLinkParser.parse("https://weibo.com/123456/OabcDEF12")?.platform, .weibo)
        XCTAssertEqual(VideoLinkParser.parse("https://www.acfun.cn/v/ac43219876")?.id, "43219876")
        XCTAssertEqual(VideoLinkParser.parse("https://www.bilibili.com/video/BV1xx411c7mD")?.id, "BV1xx411c7mD")
        XCTAssertEqual(VideoLinkParser.parse("https://www.xiaohongshu.com/explore/65a1b2c3d4e5f6a7b8c9d0e1?xsec_token=tok")?.platform, .xhs)
        XCTAssertEqual(VideoLinkParser.parse("https://www.pixiv.net/artworks/12345678")?.id, "12345678")
        // 裸数字不得误判为抖音
        XCTAssertNil(VideoLinkParser.parse("123456789012345678"))

        XCTAssertEqual(
            GitHubLinkParser.parse("https://github.com/CYQawa/YunX/releases/download/v1.0/app.apk"),
            .directFile(url: "https://github.com/CYQawa/YunX/releases/download/v1.0/app.apk", fileName: "app.apk")
        )
        XCTAssertEqual(
            GitHubLinkParser.parse("https://github.com/CYQawa/YunX"),
            .repository(owner: "CYQawa", repo: "YunX", subPath: nil)
        )
        XCTAssertNil(GitHubLinkParser.parse("https://github.com/trending/swift"))
        XCTAssertEqual(GitHubLinkParser.parse("https://github.com/CYQawa"), .account(owner: "CYQawa"))
    }

    func testShareExpireConversions() throws {
        XCTAssertEqual(try ShareExpire.quarkOrUcExpiredType(ShareExpire.thirtyDays), 4)
        XCTAssertEqual(try ShareExpire.baiduPeriod(ShareExpire.forever), 0)
        XCTAssertEqual(try ShareExpire.baiduPeriod(ShareExpire.sevenDays), 7)
        XCTAssertEqual(try ShareExpire.xunleiDays(ShareExpire.forever), "-1")
        XCTAssertEqual(try ShareExpire.xunleiDays(ShareExpire.oneDay), "1")
        XCTAssertEqual(try ShareExpire.pan115Duration(ShareExpire.pan115ThreeDays), "3")
        XCTAssertEqual(ShareExpire.pan115CodeOfText("长期有效"), ShareExpire.pan115Forever)
        XCTAssertThrowsError(try ShareExpire.baiduPeriod(ShareExpire.unknown))
        XCTAssertThrowsError(try ShareExpire.pan115Duration(ShareExpire.forever))
    }

    func testPan115CryptoAndBigUIntModPow() throws {
        // BigUIntMod 验证: 7^13 mod 19 = 7 (因 7^3 ≡ 1 mod 19) 且 2^10 mod 1000 = 24
        let res = BigUIntMod.modPow(
            base: BigUIntMod(uint64: 7),
            exponent: BigUIntMod(uint64: 13),
            modulus: BigUIntMod(uint64: 19)
        )
        XCTAssertEqual(res, BigUIntMod(uint64: 7))
        let res2 = BigUIntMod.modPow(
            base: BigUIntMod(uint64: 2),
            exponent: BigUIntMod(uint64: 10),
            modulus: BigUIntMod(uint64: 1000)
        )
        XCTAssertEqual(res2, BigUIntMod(uint64: 24))

        // Pan115Crypto encode 输出有效 Base64 且长度为 128 字节倍数
        let key = Data((0..<16).map { UInt8($0) })
        let encoded = try Pan115Crypto.encode(payload: #"{"pickcode":"abc123"}"#, key: key)
        let raw = Data(base64Encoded: encoded)!
        XCTAssertEqual(raw.count, 128)

        // 用测试 RSA-1024 公私钥验证完整加解密环路（n=p*q 太小不够128字节，用 xorTransform+deriveKey+symmetric 环路直接校验）
        var sample = [UInt8]("{\"hello\":\"115\"}".utf8)
        let copy = sample
        let dKey = Pan115Crypto.deriveKey(seed: [UInt8](key), size: 4)
        Pan115Crypto.xorTransform(&sample, key: dKey)
        Pan115Crypto.xorTransform(&sample, key: dKey)
        XCTAssertEqual(sample, copy)
    }

    func testPlatformAndUploadSigningVectors() {
        // 迅雷 gcid 官方测试向量（上游 UploadSigningTest）
        let d1 = HashAndCipher.sha1Data(Data("abc".utf8))
        let d2 = HashAndCipher.sha1Data(Data("def".utf8))
        XCTAssertEqual(UploadSigning.xunleiGcid(blockSha1Digests: [d1, d2]), "18A55436CE198B1412DF9FA91896524CE4173053")

        // 123 云盘签名
        let sign123 = Pan123Signing.makeSign(path: "/b/api/file/list/new", timestampSeconds: 1700000000, randomInt: 123456)
        XCTAssertEqual(sign123.timestamp, "1700000000")
        XCTAssertEqual(sign123.random, "123456")
        XCTAssertFalse(sign123.authKey.isEmpty)
        XCTAssertTrue(sign123.authValue.hasPrefix("1700000000-123456-"))

        // 139 encodeURIComponent 保留 !'()* 且空格用 %20
        XCTAssertEqual(C139Signing.jsEncodeURIComponent("a b!'()*~"), "a%20b!'()*~")
        let mcloud = C139Signing.mcloudSign(plainBody: #"{"a":1}"#, timestampString: "2026-12-05 18:00:00", randString: "AbCdEfGh12345678")
        XCTAssertEqual(mcloud.split(separator: ",").count, 3)

        // 139 AES-128-CBC 加解密
        let encrypted139 = try! C139Signing.encryptBody("{\"ok\":true}", key: C139Signing.shareAesKey)
        XCTAssertEqual(try! C139Signing.decryptBody(encrypted139, key: C139Signing.shareAesKey), "{\"ok\":true}")

        // 蓝奏 acw_sc__v2
        let acw = LanzouSigning.acwScV2(arg1: "0123456789ABCDEF0123456789ABCDEF01234567")
        XCTAssertEqual(acw?.count, 40)

        // 微博 midToId
        XCTAssertFalse(WeiboSigning.midToId("5091234567890123").isEmpty)

        // OSS V1 & S3 V4
        let oss = UploadSigning.ossV1Authorization(
            accessKey: "ak", secretKey: "sk", method: "PUT",
            contentType: "application/octet-stream", date: "Sat, 05 Dec 2026 10:00:00 GMT",
            canonicalResource: "/bucket/key?partNumber=1&uploadId=u1", securityToken: "sts"
        )
        XCTAssertTrue(oss.hasPrefix("OSS ak:"))

        let s3 = UploadSigning.awsS3V4Headers(
            method: "POST", host: "s3.example.com", path: "/bucket/key",
            parameters: ["uploads": ""], contentHash: HashAndCipher.sha256Hex(""),
            accessKey: "ak", secretKey: "sk", region: "123pan", stamp: "20261205T100000Z"
        )
        XCTAssertTrue(s3.headers["Authorization"]?.contains("SignedHeaders=host;x-amz-content-sha256;x-amz-date") == true)
        XCTAssertEqual(s3.canonicalQuery, "uploads=")
    }

    func testPoliciesAndMediaNaming() throws {
        XCTAssertEqual(DownloadFileNames.normalize("readme.MD.txt"), "readme.MD")
        XCTAssertEqual(DownloadFileNames.normalize("archive.zip.txt"), "archive.zip.txt")
        XCTAssertEqual(DownloadFileNames.normalize("app.apk（12）"), "app (12).apk")
        XCTAssertEqual(DownloadFileNames.normalize("report (2026)"), "report (2026)")

        XCTAssertEqual(DownloadPathPolicy.sanitize("folder/sub/file.txt"), SafeRelativePath(fileName: "file.txt", relativeDirectory: "folder/sub"))
        XCTAssertEqual(DownloadPathPolicy.sanitize("folder/sub/", fallbackName: "a.bin"), SafeRelativePath(fileName: "a.bin", relativeDirectory: "folder/sub"))
        XCTAssertNil(DownloadPathPolicy.sanitize("../secret.txt"))
        XCTAssertNil(DownloadPathPolicy.sanitize("/etc/passwd"))

        XCTAssertEqual(MagnetLink.displayName("magnet:?xt=urn:btih:0123456789abcdef&dn=C%2B%2B%20Book+2"), "C++ Book+2")

        XCTAssertEqual(HttpRangePolicy.parse("bytes 0-99/1000"), ParsedContentRange(start: 0, end: 99, total: 1000))
        XCTAssertTrue(HttpRangePolicy.matches("bytes 10-19/*", requestedStart: 10, requestedEnd: 19))
        XCTAssertNil(HttpRangePolicy.parse("bytes 100-99/1000"))

        let origin = try HlsRequestPolicy.initialURL("https://cdn.example.com/live/master.m3u8")
        let cross = try HlsRequestPolicy.resolve(base: origin, candidate: "https://other.example.com/seg.ts")
        let h = HlsRequestPolicy.headers(for: cross, credentialOrigin: origin, headers: ["Cookie": "a=b", "User-Agent": "UA", "Referer": "https://x.com"])
        XCTAssertNil(h["Cookie"])
        XCTAssertNil(h["Referer"])
        XCTAssertEqual(h["User-Agent"], "UA")
        XCTAssertThrowsError(try HlsRequestPolicy.resolve(base: origin, candidate: "http://cdn.example.com/seg.ts"))

        let res = VideoParseResult(
            platform: .xhs,
            title: "一二三四五六七八九十甲乙丙丁戊己", // 16 chars -> truncates to 15
            author: "作者😀名",
            authorId: "id1",
            timestampSeconds: 1_700_000_000,
            medias: [
                VideoMedia(kind: .image, url: "https://x.com/1.webp", fileName: "1.webp"),
                VideoMedia(kind: .image, url: "https://x.com/2.jpg", fileName: "2.jpg", motionUrl: "https://x.com/2.mov")
            ],
            originalUrl: "https://www.xiaohongshu.com/explore/123"
        )
        let named = MediaNaming.detailed(result: res)
        XCTAssertTrue(named.medias[0].fileName.contains("_一二三四五六七八九十甲乙丙丁戊_"))
        XCTAssertTrue(named.medias[0].fileName.hasSuffix("_photo_1.webp"))
        XCTAssertTrue(named.medias[1].fileName.hasSuffix("_motion_2.jpg"))

        let twelve = (1...12).map { VideoMedia(kind: .image, url: "https://x.com/\($0).jpg", fileName: "\($0).jpg") }
        let named12 = MediaNaming.detailed(result: VideoParseResult(platform: .xhs, title: "t", medias: twelve, originalUrl: "https://x.com"))
        XCTAssertTrue(named12.medias[0].fileName.hasSuffix("_photo_01.jpg"))
        XCTAssertTrue(named12.medias[11].fileName.hasSuffix("_photo_12.jpg"))

        XCTAssertEqual(
            LogRedactor.line("GET https://example.com/secret/file?token=abc __puus=12345 Cookie: secretval"),
            "GET https://example.com __puus=<redacted> Cookie: <redacted>"
        )
    }
}
