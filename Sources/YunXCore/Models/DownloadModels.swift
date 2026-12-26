// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (DownloadTaskEntity.kt / DownloadSource.kt)

import Foundation

public enum DownloadStatus: Int, Codable, Sendable {
    case pending = 0
    case downloading = 1
    case paused = 2
    case completed = 3
    case failed = 4

    public var displayText: String {
        switch self {
        case .pending: return "等待中"
        case .downloading: return "下载中"
        case .paused: return "已暂停"
        case .completed: return "已完成"
        case .failed: return "失败"
        }
    }
}

public struct DownloadSource: Equatable, Codable, Sendable {
    public let url: String
    public let headers: [String: String]

    public init(url: String, headers: [String: String] = [:]) {
        self.url = url
        self.headers = headers
    }
}

public struct DownloadStats: Equatable, Sendable {
    public let speedBps: Int64
    public let remainMillis: Int64
    public let chunkCount: Int
    /// -1 表示未进入合轨阶段；0..100 表示合轨进度（仅存内存，不落库）
    public let mergePercent: Int

    public init(speedBps: Int64 = 0, remainMillis: Int64 = -1, chunkCount: Int = 0, mergePercent: Int = -1) {
        self.speedBps = speedBps
        self.remainMillis = remainMillis
        self.chunkCount = chunkCount
        self.mergePercent = mergePercent
    }
}

/// 频繁刷新的队列只读显示字段，避免把包含凭证的完整任务带入视图。
public struct DownloadTaskSummary: Identifiable, Equatable, Sendable {
    public let id: Int64
    public let fileName: String
    public let totalSize: Int64
    public let downloadedSize: Int64
    public let status: DownloadStatus
    public let errorMsg: String
    public let savePath: String
    public let platform: String
    public let audioOnly: Bool
    public let avgSpeed: Int64
    public let createTime: Int64
    public let companionPath: String

    public var savedURLs: [URL] {
        [savePath, companionPath].filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) }
    }
}

public struct DownloadTaskRecord: Identifiable, Equatable, Codable, Sendable {
    public var id: Int64
    public var url: String
    public var fallbackUrl: String
    public var fileName: String
    public var totalSize: Int64
    public var downloadedSize: Int64
    public var status: DownloadStatus
    public var errorMsg: String
    public var savePath: String
    public var requestHeadersJson: String
    public var chunkCount: Int
    public var plannedTotalSize: Int64
    public var cleanupId: String
    public var platform: String
    public var engineTaskId: String
    public var altSourcesJson: String
    public var mergeAudioUrl: String
    public var mergeAudioHeadersJson: String
    public var motionUrl: String
    public var audioOnly: Bool
    public var avgSpeed: Int64
    public var createTime: Int64
    public var tempTransferId: Int64?
    public var companionPath: String

    public init(
        id: Int64 = 0,
        url: String,
        fallbackUrl: String = "",
        fileName: String,
        totalSize: Int64 = 0,
        downloadedSize: Int64 = 0,
        status: DownloadStatus = .pending,
        errorMsg: String = "",
        savePath: String = "",
        requestHeadersJson: String = "{}",
        chunkCount: Int = 0,
        plannedTotalSize: Int64 = 0,
        cleanupId: String = "",
        platform: String = "",
        engineTaskId: String = "",
        altSourcesJson: String = "",
        mergeAudioUrl: String = "",
        mergeAudioHeadersJson: String = "{}",
        motionUrl: String = "",
        audioOnly: Bool = false,
        avgSpeed: Int64 = 0,
        createTime: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        tempTransferId: Int64? = nil,
        companionPath: String = ""
    ) {
        self.id = id
        self.url = url
        self.fallbackUrl = fallbackUrl
        self.fileName = fileName
        self.totalSize = totalSize
        self.downloadedSize = downloadedSize
        self.status = status
        self.errorMsg = errorMsg
        self.savePath = savePath
        self.requestHeadersJson = requestHeadersJson
        self.chunkCount = chunkCount
        self.plannedTotalSize = plannedTotalSize
        self.cleanupId = cleanupId
        self.platform = platform
        self.engineTaskId = engineTaskId
        self.altSourcesJson = altSourcesJson
        self.mergeAudioUrl = mergeAudioUrl
        self.mergeAudioHeadersJson = mergeAudioHeadersJson
        self.motionUrl = motionUrl
        self.audioOnly = audioOnly
        self.avgSpeed = avgSpeed
        self.createTime = createTime
        self.tempTransferId = tempTransferId
        self.companionPath = companionPath
    }

    public var parsedHeaders: [String: String] {
        guard let data = requestHeadersJson.data(using: .utf8),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    public var parsedAudioHeaders: [String: String] {
        guard let data = mergeAudioHeadersJson.data(using: .utf8),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    public var parsedAltSources: [DownloadSource] {
        guard !altSourcesJson.isEmpty,
              let data = altSourcesJson.data(using: .utf8),
              let arr = try? JSONDecoder().decode([DownloadSource].self, from: data) else {
            return []
        }
        return arr
    }

    public static func encodeHeaders(_ headers: [String: String]) -> String {
        guard !headers.isEmpty,
              let data = try? JSONEncoder().encode(headers),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    public static func encodeAltSources(_ sources: [DownloadSource]) -> String {
        guard !sources.isEmpty,
              let data = try? JSONEncoder().encode(sources),
              let str = String(data: data, encoding: .utf8) else {
            return ""
        }
        return str
    }
}

public enum TempOwnership: String, Codable, Sendable {
    case yunxTemp = "yunx_temp"
    case userSaved = "user_saved"
    case ambiguous = "ambiguous"
}

public enum TempCleanupTiming: String, Codable, Sendable {
    case afterDownload = "after_download"
    case immediateAfterLink = "immediate_after_link"
}

public enum TempUsageState: String, Codable, Sendable {
    case preparing = "preparing"
    case activePreview = "active_preview"
    case activeDownload = "active_download"
    case pausedOrRetryable = "paused_or_retryable"
    case completed = "completed"
    case deletedByUser = "deleted_by_user"
}

public enum TempCleanupState: String, Codable, Sendable {
    case pending = "pending"
    case inProgress = "in_progress"
    case cleaned = "cleaned"
    case kept = "kept"
    case failedRetryable = "failed_retryable"
    case needsReview = "needs_review"

    public var displayText: String {
        switch self {
        case .pending: return "等待清理"
        case .inProgress: return "正在清理"
        case .cleaned: return "已清理"
        case .kept: return "保留中"
        case .failedRetryable: return "清理失败（可重试）"
        case .needsReview: return "待核对"
        }
    }
}

/// 远端临时转存持久化追踪记录（对应 technical-design.md 恢复与清理设计）
public struct RemoteTempItem: Identifiable, Equatable, Codable, Sendable {
    public var id: Int64
    public var platform: CloudPlatform
    public var accountId: String
    public var accountFingerprint: String
    public var taskId: Int64?
    public var operationId: String
    public var remoteObjectId: String
    public var remoteParentId: String
    public var displayName: String
    public var ownership: TempOwnership
    public var cleanupTiming: TempCleanupTiming
    public var usageState: TempUsageState
    public var cleanupState: TempCleanupState
    public var attemptCount: Int
    public var lastError: String
    public var createdAt: Int64
    public var updatedAt: Int64

    public init(
        id: Int64 = 0,
        platform: CloudPlatform,
        accountId: String,
        accountFingerprint: String,
        taskId: Int64? = nil,
        operationId: String,
        remoteObjectId: String = "",
        remoteParentId: String = "",
        displayName: String = "",
        ownership: TempOwnership,
        cleanupTiming: TempCleanupTiming,
        usageState: TempUsageState = .preparing,
        cleanupState: TempCleanupState = .pending,
        attemptCount: Int = 0,
        lastError: String = "",
        createdAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.platform = platform
        self.accountId = accountId
        self.accountFingerprint = accountFingerprint
        self.taskId = taskId
        self.operationId = operationId
        self.remoteObjectId = remoteObjectId
        self.remoteParentId = remoteParentId
        self.displayName = displayName
        self.ownership = ownership
        self.cleanupTiming = cleanupTiming
        self.usageState = usageState
        self.cleanupState = cleanupState
        self.attemptCount = attemptCount
        self.lastError = lastError
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}
