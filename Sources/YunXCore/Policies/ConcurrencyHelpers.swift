// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import Foundation

/// Swift 6 并发安全互斥盒：同时解决 async 上下文中 NSLock.lock() 禁用与闭包捕获可变状态问题
public final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    public init(_ value: Value) {
        self.value = value
    }

    @discardableResult
    public func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }

    public func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    public func set(_ newValue: Value) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

/// 将受串行队列或局部独占访问约束的非 Sendable 框架对象封装为 @unchecked Sendable
public struct UncheckedSendable<Value>: @unchecked Sendable {
    public let value: Value
    public init(_ value: Value) {
        self.value = value
    }
}
