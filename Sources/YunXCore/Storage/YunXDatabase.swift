// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import Foundation

/// YunX 核心 SQLite 数据库（任务队列、远端临时转存追踪、书签、账号元数据）
public final class YunXDatabase: Sendable {
    public let db: SQLiteDatabase
    public static let currentSchemaVersion = 2

    public init(path: String) throws {
        self.db = try SQLiteDatabase(path: path)
        try migrateIfNeeded()
    }

    public static func defaultDatabaseURL() throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = support.appendingPathComponent("YunX", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("yunx.sqlite")
    }

    private func migrateIfNeeded() throws {
        let version = try db.userVersion()
        if version < 1 {
            try db.inTransaction {
                try db.execute("""
                    CREATE TABLE IF NOT EXISTS download_task (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        url TEXT NOT NULL,
                        fallback_url TEXT NOT NULL DEFAULT '',
                        file_name TEXT NOT NULL,
                        total_size INTEGER NOT NULL DEFAULT 0,
                        downloaded_size INTEGER NOT NULL DEFAULT 0,
                        status INTEGER NOT NULL DEFAULT 0,
                        error_msg TEXT NOT NULL DEFAULT '',
                        save_path TEXT NOT NULL DEFAULT '',
                        request_headers_json TEXT NOT NULL DEFAULT '{}',
                        chunk_count INTEGER NOT NULL DEFAULT 0,
                        planned_total_size INTEGER NOT NULL DEFAULT 0,
                        cleanup_id TEXT NOT NULL DEFAULT '',
                        platform TEXT NOT NULL DEFAULT '',
                        engine_task_id TEXT NOT NULL DEFAULT '',
                        alt_sources_json TEXT NOT NULL DEFAULT '',
                        merge_audio_url TEXT NOT NULL DEFAULT '',
                        merge_audio_headers_json TEXT NOT NULL DEFAULT '{}',
                        motion_url TEXT NOT NULL DEFAULT '',
                        audio_only INTEGER NOT NULL DEFAULT 0,
                        avg_speed INTEGER NOT NULL DEFAULT 0,
                        create_time INTEGER NOT NULL,
                        temp_transfer_id INTEGER
                    );
                """)

                try db.execute("""
                    CREATE TABLE IF NOT EXISTS remote_temp_item (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        platform TEXT NOT NULL,
                        account_id TEXT NOT NULL,
                        account_fingerprint TEXT NOT NULL,
                        task_id INTEGER,
                        operation_id TEXT NOT NULL,
                        remote_object_id TEXT NOT NULL DEFAULT '',
                        remote_parent_id TEXT NOT NULL DEFAULT '',
                        display_name TEXT NOT NULL DEFAULT '',
                        ownership TEXT NOT NULL,
                        cleanup_timing TEXT NOT NULL,
                        usage_state TEXT NOT NULL,
                        cleanup_state TEXT NOT NULL,
                        attempt_count INTEGER NOT NULL DEFAULT 0,
                        last_error TEXT NOT NULL DEFAULT '',
                        created_at INTEGER NOT NULL,
                        updated_at INTEGER NOT NULL
                    );
                """)
                try db.execute("""
                    CREATE INDEX IF NOT EXISTS idx_remote_temp_state
                    ON remote_temp_item(cleanup_state, ownership);
                """)
                try db.execute("""
                    CREATE INDEX IF NOT EXISTS idx_remote_temp_task
                    ON remote_temp_item(task_id);
                """)

                try db.execute("""
                    CREATE TABLE IF NOT EXISTS bookmark (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        link TEXT NOT NULL,
                        title TEXT NOT NULL DEFAULT '',
                        platform TEXT NOT NULL DEFAULT '',
                        pwd TEXT NOT NULL DEFAULT '',
                        category TEXT NOT NULL DEFAULT '未分类',
                        home_pinned INTEGER NOT NULL DEFAULT 0,
                        home_label TEXT NOT NULL DEFAULT '',
                        create_time INTEGER NOT NULL
                    );
                """)

                try db.execute("""
                    CREATE TABLE IF NOT EXISTS cloud_account (
                        id TEXT NOT NULL,
                        platform TEXT NOT NULL,
                        nickname TEXT NOT NULL DEFAULT '',
                        account_label TEXT NOT NULL DEFAULT '',
                        auth_type TEXT NOT NULL DEFAULT '',
                        updated_at INTEGER NOT NULL,
                        is_primary INTEGER NOT NULL DEFAULT 0,
                        remark TEXT NOT NULL DEFAULT '',
                        PRIMARY KEY (platform, id)
                    );
                """)

                try db.execute("""
                    CREATE TABLE IF NOT EXISTS video_account (
                        id TEXT NOT NULL,
                        platform TEXT NOT NULL,
                        nickname TEXT NOT NULL DEFAULT '',
                        updated_at INTEGER NOT NULL,
                        is_primary INTEGER NOT NULL DEFAULT 0,
                        remark TEXT NOT NULL DEFAULT '',
                        PRIMARY KEY (platform, id)
                    );
                """)

                try db.setUserVersion(1)
            }
        }
        if version < 2 {
            try db.inTransaction {
                try db.execute("""
                    ALTER TABLE download_task ADD COLUMN companion_path TEXT NOT NULL DEFAULT '';
                    CREATE TABLE IF NOT EXISTS resolve_history (
                        id TEXT PRIMARY KEY NOT NULL,
                        source TEXT NOT NULL,
                        platform TEXT NOT NULL,
                        link TEXT NOT NULL,
                        pwd TEXT NOT NULL DEFAULT '',
                        title TEXT NOT NULL DEFAULT '',
                        author TEXT NOT NULL DEFAULT '',
                        detail TEXT NOT NULL DEFAULT '',
                        last_resolved_at INTEGER NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS idx_history_time ON resolve_history(last_resolved_at DESC, id DESC);
                    CREATE INDEX IF NOT EXISTS idx_task_status ON download_task(status);
                    CREATE TABLE IF NOT EXISTS baidu_p2p (
                        task_id INTEGER PRIMARY KEY REFERENCES download_task(id) ON DELETE CASCADE,
                        plan BLOB NOT NULL
                    );
                """)
                try db.setUserVersion(2)
            }
        }
    }

    // MARK: - Download Tasks

    public func insertTask(_ task: DownloadTaskRecord, baiduPlan: BaiduP2PPlan?) throws -> Int64 {
        guard let baiduPlan, task.platform == DownloadPlatform.baidu else { return try insertTask(task) }
        return try db.inTransaction {
            let id = try insertTask(task)
            try db.execute("INSERT INTO baidu_p2p(task_id, plan) VALUES (?, ?);",
                           params: [.int(id), .blob(try JSONEncoder().encode(baiduPlan))])
            return id
        }
    }

    public func baiduPlan(for id: Int64) throws -> BaiduP2PPlan? {
        let row = try db.query("SELECT plan FROM baidu_p2p WHERE task_id = ?;", params: [.int(id)]).first
        guard case .blob(let data) = row?.values["plan"] else { return nil }
        return try JSONDecoder().decode(BaiduP2PPlan.self, from: data)
    }

    public func clearBaiduPlan(for id: Int64) throws {
        try db.execute("DELETE FROM baidu_p2p WHERE task_id = ?;", params: [.int(id)])
    }

    @discardableResult
    public func insertTask(_ task: DownloadTaskRecord) throws -> Int64 {
        try db.execute(
            """
            INSERT INTO download_task (
                url, fallback_url, file_name, total_size, downloaded_size, status,
                error_msg, save_path, request_headers_json, chunk_count, planned_total_size,
                cleanup_id, platform, engine_task_id, alt_sources_json, merge_audio_url,
                merge_audio_headers_json, motion_url, audio_only, avg_speed, create_time, temp_transfer_id, companion_path
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            params: [
                .text(task.url),
                .text(task.fallbackUrl),
                .text(task.fileName),
                .int(task.totalSize),
                .int(task.downloadedSize),
                .int(Int64(task.status.rawValue)),
                .text(task.errorMsg),
                .text(task.savePath),
                .text(task.requestHeadersJson),
                .int(Int64(task.chunkCount)),
                .int(task.plannedTotalSize),
                .text(task.cleanupId),
                .text(task.platform),
                .text(task.engineTaskId),
                .text(task.altSourcesJson),
                .text(task.mergeAudioUrl),
                .text(task.mergeAudioHeadersJson),
                .text(task.motionUrl),
                .int(task.audioOnly ? 1 : 0),
                .int(task.avgSpeed),
                .int(task.createTime),
                task.tempTransferId.map { .int($0) } ?? .null,
                .text(task.companionPath)
            ]
        )
    }

    public func updateTask(_ task: DownloadTaskRecord) throws {
        try db.execute(
            """
            UPDATE download_task SET
                url = ?, fallback_url = ?, file_name = ?, total_size = ?, downloaded_size = ?,
                status = ?, error_msg = ?, save_path = ?, request_headers_json = ?,
                chunk_count = ?, planned_total_size = ?, cleanup_id = ?, platform = ?,
                engine_task_id = ?, alt_sources_json = ?, merge_audio_url = ?,
                merge_audio_headers_json = ?, motion_url = ?, audio_only = ?,
                avg_speed = ?, temp_transfer_id = ?, companion_path = ?
            WHERE id = ?;
            """,
            params: [
                .text(task.url),
                .text(task.fallbackUrl),
                .text(task.fileName),
                .int(task.totalSize),
                .int(task.downloadedSize),
                .int(Int64(task.status.rawValue)),
                .text(task.errorMsg),
                .text(task.savePath),
                .text(task.requestHeadersJson),
                .int(Int64(task.chunkCount)),
                .int(task.plannedTotalSize),
                .text(task.cleanupId),
                .text(task.platform),
                .text(task.engineTaskId),
                .text(task.altSourcesJson),
                .text(task.mergeAudioUrl),
                .text(task.mergeAudioHeadersJson),
                .text(task.motionUrl),
                .int(task.audioOnly ? 1 : 0),
                .int(task.avgSpeed),
                task.tempTransferId.map { .int($0) } ?? .null,
                .text(task.companionPath),
                .int(task.id)
            ]
        )
    }

    public func fetchTask(id: Int64) throws -> DownloadTaskRecord? {
        try db.query("SELECT * FROM download_task WHERE id = ? LIMIT 1;", params: [.int(id)]).first.map(mapTask)
    }

    public func fetchAllTasks() throws -> [DownloadTaskRecord] {
        try db.query("SELECT * FROM download_task ORDER BY create_time DESC, id DESC;").map(mapTask)
    }

    public func fetchTaskSummaries() throws -> [DownloadTaskSummary] {
        try db.query("""
            SELECT id, file_name, total_size, downloaded_size, status, error_msg, save_path, platform,
                   audio_only, avg_speed, create_time, companion_path
            FROM download_task ORDER BY create_time DESC, id DESC;
            """).map { row in
                DownloadTaskSummary(
                    id: row.int64("id"), fileName: row.string("file_name"), totalSize: row.int64("total_size"),
                    downloadedSize: row.int64("downloaded_size"), status: DownloadStatus(rawValue: row.int("status")) ?? .paused,
                    errorMsg: row.string("error_msg"), savePath: row.string("save_path"), platform: row.string("platform"),
                    audioOnly: row.bool("audio_only"), avgSpeed: row.int64("avg_speed"), createTime: row.int64("create_time"),
                    companionPath: row.string("companion_path")
                )
            }
    }

    /// 计数与占位在同一事务中，批量入队时只让有空位的任务启动。
    public func claimDownloadSlot(id: Int64, limit: Int) throws -> Bool {
        try db.inTransaction {
            let active = Int64(DownloadStatus.downloading.rawValue)
            let count = try db.query("SELECT COUNT(*) AS n FROM download_task WHERE status = ? AND id != ?;",
                                     params: [.int(active), .int(id)]).first?.int("n") ?? 0
            guard count < limit else { return false }
            try db.execute("""
                UPDATE download_task SET status = ?, error_msg = '' WHERE id = ? AND status IN (?, ?);
                """, params: [.int(active), .int(id), .int(Int64(DownloadStatus.pending.rawValue)), .int(active)])
            return true
        }
    }

    public func fetchSyncableEngineTasks() throws -> [DownloadTaskRecord] {
        try db.query(
            "SELECT * FROM download_task WHERE engine_task_id != '' AND status != 3 AND status != 4 ORDER BY create_time DESC;"
        ).map(mapTask)
    }

    public func deleteTask(id: Int64) throws {
        try db.execute("DELETE FROM download_task WHERE id = ?;", params: [.int(id)])
    }

    /// 冷启动恢复：将上次进程中止前残留的「下载中 / 等待中」内置任务标记为「已暂停」
    public func markInterruptedBuiltInTasksAsPaused() throws {
        try db.execute(
            "UPDATE download_task SET status = ? WHERE (status = ? OR status = ?) AND engine_task_id = '';",
            params: [
                .int(Int64(DownloadStatus.paused.rawValue)),
                .int(Int64(DownloadStatus.downloading.rawValue)),
                .int(Int64(DownloadStatus.pending.rawValue))
            ]
        )
    }

    public func updateTaskProgress(id: Int64, downloaded: Int64, total: Int64) throws {
        try db.execute(
            "UPDATE download_task SET downloaded_size = ?, total_size = ? WHERE id = ?;",
            params: [.int(downloaded), .int(total), .int(id)]
        )
    }

    public func updateTaskPlan(id: Int64, chunkCount: Int, plannedTotal: Int64) throws {
        try db.execute(
            "UPDATE download_task SET chunk_count = ?, planned_total_size = ? WHERE id = ?;",
            params: [.int(Int64(chunkCount)), .int(plannedTotal), .int(id)]
        )
    }

    public func updateTaskStatus(id: Int64, status: DownloadStatus, errorMsg: String = "") throws {
        let condition = status == .paused ? " AND status IN (0, 1)" : ""
        try db.execute(
            "UPDATE download_task SET status = ?, error_msg = ? WHERE id = ?\(condition);",
            params: [.int(Int64(status.rawValue)), .text(errorMsg), .int(id)]
        )
    }

    public func updateTaskEngineId(id: Int64, engineTaskId: String) throws {
        try db.execute(
            "UPDATE download_task SET engine_task_id = ? WHERE id = ?;",
            params: [.text(engineTaskId), .int(id)]
        )
    }

    public func updateTaskTempTransfer(id: Int64, tempTransferId: Int64?) throws {
        try db.execute(
            "UPDATE download_task SET temp_transfer_id = ? WHERE id = ?;",
            params: [tempTransferId.map { .int($0) } ?? .null, .int(id)]
        )
    }

    private func mapTask(_ row: SQLiteRow) -> DownloadTaskRecord {
        DownloadTaskRecord(
            id: row.int64("id"),
            url: row.string("url"),
            fallbackUrl: row.string("fallback_url"),
            fileName: row.string("file_name"),
            totalSize: row.int64("total_size"),
            downloadedSize: row.int64("downloaded_size"),
            status: DownloadStatus(rawValue: row.int("status")) ?? .paused,
            errorMsg: row.string("error_msg"),
            savePath: row.string("save_path"),
            requestHeadersJson: row.string("request_headers_json", default: "{}"),
            chunkCount: row.int("chunk_count"),
            plannedTotalSize: row.int64("planned_total_size"),
            cleanupId: row.string("cleanup_id"),
            platform: row.string("platform"),
            engineTaskId: row.string("engine_task_id"),
            altSourcesJson: row.string("alt_sources_json"),
            mergeAudioUrl: row.string("merge_audio_url"),
            mergeAudioHeadersJson: row.string("merge_audio_headers_json", default: "{}"),
            motionUrl: row.string("motion_url"),
            audioOnly: row.bool("audio_only"),
            avgSpeed: row.int64("avg_speed"),
            createTime: row.int64("create_time"),
            tempTransferId: row.optionalInt64("temp_transfer_id"),
            companionPath: row.string("companion_path")
        )
    }

    // MARK: - Remote Temp Items

    @discardableResult
    public func insertTempItem(_ item: RemoteTempItem) throws -> Int64 {
        try db.execute(
            """
            INSERT INTO remote_temp_item (
                platform, account_id, account_fingerprint, task_id, operation_id,
                remote_object_id, remote_parent_id, display_name, ownership,
                cleanup_timing, usage_state, cleanup_state, attempt_count,
                last_error, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """,
            params: [
                .text(item.platform.rawValue),
                .text(item.accountId),
                .text(item.accountFingerprint),
                item.taskId.map { .int($0) } ?? .null,
                .text(item.operationId),
                .text(item.remoteObjectId),
                .text(item.remoteParentId),
                .text(item.displayName),
                .text(item.ownership.rawValue),
                .text(item.cleanupTiming.rawValue),
                .text(item.usageState.rawValue),
                .text(item.cleanupState.rawValue),
                .int(Int64(item.attemptCount)),
                .text(item.lastError),
                .int(item.createdAt),
                .int(item.updatedAt)
            ]
        )
    }

    public func updateTempItem(_ item: RemoteTempItem) throws {
        try db.execute(
            """
            UPDATE remote_temp_item SET
                account_id = ?, account_fingerprint = ?, task_id = ?, operation_id = ?,
                remote_object_id = ?, remote_parent_id = ?, display_name = ?,
                ownership = ?, cleanup_timing = ?, usage_state = ?, cleanup_state = ?,
                attempt_count = ?, last_error = ?, updated_at = ?
            WHERE id = ?;
            """,
            params: [
                .text(item.accountId),
                .text(item.accountFingerprint),
                item.taskId.map { .int($0) } ?? .null,
                .text(item.operationId),
                .text(item.remoteObjectId),
                .text(item.remoteParentId),
                .text(item.displayName),
                .text(item.ownership.rawValue),
                .text(item.cleanupTiming.rawValue),
                .text(item.usageState.rawValue),
                .text(item.cleanupState.rawValue),
                .int(Int64(item.attemptCount)),
                .text(item.lastError),
                .int(item.updatedAt),
                .int(item.id)
            ]
        )
    }

    public func fetchTempItem(id: Int64) throws -> RemoteTempItem? {
        try db.query("SELECT * FROM remote_temp_item WHERE id = ? LIMIT 1;", params: [.int(id)]).first.map(mapTempItem)
    }

    public func fetchTempItem(taskId: Int64) throws -> RemoteTempItem? {
        try db.query("SELECT * FROM remote_temp_item WHERE task_id = ? LIMIT 1;", params: [.int(taskId)]).first.map(mapTempItem)
    }

    public func fetchAllTempItems() throws -> [RemoteTempItem] {
        try db.query("SELECT * FROM remote_temp_item ORDER BY updated_at DESC, id DESC;").map(mapTempItem)
    }

    public func deleteTempItem(id: Int64) throws {
        try db.execute("DELETE FROM remote_temp_item WHERE id = ?;", params: [.int(id)])
    }

    private func mapTempItem(_ row: SQLiteRow) -> RemoteTempItem {
        RemoteTempItem(
            id: row.int64("id"),
            platform: CloudPlatform(rawValue: row.string("platform")) ?? .quark,
            accountId: row.string("account_id"),
            accountFingerprint: row.string("account_fingerprint"),
            taskId: row.optionalInt64("task_id"),
            operationId: row.string("operation_id"),
            remoteObjectId: row.string("remote_object_id"),
            remoteParentId: row.string("remote_parent_id"),
            displayName: row.string("display_name"),
            ownership: TempOwnership(rawValue: row.string("ownership")) ?? .ambiguous,
            cleanupTiming: TempCleanupTiming(rawValue: row.string("cleanup_timing")) ?? .afterDownload,
            usageState: TempUsageState(rawValue: row.string("usage_state")) ?? .preparing,
            cleanupState: TempCleanupState(rawValue: row.string("cleanup_state")) ?? .needsReview,
            attemptCount: row.int("attempt_count"),
            lastError: row.string("last_error"),
            createdAt: row.int64("created_at"),
            updatedAt: row.int64("updated_at")
        )
    }

    // MARK: - Bookmarks

    @discardableResult
    public func insertBookmark(_ b: BookmarkRecord) throws -> Int64 {
        try db.execute(
            """
            INSERT INTO bookmark (link, title, platform, pwd, category, home_pinned, home_label, create_time)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """,
            params: [
                .text(b.link),
                .text(b.title),
                .text(b.platform),
                .text(b.pwd),
                .text(b.category),
                .int(b.homePinned ? 1 : 0),
                .text(b.homeLabel),
                .int(b.createTime)
            ]
        )
    }

    public func updateBookmark(_ b: BookmarkRecord) throws {
        try db.execute(
            """
            UPDATE bookmark SET link = ?, title = ?, platform = ?, pwd = ?, category = ?, home_pinned = ?, home_label = ?
            WHERE id = ?;
            """,
            params: [
                .text(b.link),
                .text(b.title),
                .text(b.platform),
                .text(b.pwd),
                .text(b.category),
                .int(b.homePinned ? 1 : 0),
                .text(b.homeLabel),
                .int(b.id)
            ]
        )
    }

    public func fetchBookmarks() throws -> [BookmarkRecord] {
        try db.query("SELECT * FROM bookmark ORDER BY create_time DESC, id DESC;").map { row in
            BookmarkRecord(
                id: row.int64("id"),
                link: row.string("link"),
                title: row.string("title"),
                platform: row.string("platform"),
                pwd: row.string("pwd"),
                category: row.string("category", default: BookmarkRecord.defaultCategory),
                homePinned: row.bool("home_pinned"),
                homeLabel: row.string("home_label"),
                createTime: row.int64("create_time")
            )
        }
    }

    public func deleteBookmark(id: Int64) throws {
        try db.execute("DELETE FROM bookmark WHERE id = ?;", params: [.int(id)])
    }
}
