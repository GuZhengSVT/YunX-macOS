// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (BaiduP2pProto.kt / BaiduP2pAddressPolicy.kt / BaiduDownloadCrypto.kt)

import CommonCrypto
import Foundation
import YunXCore

struct BaiduPeer: Sendable {
    let address: UInt32
    let port: UInt16
    let ranges: [Range<Int64>]

    var endpoint: String {
        let ip = [24, 16, 8, 0].map { String((address >> $0) & 255) }.joined(separator: ".")
        return "\(ip):\(port)"
    }

    // 节点来自未认证的发现服务。只接受规范公网 IPv4，禁止主机名、重定向和本地地址。
    var isPublic: Bool {
        let a = address >> 24, b = (address >> 16) & 255, c = (address >> 8) & 255
        guard port != 0, a > 0, a < 224, a != 10, a != 127 else { return false }
        switch (a, b, c) {
        case (100, 64...127, _), (169, 254, _), (172, 16...31, _),
             (192, 0, 0), (192, 0, 2), (192, 88, 99), (192, 168, _),
             (198, 18...19, _), (198, 51, 100), (203, 0, 113): return false
        default: return true
        }
    }

    func covers(_ range: Range<Int64>) -> Bool {
        guard range.lowerBound >= 0, !range.isEmpty else { return false }
        let block: Int64 = 2 * 1024 * 1024
        return ranges.contains {
            $0.contains(range.lowerBound / block) && $0.contains((range.upperBound - 1) / block)
        }
    }
}

enum BaiduPeerProtocol {
    static let requestCode: UInt32 = 0x00100008
    static let responseCode: UInt32 = 0x00100009
    static let invalid = YunXError.network("百度 P2P 响应无效")

    static func query(plan: BaiduP2PPlan, peerID: Data, timestamp: Int64, sequence: Int64) throws -> Data {
        guard let user = Int64(plan.uid), user > 0 else { throw invalid }
        let logID = (timestamp & 0x7ffffffffff) * 1000 + (sequence & 0xfffff)
        var header = ProtoWriter()
        header.integer(1, 2)
        header.integer(2, Int64(requestCode))
        header.bytes(3, peerID)
        header.integer(4, sequence)
        header.integer(5, logID)
        header.string(7, BaiduP2PPlan.sdkVersion)
        header.integer(8, 1)
        header.integer(9, user)
        var message = ProtoWriter()
        message.bytes(1, header.data)
        message.bytes(2, HashAndCipher.dataFromHex(plan.fgid) ?? Data(plan.fgid.utf8))
        message.integer(3, plan.fileSize)
        message.integer(4, 0)
        message.integer(5, 0) // 不声明上传能力
        message.integer(6, 0)
        message.integer(7, 2)
        message.integer(8, 0)
        message.integer(9, 1)
        message.integer(10, 1)
        message.integer(14, 1)
        return try packet(message.data, code: requestCode, timestamp: timestamp, logID: logID)
    }

    static func packet(_ data: Data, code: UInt32, timestamp: Int64, logID: Int64) throws -> Data {
        var body = Data()
        func appendBE(_ n: UInt32) { withUnsafeBytes(of: n.bigEndian) { body.append(contentsOf: $0) } }
        appendBE(UInt32(truncatingIfNeeded: timestamp))
        appendBE(code)
        let key = HashAndCipher.md5Data(body)
        let encrypted = try HashAndCipher.aesCrypt(data: data, key: key, iv: nil, encrypt: true, ecb: true)
        body.append(contentsOf: [1, 10, 30, 3, 0, 20, 242, 0])
        withUnsafeBytes(of: logID.littleEndian) { body.append(contentsOf: $0) }
        appendBE(UInt32(encrypted.count))
        body.append(encrypted)
        return withUnsafeBytes(of: HashAndCipher.crc32(body).bigEndian) { Data($0) } + body
    }

    static func peers(from packet: Data, fileSize: Int64) throws -> [BaiduPeer] {
        guard (32...2_097_152).contains(packet.count) else { throw invalid }
        func read(_ offset: Int) -> UInt32 {
            packet.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        guard read(8) == responseCode, read(28) == packet.count - 32,
              read(0) == HashAndCipher.crc32(packet.dropFirst(4)) else { throw invalid }
        let payload = Data(packet.dropFirst(32))
        let message: Data
        switch packet[packet.startIndex + 12] {
        case 0: message = payload
        case 1:
            let key = HashAndCipher.md5Data(packet.dropFirst(4).prefix(8))
            message = try HashAndCipher.aesCrypt(data: payload, key: key, iv: nil, encrypt: false, ecb: true)
        default: throw invalid
        }

        let root = try ProtoFields(message)
        guard root.numbers[2] == 0, (root.numbers[4] ?? 0) == 0 || root.numbers[4] == fileSize else { throw invalid }
        return try (root.blocks[6] ?? []).prefix(256).compactMap { bytes in
            let peer = try ProtoFields(bytes)
            guard let address = UInt32(exactly: peer.numbers[2] ?? -1),
                  let port = [peer.numbers[6], peer.numbers[4]].compactMap({ UInt16(exactly: $0 ?? -1) }).first(where: { $0 > 0 })
            else { return nil }
            let ranges = try (peer.blocks[14] ?? []).prefix(1024).compactMap { data -> Range<Int64>? in
                let fields = try ProtoFields(data)
                guard let start = fields.numbers[1], let end = fields.numbers[2], start >= 0, end > start else { return nil }
                return start..<end
            }
            let node = BaiduPeer(address: address, port: port, ranges: ranges)
            return node.isPublic && !ranges.isEmpty ? node : nil
        }
    }

    static func request(plan: BaiduP2PPlan, range: Range<Int64>) -> Data {
        var message = ProtoWriter()
        message.string(1, plan.fgid)
        message.string(2, plan.uid)
        message.integer(3, range.lowerBound)
        message.integer(4, range.upperBound - range.lowerBound)
        message.integer(5, 1)
        message.integer(6, 0)
        message.string(8, plan.uid)
        message.integer(9, 9)
        message.string(10, plan.devuid)
        message.string(11, BaiduP2PPlan.userAgent)
        message.string(14, "personal")
        message.string(15, plan.deviceId)
        message.integer(16, plan.localTime)
        message.integer(17, plan.serverTime)
        message.integer(18, Int64(Date().timeIntervalSince1970))
        message.string(21, "250528")
        message.integer(22, 0)
        message.integer(23, plan.sl)
        message.integer(24, plan.fsl)
        return message.data
    }

    static func decode(_ data: Data, key: BaiduP2PPlan.SliceKey, offset: Int64) throws -> Data {
        let size = key.sliceSize
        guard (16...1_048_576).contains(size), offset >= 0, offset % Int64(size) == 0 else { throw invalid }
        var plain = Data(count: data.count)
        try plain.withUnsafeMutableBytes { output in
            try data.withUnsafeBytes { input in
                for start in stride(from: 0, to: data.count, by: size) {
                    let index = String(offset / Int64(size) + Int64(start / size))
                    let aesKey = HashAndCipher.sha256Data(Data((key.key + index).utf8))
                    let iv = HashAndCipher.sha256Data(Data((key.iv + index).utf8)).prefix(16)
                    var cryptor: CCCryptorRef?
                    let code = aesKey.withUnsafeBytes { k in
                        iv.withUnsafeBytes { counter in
                            CCCryptorCreateWithMode(CCOperation(kCCDecrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                                                    CCPadding(ccNoPadding), counter.baseAddress, k.baseAddress, k.count,
                                                    nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
                        }
                    }
                    guard code == kCCSuccess, let cryptor else { throw invalid }
                    defer { CCCryptorRelease(cryptor) }
                    let count = min(size, data.count - start)
                    var written = 0
                    guard CCCryptorUpdate(cryptor, input.baseAddress?.advanced(by: start), count,
                                          output.baseAddress?.advanced(by: start), count, &written) == kCCSuccess,
                          written == count else { throw invalid }
                }
            }
        }
        return plain
    }
}

private struct ProtoWriter {
    var data = Data()

    mutating func varint(_ value: UInt64) {
        var n = value
        while n >= 128 {
            data.append(UInt8(n & 127) | 128)
            n >>= 7
        }
        data.append(UInt8(n))
    }

    mutating func integer(_ field: UInt64, _ n: Int64) {
        varint(field << 3)
        varint(UInt64(bitPattern: n))
    }

    mutating func bytes(_ field: UInt64, _ bytes: Data) {
        varint((field << 3) | 2)
        varint(UInt64(bytes.count))
        data.append(bytes)
    }

    mutating func string(_ field: UInt64, _ text: String) { bytes(field, Data(text.utf8)) }
}

private struct ProtoFields {
    var numbers = [UInt64: Int64]()
    var blocks = [UInt64: [Data]]()

    init(_ data: Data) throws {
        var cursor = data.startIndex
        let invalid = BaiduPeerProtocol.invalid
        func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard cursor < data.endIndex else { throw invalid }
                let byte = data[cursor]
                cursor += 1
                guard shift < 63 || byte < 2 else { throw invalid }
                value |= UInt64(byte & 127) << shift
                if byte < 128 { return value }
            }
            throw invalid
        }
        var count = 0
        while cursor < data.endIndex {
            let tag = try varint(), field = tag >> 3
            count += 1
            guard field > 0, field <= 0x1fffffff, count <= 16_384 else { throw invalid }
            switch tag & 7 {
            case 0: numbers[field] = Int64(bitPattern: try varint())
            case 1, 5:
                cursor += (tag & 7) == 1 ? 8 : 4
                guard cursor <= data.endIndex else { throw invalid }
            case 2:
                let length = try varint()
                guard length <= UInt64(data.endIndex - cursor) else { throw invalid }
                blocks[field, default: []].append(data[cursor..<(cursor + Int(length))])
                cursor += Int(length)
            default: throw invalid
            }
        }
    }
}
