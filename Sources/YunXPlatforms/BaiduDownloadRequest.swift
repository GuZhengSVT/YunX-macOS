// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (BaiduApi.kt / BaiduDownloadCrypto.kt)

import CommonCrypto
import Foundation
import YunXCore
import YunXEngine

struct BaiduDownloadRequest: Sendable {
    struct Identity: Sendable {
        let uid: String
        let devuid: String
        let deviceId: String
        let sessionKey: Data

        init(uid: String, bduss: String, uinfo: String?) throws {
            guard let user = UInt64(uid), user > 0, !bduss.isEmpty else {
                throw YunXError.authExpired("无法确认百度网盘账号，请重新登录")
            }
            self.uid = uid
            let digest = HashAndCipher.sha256Data(Data("yunx|download|\(bduss)".utf8))
            devuid = HashAndCipher.hexUpper(digest.prefix(16))
            let numeric = digest.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            deviceId = String(max(1, numeric & UInt64(Int64.max)))
            guard let uinfo, let encoded = HashAndCipher.base64UrlDecode(uinfo), !encoded.isEmpty else {
                sessionKey = Data()
                return
            }
            let key = Data(uid.utf8)
            var decoded = Data(count: encoded.count)
            var count = 0
            let status = decoded.withUnsafeMutableBytes { out in
                encoded.withUnsafeBytes { input in
                    key.withUnsafeBytes { k in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmRC4), 0,
                                k.baseAddress, k.count, nil, input.baseAddress, input.count,
                                out.baseAddress, out.count, &count)
                    }
                }
            }
            sessionKey = status == kCCSuccess ? decoded.prefix(count) : Data()
        }
    }

    let identity: Identity
    let time: Int64
    let url: URL

    init(path: String, bduss: String, identity: Identity, time: Int64) throws {
        self.identity = identity
        self.time = time
        var material = Data((HashAndCipher.sha1Hex(bduss) + identity.uid).utf8)
        material.append(identity.sessionKey)
        material.append(Data("\(time)\(identity.devuid)".utf8))

        // 取链端点使用 application/x-www-form-urlencoded，签名和最终请求共享同一份编码结果。
        let escaped = UploadSigning.escapeRFC3986(path)
            .replacingOccurrences(of: "%20", with: "+")
            .replacingOccurrences(of: "%2A", with: "*")
            .replacingOccurrences(of: "~", with: "%7E")
        let params = [
            "ant": "1", "app_id": BaiduAdapter.appId, "channel": "00000000000000000000000040000001",
            "check_blue": "1", "clienttype": "9", "deviceid": identity.deviceId, "devuid": identity.devuid,
            "dpkg": "1", "dsize": "4194304", "dtype": "1", "eck": "1", "ehps": "1", "err_ver": "1.0",
            "es": "1", "esl": "1", "method": "locatedownload", "open_pflag": "0", "path": escaped,
            "rand": HashAndCipher.sha1Hex(material), "sd": "0", "time": String(time), "ver": "4.0",
            "version": BaiduP2PPlan.sdkVersion, "version_app": "8.9.7.101", "vip": "0"
        ].sorted { $0.key < $1.key }
        let inner = HashAndCipher.md5Hex(params.map(\.value).joined())
        let signature = HashAndCipher.md5Hex(inner + "P7Fs7XWt0G1G0ZqmSVAXfYqt4K87xWnz")
        let query = params.map { "\($0.key)=\($0.value)" }.joined(separator: "&")
        guard let url = URL(string: "https://d.pcs.baidu.com/rest/2.0/pcs/file?\(query)&psign=\(signature)") else {
            throw YunXError.invalidArgument("百度文件路径无效")
        }
        self.url = url
    }

    static func cdnURLs(_ json: [String: Any]) -> [String] {
        let items = json["urls"] as? [[String: Any]] ?? []
        var seen = Set<String>()
        let ranked = items.compactMap { item -> (String, Int)? in
            guard PlatformHelpers.jsonString(item["encrypt"]) == "0",
                  let url = item["url"] as? String, BaiduP2PPlan.isCDN(url) else { return nil }
            return (url, Int(PlatformHelpers.jsonString(item["rank"])) ?? Int.max)
        }.sorted { $0.1 < $1.1 }
        return Array(ranked.map(\.0).filter { seen.insert($0).inserted }.prefix(3))
    }

    func plan(json: [String: Any], fgid: String, size: Int64, urls: [String]) -> BaiduP2PPlan {
        var entries = json["encrypt_key_list"] as? [[String: Any]] ?? []
        if let primary = json["encrypt_key"] as? [String: Any] { entries.append(primary) }
        let keys = entries.compactMap { item -> BaiduP2PPlan.SliceKey? in
            guard (item["algorithm_mode"] as? String ?? "CTR").uppercased() == "CTR",
                  (item["padding"] as? String ?? "NoPadding").lowercased() == "nopadding",
                  (Int(PlatformHelpers.jsonString(item["algorithm_bit"])) ?? 256) == 256,
                  let key = item["key"] as? String, let iv = item["algorithm_iv"] as? String else { return nil }
            return .init(key: key, iv: iv, version: PlatformHelpers.jsonInt64(item["version"]),
                         sliceSize: Int(PlatformHelpers.jsonString(item["slice_size"])) ?? 8192)
        }
        return BaiduP2PPlan(
            fgid: fgid, uid: identity.uid, fileSize: size, devuid: identity.devuid, deviceId: identity.deviceId,
            localTime: time, serverTime: Int64(PlatformHelpers.jsonString(json["timestamp"])) ?? time,
            sl: Int64(PlatformHelpers.jsonString(json["sl"])) ?? 120,
            fsl: Int64(PlatformHelpers.jsonString(json["fsl"])) ?? -1, keys: keys, cdnURLs: urls
        )
    }
}
