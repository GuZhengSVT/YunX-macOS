// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (BaiduP2pSpec.kt / SettingsRepository.kt)

import Foundation

public struct BaiduP2PSettings: Equatable, Sendable {
    public var enabled = false
    public var workers = 8
    public var slowSeconds = 6
    public var slowKiBps = 128
    public var minimumRemainingKiB = 256

    public init() {}

    func clamped() -> Self {
        var value = self
        value.workers = min(32, max(1, workers))
        value.slowSeconds = min(120, max(1, slowSeconds))
        value.slowKiBps = min(1_048_576, max(1, slowKiBps))
        value.minimumRemainingKiB = min(4_194_304, max(0, minimumRemainingKiB))
        return value
    }
}

/// 任务快照与 HTTPS 直链分离，预览、复制和外部程序只接触直链。
public struct BaiduP2PPlan: Codable, Equatable, Sendable {
    public static let sdkVersion = "3.0.20.242"
    public static let userAgent = "netdisk;P2SP;3.0.20.242;netdisk;8.9.7.101;PC;PC-Windows;10.0.19045;WindowsBaiduYunGuanJia"

    public struct SliceKey: Codable, Equatable, Sendable {
        public let key: String
        public let iv: String
        public let version: Int64
        public let sliceSize: Int

        public init?(key: String, iv: String, version: Int64, sliceSize: Int) {
            guard key.utf8.count == 64, iv.utf8.count == 64,
                  key.allSatisfy(\.isHexDigit), iv.allSatisfy(\.isHexDigit),
                  (16...1_048_576).contains(sliceSize), 1_048_576 % sliceSize == 0 else { return nil }
            self.key = key
            self.iv = iv
            self.version = version
            self.sliceSize = sliceSize
        }
    }

    public let fgid: String
    public let uid: String
    public let fileSize: Int64
    public let devuid: String
    public let deviceId: String
    public let localTime: Int64
    public let serverTime: Int64
    public let sl: Int64
    public let fsl: Int64
    public let keys: [SliceKey]
    public let cdnURLs: [String]

    public init(fgid: String, uid: String, fileSize: Int64, devuid: String, deviceId: String,
                localTime: Int64, serverTime: Int64, sl: Int64, fsl: Int64, keys: [SliceKey], cdnURLs: [String]) {
        self.fgid = fgid
        self.uid = uid
        self.fileSize = fileSize
        self.devuid = devuid
        self.deviceId = deviceId
        self.localTime = localTime
        self.serverTime = serverTime
        self.sl = sl
        self.fsl = fsl
        self.keys = keys
        self.cdnURLs = cdnURLs
    }

    public static func isCDN(_ raw: String) -> Bool {
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, let host = url.host?.lowercased() else { return false }
        return host == "baidupcs.com" || host.hasSuffix(".baidupcs.com") || host.hasSuffix(".baidu.com")
    }
}
