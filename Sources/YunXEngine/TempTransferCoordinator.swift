// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import Foundation
import YunXCore

public enum RemoteCleanupOutcome: Sendable {
    case deleted
    case alreadyGone
    case retryableFailure(String)
    case authOrOwnershipMismatch(String)
}

public protocol RemoteTempCleaner: Sendable {
    func cleanup(item: RemoteTempItem) async -> RemoteCleanupOutcome
}

/// 远端临时转存持久化追踪与恢复协调器
/// - 下载成功与清理结果严格分离
/// - 重启只补清归属明确(.yunxTemp)、且已处于 .completed / .deletedByUser 的临时项
/// - 暂停/失败可重试项保留；用户主动转存(.userSaved)长期保留(.kept)
/// - 账号切换/过期/对象不明确一律标记为 .needsReview
public final class TempTransferCoordinator: @unchecked Sendable {
    private let database: YunXDatabase
    private let accountStore: AccountStore

    public init(database: YunXDatabase, accountStore: AccountStore) {
        self.database = database
        self.accountStore = accountStore
    }

    @discardableResult
    public func registerPreparing(
        platform: CloudPlatform,
        accountId: String,
        accountFingerprint: String,
        operationId: String,
        displayName: String,
        ownership: TempOwnership,
        cleanupTiming: TempCleanupTiming
    ) throws -> Int64 {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let item = RemoteTempItem(
            platform: platform,
            accountId: accountId,
            accountFingerprint: accountFingerprint,
            taskId: nil,
            operationId: operationId,
            remoteObjectId: "",
            remoteParentId: "",
            displayName: displayName,
            ownership: ownership,
            cleanupTiming: cleanupTiming,
            usageState: .preparing,
            cleanupState: ownership == .userSaved ? .kept : .pending,
            createdAt: now,
            updatedAt: now
        )
        return try database.insertTempItem(item)
    }

    public func attachRemoteObject(
        id: Int64,
        remoteObjectId: String,
        remoteParentId: String = "",
        taskId: Int64? = nil,
        usageState: TempUsageState
    ) throws {
        guard var item = try database.fetchTempItem(id: id) else { return }
        item.remoteObjectId = remoteObjectId
        if !remoteParentId.isEmpty { item.remoteParentId = remoteParentId }
        if let taskId { item.taskId = taskId }
        item.usageState = usageState
        if item.ownership == .userSaved {
            item.cleanupState = .kept
        }
        item.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        try database.updateTempItem(item)
    }

    public func attachTaskId(itemId: Int64, taskId: Int64) throws {
        guard var item = try database.fetchTempItem(id: itemId) else { return }
        item.taskId = taskId
        item.usageState = .activeDownload
        item.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        try database.updateTempItem(item)
    }

    public func markTaskUsage(taskId: Int64, usage: TempUsageState) throws {
        guard var item = try database.fetchTempItem(taskId: taskId) else { return }
        item.usageState = usage
        if item.ownership == .userSaved {
            item.cleanupState = .kept
        }
        item.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        try database.updateTempItem(item)
    }

    public func markItemUsage(id: Int64, usage: TempUsageState) throws {
        guard var item = try database.fetchTempItem(id: id) else { return }
        item.usageState = usage
        if item.ownership == .userSaved {
            item.cleanupState = .kept
        }
        item.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        try database.updateTempItem(item)
    }

    public func markImmediateCleanupOutcome(id: Int64, outcome: RemoteCleanupOutcome) throws {
        guard var item = try database.fetchTempItem(id: id) else { return }
        item.usageState = .completed
        item.attemptCount += 1
        item.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        switch outcome {
        case .deleted, .alreadyGone:
            item.cleanupState = .cleaned
            item.lastError = ""
        case .retryableFailure(let err):
            item.cleanupState = .failedRetryable
            item.lastError = err
        case .authOrOwnershipMismatch(let err):
            item.cleanupState = .needsReview
            item.lastError = err
        }
        try database.updateTempItem(item)
    }

    /// 针对指定条目立即执行清理（用于完成、删除、预览关闭或弹窗取消）
    public func cleanupIfEligible(itemId: Int64, cleaner: RemoteTempCleaner) async throws -> TempCleanupState {
        guard var item = try database.fetchTempItem(id: itemId) else { return .cleaned }
        if item.cleanupState == .cleaned || item.cleanupState == .kept { return item.cleanupState }
        if item.ownership == .userSaved {
            item.cleanupState = .kept
            try database.updateTempItem(item)
            return .kept
        }
        guard item.ownership == .yunxTemp else {
            item.cleanupState = .needsReview
            item.lastError = "临时文件归属不明确，请核对远端目录"
            try database.updateTempItem(item)
            return .needsReview
        }
        guard !item.remoteObjectId.isEmpty else {
            item.cleanupState = .needsReview
            item.lastError = "缺少远端对象标识，无法自动确认清理对象"
            try database.updateTempItem(item)
            return .needsReview
        }
        guard item.usageState == .completed || item.usageState == .deletedByUser else {
            return item.cleanupState
        }

        // 核对账号是否仍存在且凭证指纹匹配
        let currentFp = try accountStore.accountFingerprint(platform: item.platform, id: item.accountId)
        guard let currentFp, currentFp == item.accountFingerprint else {
            item.cleanupState = .needsReview
            item.lastError = currentFp == nil ? "对应账号已登出或凭证已过期，请核对远端临时目录" : "账号凭证已变更，需人工核对后清理"
            item.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
            try database.updateTempItem(item)
            return .needsReview
        }

        item.cleanupState = .inProgress
        item.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        try database.updateTempItem(item)

        let outcome = await cleaner.cleanup(item: item)
        return try applyOutcome(itemId: item.id, outcome: outcome)
    }

    @discardableResult
    private func applyOutcome(itemId: Int64, outcome: RemoteCleanupOutcome) throws -> TempCleanupState {
        guard var item = try database.fetchTempItem(id: itemId) else { return .cleaned }
        item.attemptCount += 1
        item.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
        switch outcome {
        case .deleted, .alreadyGone:
            item.cleanupState = .cleaned
            item.lastError = ""
        case .retryableFailure(let err):
            item.cleanupState = .failedRetryable
            item.lastError = err
        case .authOrOwnershipMismatch(let err):
            item.cleanupState = .needsReview
            item.lastError = err
        }
        try database.updateTempItem(item)
        return item.cleanupState
    }

    /// 冷启动恢复：仅清理归属明确且关联任务已完成/已删除的 YunX 临时项
    public func reconcileOnStartup(cleaner: RemoteTempCleaner) async throws {
        let items = try database.fetchAllTempItems()
        for var item in items {
            if item.cleanupState == .cleaned || item.cleanupState == .kept {
                continue
            }
            if item.ownership == .userSaved {
                item.cleanupState = .kept
                item.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
                try database.updateTempItem(item)
                continue
            }
            if item.ownership == .ambiguous || item.remoteObjectId.isEmpty {
                item.cleanupState = .needsReview
                if item.lastError.isEmpty {
                    item.lastError = "重启核对发现归属或远端标识不明确，请人工检查"
                }
                item.updatedAt = Int64(Date().timeIntervalSince1970 * 1000)
                try database.updateTempItem(item)
                continue
            }

            // 同步关联任务状态（如果任务已在队列里完成或被删除）
            if let taskId = item.taskId {
                if let task = try database.fetchTask(id: taskId) {
                    switch task.status {
                    case .completed:
                        item.usageState = .completed
                    case .paused, .failed:
                        item.usageState = .pausedOrRetryable
                    case .pending, .downloading:
                        // 内置任务重启后会标记为 paused
                        item.usageState = .pausedOrRetryable
                    }
                    try database.updateTempItem(item)
                } else {
                    item.usageState = .deletedByUser
                    try database.updateTempItem(item)
                }
            }

            guard item.usageState == .completed || item.usageState == .deletedByUser else {
                continue
            }
            _ = try await cleanupIfEligible(itemId: item.id, cleaner: cleaner)
        }
    }

    public func allItems() throws -> [RemoteTempItem] {
        try database.fetchAllTempItems()
    }

    public func dismissReview(id: Int64) throws {
        try database.deleteTempItem(id: id)
    }
}
