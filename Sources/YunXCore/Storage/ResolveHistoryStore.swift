// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (HistoryDao.kt / BookmarkDao.kt)

import Foundation

extension YunXDatabase {
    public func recordHistory(_ entry: ResolveHistoryRecord) throws {
        try db.inTransaction {
            try db.execute("""
                INSERT INTO resolve_history (id, source, platform, link, pwd, title, author, detail, last_resolved_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET link=excluded.link, pwd=excluded.pwd, title=excluded.title,
                    author=excluded.author, detail=excluded.detail, last_resolved_at=excluded.last_resolved_at
                WHERE excluded.last_resolved_at >= resolve_history.last_resolved_at;
                """, params: [
                    .text(entry.id), .text(entry.source.rawValue), .text(entry.platform), .text(entry.link),
                    .text(entry.pwd), .text(entry.title), .text(entry.author), .text(entry.detail), .int(entry.lastResolvedAt)
                ])
            try db.execute("""
                DELETE FROM resolve_history WHERE id NOT IN
                (SELECT id FROM resolve_history ORDER BY last_resolved_at DESC, id DESC LIMIT ?);
                """, params: [.int(Int64(ResolveHistoryRecord.limit))])
        }
    }

    public func fetchHistory() throws -> [ResolveHistoryRecord] {
        try db.query("SELECT * FROM resolve_history ORDER BY last_resolved_at DESC, id DESC;").compactMap { row in
            guard let source = ResolveHistoryRecord.Source(rawValue: row.string("source")) else { return nil }
            return ResolveHistoryRecord(
                id: row.string("id"), source: source, platform: row.string("platform"), link: row.string("link"),
                pwd: row.string("pwd"), title: row.string("title"), author: row.string("author"),
                detail: row.string("detail"), lastResolvedAt: row.int64("last_resolved_at")
            )
        }
    }

    public func deleteHistory(ids: Set<String>) throws {
        guard !ids.isEmpty else { return }
        let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
        try db.execute("DELETE FROM resolve_history WHERE id IN (\(placeholders));", params: ids.map(SQLiteValue.text))
    }

    @discardableResult
    public func bookmarkHistory(_ entry: ResolveHistoryRecord) throws -> Bool {
        try db.inTransaction {
            let exists = try fetchBookmarks().contains { ResolveHistoryRecord.resourceID(for: $0.link) == entry.id }
            guard !exists else { return false }
            try insertBookmark(BookmarkRecord(link: entry.link, title: entry.title, platform: entry.platform, pwd: entry.pwd))
            return true
        }
    }
}
