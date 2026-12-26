import Foundation
import XCTest
@testable import YunXCore
@testable import YunXEngine
@testable import YunXPlatforms

final class BaiduDownloadTests: XCTestCase {
    func testPanCookiePrecedenceAndIncompleteAccounts() throws {
        func cookie(_ name: String, _ value: String, _ domain: String) -> HTTPCookie {
            HTTPCookie(properties: [.name: name, .value: value, .domain: domain, .path: "/"])!
        }
        var cookies = [cookie("BDUSS", "id", ".baidu.com"), cookie("STOKEN", "wrong", "passport.baidu.com"),
                       cookie("STOKEN", "root", ".baidu.com"), cookie("BDUSS", "other", "otherbaidu.com")]
        XCTAssertFalse(BaiduCookie.isComplete(BaiduCookie.header(from: cookies)))
        cookies.append(cookie("STOKEN", "good", "pan.baidu.com"))
        XCTAssertEqual(BaiduCookie.header(from: cookies), "BDUSS=id; STOKEN=good")
        XCTAssertEqual(BaiduCookie.sanitize("Cookie: STOKEN=t==; undefined; STOKEN=wrong; X=null; BDUSS=id\nbad key=a; bad=c\u{01}"),
                       "BDUSS=id; STOKEN=t==")
        XCTAssertFalse(BaiduAdapter.isValidCookieShape("BDUSS=abc; STOKEN=undefined"))
        XCTAssertFalse(BaiduAdapter.isValidCookieShape("MYBDUSS=abc; STOKEN=t"))
        let secrets = InMemorySecretStore()
        let store = AccountStore(database: try YunXDatabase(path: ":memory:"), secretStore: secrets)
        let a = try store.saveCloudAccount(platform: .baidu, credentials: .init(cookie: "BDUSS=one; STOKEN=t"), nickname: "A")
        let b = try store.saveCloudAccount(platform: .baidu, credentials: .init(cookie: "BDUSS=two; STOKEN=y"), nickname: "B", newAccount: true)
        try secrets.writeCodable(CloudAccountCredentials(cookie: "BDUSS=old"), forKey: "cloud:baidu:\(a.id)")
        XCTAssertEqual(try store.activeCloudAccount(for: .baidu)?.id, b.id)
        XCTAssertThrowsError(try store.saveCloudAccount(platform: .baidu, credentials: .init(cookie: "BDUSS=bad"), nickname: "C"))
        let replaced = try store.saveCloudAccount(platform: .baidu, credentials: .init(cookie: "STOKEN=ok; BDUSS=ok"), nickname: "D")
        XCTAssertEqual(replaced.id, a.id)
        XCTAssertEqual(replaced.credentials.cookie, "BDUSS=ok; STOKEN=ok")
    }

    func testAuthenticatedRequestAndCDNSelection() throws {
        let identity = try BaiduDownloadRequest.Identity(uid: "33344455", bduss: "test", uinfo: "YWJjZA==")
        XCTAssertEqual(identity.sessionKey.count, 4)
        func request(_ time: Int64) throws -> URL {
            try BaiduDownloadRequest(path: "/a &b+测试~", bduss: "test", identity: identity, time: time).url
        }
        let first = try request(123)
        XCTAssertTrue(first.absoluteString.contains("path=%2Fa+%26b%2B%E6%B5%8B%E8%AF%95%7E"))
        XCTAssertNotEqual(try request(124), first)
        XCTAssertFalse(first.absoluteString.contains("test"))
        XCTAssertTrue(first.absoluteString.contains("&psign="))
        XCTAssertThrowsError(try BaiduDownloadRequest.Identity(uid: "", bduss: "sample", uinfo: nil))
        let urls = BaiduDownloadRequest.cdnURLs(["urls": [
            ["url": "http://appall.baidu.com/insecure", "encrypt": 0],
            ["url": "https://appall.baidupcs.com/no-flag"],
            ["url": "https://appall.baidupcs.com/encrypted", "encrypt": 1],
            ["url": "https://baidu.com.invalid/foreign", "encrypt": 0],
            ["url": "https://bad@baidu.com/path", "encrypt": 0],
            ["url": "https://appall.baidupcs.com/b", "encrypt": "0", "rank": 8],
            ["url": "https://appall.baidupcs.com/a", "encrypt": 0, "rank": 2]
        ]])
        XCTAssertEqual(urls, ["https://appall.baidupcs.com/a", "https://appall.baidupcs.com/b"])
        XCTAssertFalse(BaiduAdapter.isTransferredFile("/YunX临时转存/", in: "/YunX临时转存"))
        XCTAssertFalse(BaiduAdapter.isTransferredFile("/other/test.bin", in: "/YunX临时转存"))
        XCTAssertFalse(BaiduAdapter.isTransferredFile("/YunX临时转存", in: "/"))
        XCTAssertTrue(BaiduAdapter.isTransferredFile("/YunX临时转存/a.zip", in: "/YunX临时转存"))
    }

    func testPeerAddressesPacketIntegrityAndSlices() throws {
        for address: UInt32 in [0, 0x0a010203, 0x64400001, 0x7f000001, 0xa9fea9fe, 0xac100001, 0xc0a80001,
                                0xc0000201, 0xc6120001, 0xcb007101, 0xe0000001, 0xffffffff] {
            XCTAssertFalse(BaiduPeer(address: address, port: 8080, ranges: []).isPublic)
        }
        let publicPeer = BaiduPeer(address: 0x08080808, port: 80, ranges: [1..<3])
        XCTAssertTrue(publicPeer.isPublic)
        XCTAssertEqual(publicPeer.endpoint, "8.8.8.8:80")
        XCTAssertTrue(publicPeer.covers(2_097_152..<6_291_456))
        XCTAssertFalse(publicPeer.covers(2_097_152..<6_291_457))
        let payload = Data([16, 0, 50, 14, 16, 129, 128, 128, 248, 7, 48, 80, 114, 4, 8, 0, 16, 1])
        var packet = try BaiduPeerProtocol.packet(payload, code: BaiduPeerProtocol.responseCode, timestamp: 1, logID: 2)
        XCTAssertTrue(try BaiduPeerProtocol.peers(from: packet, fileSize: 3).isEmpty)
        packet[20] ^= 1
        XCTAssertThrowsError(try BaiduPeerProtocol.peers(from: packet, fileSize: 3))
        let invalid = try BaiduPeerProtocol.packet(Data([16, 0, 50, 127]), code: BaiduPeerProtocol.responseCode, timestamp: 1, logID: 3)
        XCTAssertThrowsError(try BaiduPeerProtocol.peers(from: invalid, fileSize: 3))
        let key = try XCTUnwrap(BaiduP2PPlan.SliceKey(key: String(repeating: "a", count: 64),
                                                    iv: String(repeating: "b", count: 64), version: 1, sliceSize: 8192))
        // 独立生成的 AES-CTR 测试向量，覆盖非零起点和跨片边界。
        let data = try BaiduPeerProtocol.decode(Data(repeating: 0, count: 8208), key: key, offset: 8192)
        XCTAssertEqual(HashAndCipher.hexLower(data.prefix(16)), "f0639b4e82720822ca9118cdc604cfc5")
        XCTAssertEqual(HashAndCipher.hexLower(data.suffix(16)), "c4768a5e16c04e9717812d52301bc47e")
        XCTAssertThrowsError(try BaiduPeerProtocol.decode(Data([1]), key: key, offset: 1))
    }

    func testP2PIsOptInAndSettingsBounded() {
        let name = "YunX.test.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsStore(defaults: defaults)
        XCTAssertFalse(settings.baiduP2P.enabled)
        settings.baiduP2P.workers = 1000
        settings.baiduP2P.slowSeconds = -5
        settings.baiduP2P.minimumRemainingKiB = -1
        settings.baiduP2P.slowKiBps = Int.max
        XCTAssertEqual(settings.baiduP2P.workers, 32)
        XCTAssertEqual(settings.baiduP2P.slowSeconds, 1)
        XCTAssertEqual(settings.baiduP2P.minimumRemainingKiB, 0)
        XCTAssertEqual(settings.baiduP2P.slowKiBps, 1_048_576)
    }
}
