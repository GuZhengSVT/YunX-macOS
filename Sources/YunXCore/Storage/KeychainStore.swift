// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import Foundation
import Security

public protocol SecretStore: Sendable {
    func read(key: String) throws -> Data?
    func write(_ data: Data, forKey key: String) throws
    func delete(key: String) throws
}

public extension SecretStore {
    func readString(forKey key: String) throws -> String? {
        guard let data = try read(key: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func writeString(_ value: String, forKey key: String) throws {
        try write(Data(value.utf8), forKey: key)
    }

    func readCodable<T: Decodable>(_ type: T.Type, forKey key: String) throws -> T? {
        guard let data = try read(key: key) else { return nil }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func writeCodable<T: Encodable>(_ value: T, forKey key: String) throws {
        let data = try JSONEncoder().encode(value)
        try write(data, forKey: key)
    }
}

/// macOS 钥匙串凭证存储（使用通用密码项，兼容本地 ad-hoc 签名与正式 Developer ID 分发）
public final class KeychainSecretStore: SecretStore, @unchecked Sendable {
    public let service: String

    public init(service: String = "com.guzhengsvt.yunx.macos.credentials") {
        self.service = service
    }

    public func read(key: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw YunXError.server(code: "Keychain(\(status))", message: "读取钥匙串凭证失败")
        }
        return result as? Data
    }

    public func write(_ data: Data, forKey key: String) throws {
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]
        let updateStatus = SecItemUpdate(match as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw YunXError.server(code: "Keychain(\(updateStatus))", message: "更新钥匙串凭证失败")
        }
        var addQuery = match
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw YunXError.server(code: "Keychain(\(addStatus))", message: "写入钥匙串凭证失败")
        }
    }

    public func delete(key: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw YunXError.server(code: "Keychain(\(status))", message: "删除钥匙串凭证失败")
        }
    }
}

/// 单测专用内存密钥库，避免单元测试触发 macOS 钥匙串弹窗或权限限制
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    public init() {}

    public func read(key: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    public func write(_ data: Data, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = data
    }

    public func delete(key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: key)
    }

    public func allKeys() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(storage.keys)
    }
}
