// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (Pan115Crypto.kt)

import Foundation

/// 精简无依赖大整数模幂运算（支持 RSA-1024 加密/验签），避免引入第三方 BigInt 库
public struct BigUIntMod: Equatable, Sendable {
    /// Little-endian 32-bit limbs (allows clean 64-bit intermediate products without overflow)
    public var limbs: [UInt32]

    public init(_ limbs: [UInt32] = []) {
        var trimmed = limbs
        while let last = trimmed.last, last == 0 {
            trimmed.removeLast()
        }
        self.limbs = trimmed
    }

    public init(uint64: UInt64) {
        if uint64 == 0 {
            self.init([])
        } else {
            let low = UInt32(uint64 & 0xFFFFFFFF)
            let high = UInt32(uint64 >> 32)
            self.init(high == 0 ? [low] : [low, high])
        }
    }

    public init(bigEndianBytes data: Data) {
        var result = [UInt32]()
        let bytes = [UInt8](data)
        var i = bytes.count
        while i > 0 {
            var limb: UInt32 = 0
            let start = max(0, i - 4)
            for j in start..<i {
                limb = (limb << 8) | UInt32(bytes[j])
            }
            result.append(limb)
            i = start
        }
        self.init(result)
    }

    public func toFixedBigEndianBytes(length: Int) -> Data {
        var allBytes = [UInt8]()
        allBytes.reserveCapacity(limbs.count * 4)
        for limb in limbs {
            allBytes.append(UInt8(limb & 0xFF))
            allBytes.append(UInt8((limb >> 8) & 0xFF))
            allBytes.append(UInt8((limb >> 16) & 0xFF))
            allBytes.append(UInt8((limb >> 24) & 0xFF))
        }
        let bigEndian = Array(allBytes.reversed())
        if bigEndian.count == length {
            return Data(bigEndian)
        } else if bigEndian.count > length {
            return Data(bigEndian.suffix(length))
        } else {
            return Data(repeating: 0, count: length - bigEndian.count) + Data(bigEndian)
        }
    }

    public var bitCount: Int {
        guard let top = limbs.last else { return 0 }
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    public func bit(at index: Int) -> Bool {
        let limbIdx = index / 32
        guard limbIdx < limbs.count else { return false }
        return ((limbs[limbIdx] >> (index % 32)) & 1) != 0
    }

    public static func < (lhs: BigUIntMod, rhs: BigUIntMod) -> Bool {
        if lhs.limbs.count != rhs.limbs.count {
            return lhs.limbs.count < rhs.limbs.count
        }
        for i in stride(from: lhs.limbs.count - 1, through: 0, by: -1) {
            if lhs.limbs[i] != rhs.limbs[i] {
                return lhs.limbs[i] < rhs.limbs[i]
            }
        }
        return false
    }

    public static func - (lhs: BigUIntMod, rhs: BigUIntMod) -> BigUIntMod {
        var result = [UInt32](repeating: 0, count: lhs.limbs.count)
        var borrow: Int64 = 0
        for i in 0..<lhs.limbs.count {
            let a = Int64(lhs.limbs[i])
            let b = i < rhs.limbs.count ? Int64(rhs.limbs[i]) : 0
            var diff = a - b - borrow
            if diff < 0 {
                diff += (1 << 32)
                borrow = 1
            } else {
                borrow = 0
            }
            result[i] = UInt32(diff)
        }
        return BigUIntMod(result)
    }

    public static func * (lhs: BigUIntMod, rhs: BigUIntMod) -> BigUIntMod {
        if lhs.limbs.isEmpty || rhs.limbs.isEmpty { return BigUIntMod() }
        var result = [UInt32](repeating: 0, count: lhs.limbs.count + rhs.limbs.count)
        for i in 0..<lhs.limbs.count {
            var carry: UInt64 = 0
            let a = UInt64(lhs.limbs[i])
            for j in 0..<rhs.limbs.count {
                let prod = a * UInt64(rhs.limbs[j]) + UInt64(result[i + j]) + carry
                result[i + j] = UInt32(prod & 0xFFFFFFFF)
                carry = prod >> 32
            }
            result[i + rhs.limbs.count] = UInt32(carry)
        }
        return BigUIntMod(result)
    }

    private func shiftedLeftOneBit(settingLSB lsb: Bool) -> BigUIntMod {
        var out = [UInt32](repeating: 0, count: limbs.count + 1)
        var carry: UInt32 = lsb ? 1 : 0
        for i in 0..<limbs.count {
            let nextCarry = limbs[i] >> 31
            out[i] = (limbs[i] << 1) | carry
            carry = nextCarry
        }
        out[limbs.count] = carry
        return BigUIntMod(out)
    }

    public func modulo(_ modulus: BigUIntMod) -> BigUIntMod {
        if self < modulus { return self }
        var remainder = BigUIntMod()
        let totalBits = self.bitCount
        for i in stride(from: totalBits - 1, through: 0, by: -1) {
            remainder = remainder.shiftedLeftOneBit(settingLSB: self.bit(at: i))
            if !(remainder < modulus) {
                remainder = remainder - modulus
            }
        }
        return remainder
    }

    public static func modPow(base: BigUIntMod, exponent: BigUIntMod, modulus: BigUIntMod) -> BigUIntMod {
        var result = BigUIntMod(uint64: 1)
        var b = base.modulo(modulus)
        let bits = exponent.bitCount
        for i in 0..<bits {
            if exponent.bit(at: i) {
                result = (result * b).modulo(modulus)
            }
            if i + 1 < bits {
                b = (b * b).modulo(modulus)
            }
        }
        return result
    }
}

/// 115 电脑端下载接口（proapi.115.com/app/chrome/downurl）的加解密实现
public enum Pan115Crypto {
    private static let keyTable: [UInt8] = [
        0xf0, 0xe5, 0x69, 0xae, 0xbf, 0xdc, 0xbf, 0x8a,
        0x1a, 0x45, 0xe8, 0xbe, 0x7d, 0xa6, 0x73, 0xb8,
        0xde, 0x8f, 0xe7, 0xc4, 0x45, 0xda, 0x86, 0xc4,
        0x9b, 0x64, 0x8b, 0x14, 0x6a, 0xb4, 0xf1, 0xaa,
        0x38, 0x01, 0x35, 0x9e, 0x26, 0x69, 0x2c, 0x86,
        0x00, 0x6b, 0x4f, 0xa5, 0x36, 0x34, 0x62, 0xa6,
        0x2a, 0x96, 0x68, 0x18, 0xf2, 0x4a, 0xfd, 0xbd,
        0x6b, 0x97, 0x8f, 0x4d, 0x8f, 0x89, 0x13, 0xb7,
        0x6c, 0x8e, 0x93, 0xed, 0x0e, 0x0d, 0x48, 0x3e,
        0xd7, 0x2f, 0x88, 0xd8, 0xfe, 0xfe, 0x7e, 0x86,
        0x50, 0x95, 0x4f, 0xd1, 0xeb, 0x83, 0x26, 0x34,
        0xdb, 0x66, 0x7b, 0x9c, 0x7e, 0x9d, 0x7a, 0x81,
        0x32, 0xea, 0xb6, 0x33, 0xde, 0x3a, 0xa9, 0x59,
        0x34, 0x66, 0x3b, 0xaa, 0xba, 0x81, 0x60, 0x48,
        0xb9, 0xd5, 0x81, 0x9c, 0xf8, 0x6c, 0x84, 0x77,
        0xff, 0x54, 0x78, 0x26, 0x5f, 0xbe, 0xe8, 0x1e,
        0x36, 0x9f, 0x34, 0x80, 0x5c, 0x45, 0x2c, 0x9b,
        0x76, 0xd5, 0x1b, 0x8f, 0xcc, 0xc3, 0xb8, 0xf5
    ]

    private static let longKey: [UInt8] = [
        0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18, 0x4c, 0x01, 0x3f, 0x46
    ]

    private static let modulusHex =
        "8686980c0f5a24c4b9d43020cd2c22703ff3f450756529058b1cf88f09b86021" +
        "36477198a6e2683149659bd122c33592fdb5ad47944ad1ea4d36c6b172aad633" +
        "8c3bb6ac6227502d010993ac967d1aef00f0c8e038de2e4d3bc2ec368af2e9f1" +
        "0a6f1eda4f7262f136420c07c331b871bf139f74f3010e3c4fe57df3afb71683"

    public static let defaultModulus = BigUIntMod(bigEndianBytes: HashAndCipher.dataFromHex(modulusHex)!)
    public static let defaultExponent = BigUIntMod(uint64: 0x10001)

    private static let rsaEncodeBlock = 117
    private static let rsaBlock = 128

    public static func newKey() -> Data {
        HashAndCipher.randomBytes(count: 16)
    }

    public static func encode(
        payload: String,
        key: Data,
        exponent: BigUIntMod = defaultExponent,
        modulus: BigUIntMod = defaultModulus
    ) throws -> String {
        guard key.count == 16 else {
            throw YunXError.invalidArgument("115 下载协议密钥必须为 16 字节")
        }
        var body = [UInt8](payload.utf8)
        symmetricEncode(&body, key: [UInt8](key))
        var plain = [UInt8](key)
        plain.append(contentsOf: body)
        let encrypted = rsaEncrypt(plain, exponent: exponent, modulus: modulus)
        return encrypted.base64EncodedString()
    }

    public static func decode(
        data base64Text: String,
        key: Data,
        exponent: BigUIntMod = defaultExponent,
        modulus: BigUIntMod = defaultModulus
    ) throws -> String {
        guard key.count == 16 else {
            throw YunXError.invalidArgument("115 下载协议密钥必须为 16 字节")
        }
        let cleaned = base64Text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let raw = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters) else {
            throw YunXError.invalidArgument("115 下载响应 Base64 解码失败")
        }
        let decrypted = try rsaDecrypt(raw, exponent: exponent, modulus: modulus)
        guard decrypted.count > 16 else {
            throw YunXError.invalidArgument("115 下载响应长度不足")
        }
        let salt = Array(decrypted[0..<16])
        var body = Array(decrypted[16..<decrypted.count])
        symmetricDecode(&body, key: [UInt8](key), salt: salt)
        guard let json = String(bytes: body, encoding: .utf8) else {
            throw YunXError.invalidArgument("115 下载响应 UTF-8 解码失败")
        }
        return json
    }

    private static func symmetricEncode(_ data: inout [UInt8], key: [UInt8]) {
        xorTransform(&data, key: deriveKey(seed: key, size: 4))
        data.reverse()
        xorTransform(&data, key: longKey)
    }

    private static func symmetricDecode(_ data: inout [UInt8], key: [UInt8], salt: [UInt8]) {
        xorTransform(&data, key: deriveKey(seed: salt, size: 12))
        data.reverse()
        xorTransform(&data, key: deriveKey(seed: key, size: 4))
    }

    public static func deriveKey(seed: [UInt8], size: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: size)
        for i in 0..<size {
            let left = Int(keyTable[size * i])
            let right = keyTable[size * (size - 1 - i)]
            let sum = (Int(seed[i % seed.count]) + left) & 0xFF
            out[i] = UInt8(sum) ^ right
        }
        return out
    }

    public static func xorTransform(_ data: inout [UInt8], key: [UInt8]) {
        let offset = data.count % 4
        for i in 0..<offset {
            data[i] ^= key[i % key.count]
        }
        for i in offset..<data.count {
            data[i] ^= key[(i - offset) % key.count]
        }
    }

    public static func rsaEncrypt(
        _ input: [UInt8],
        exponent: BigUIntMod,
        modulus: BigUIntMod
    ) -> Data {
        var out = Data()
        var offset = 0
        while offset < input.count {
            let size = min(rsaEncodeBlock, input.count - offset)
            var block = [UInt8](repeating: 0xFF, count: rsaBlock)
            block[0] = 0
            block[1] = 2
            let separator = rsaBlock - size - 1
            block[separator] = 0
            for j in 0..<size {
                block[separator + 1 + j] = input[offset + j]
            }
            let num = BigUIntMod(bigEndianBytes: Data(block))
            let enc = BigUIntMod.modPow(base: num, exponent: exponent, modulus: modulus)
            out.append(enc.toFixedBigEndianBytes(length: rsaBlock))
            offset += size
        }
        return out
    }

    public static func rsaDecrypt(
        _ input: Data,
        exponent: BigUIntMod,
        modulus: BigUIntMod
    ) throws -> [UInt8] {
        var out = [UInt8]()
        let bytes = [UInt8](input)
        var offset = 0
        while offset < bytes.count {
            let size = min(rsaBlock, bytes.count - offset)
            let block = Data(bytes[offset..<(offset + size)])
            let num = BigUIntMod(bigEndianBytes: block)
            let plain = [UInt8](BigUIntMod.modPow(base: num, exponent: exponent, modulus: modulus).toFixedBigEndianBytes(length: rsaBlock))
            var start = -1
            for i in 2..<plain.count {
                if plain[i] == 0 {
                    start = i + 1
                    break
                }
            }
            guard start >= 1 && start < plain.count else {
                throw YunXError.invalidArgument("115 下载响应 RSA 分隔符缺失")
            }
            out.append(contentsOf: plain[start..<plain.count])
            offset += size
        }
        return out
    }
}
