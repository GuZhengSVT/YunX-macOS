// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum SQLiteValue: Sendable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
    case blob(Data)
}

public struct SQLiteRow: Sendable {
    public let values: [String: SQLiteValue]

    public func int64(_ col: String, default def: Int64 = 0) -> Int64 {
        switch values[col] {
        case .int(let v): return v
        case .double(let v): return Int64(v)
        case .text(let s): return Int64(s) ?? def
        default: return def
        }
    }

    public func int(_ col: String, default def: Int = 0) -> Int {
        Int(int64(col, default: Int64(def)))
    }

    public func bool(_ col: String, default def: Bool = false) -> Bool {
        int64(col, default: def ? 1 : 0) != 0
    }

    public func string(_ col: String, default def: String = "") -> String {
        switch values[col] {
        case .text(let s): return s
        case .int(let v): return String(v)
        case .double(let v): return String(v)
        default: return def
        }
    }

    public func optionalInt64(_ col: String) -> Int64? {
        switch values[col] {
        case .int(let v): return v
        default: return nil
        }
    }
}

/// 线程安全的轻量级 SQLite3 封装（零第三方依赖）
public final class SQLiteDatabase: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var db: OpaquePointer?

    public let path: String

    public init(path: String) throws {
        self.path = path
        if path != ":memory:" {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2(\(rc))"
            if let handle { sqlite3_close(handle) }
            throw YunXError.server(code: "SQLite(\(rc))", message: msg)
        }
        self.db = opened
        try execute("PRAGMA journal_mode=WAL;")
        try execute("PRAGMA synchronous=NORMAL;")
        try execute("PRAGMA busy_timeout=5000;")
        try execute("PRAGMA foreign_keys=ON;")
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    public func inTransaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        try execute("BEGIN IMMEDIATE;")
        do {
            let result = try body()
            try execute("COMMIT;")
            return result
        } catch {
            _ = try? execute("ROLLBACK;")
            throw error
        }
    }

    @discardableResult
    public func execute(_ sql: String, params: [SQLiteValue] = []) throws -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw YunXError.server(code: "SQLite", message: "数据库已关闭") }
        if params.isEmpty {
            var errMsg: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
            if rc != SQLITE_OK {
                let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
                sqlite3_free(errMsg)
                throw YunXError.server(code: "SQLite(\(rc))", message: msg)
            }
            return sqlite3_last_insert_rowid(db)
        }

        let stmt = try prepare(sql, params: params, db: db)
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw YunXError.server(code: "SQLite(\(rc))", message: String(cString: sqlite3_errmsg(db)))
        }
        return sqlite3_last_insert_rowid(db)
    }

    public func query(_ sql: String, params: [SQLiteValue] = []) throws -> [SQLiteRow] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw YunXError.server(code: "SQLite", message: "数据库已关闭") }
        let stmt = try prepare(sql, params: params, db: db)
        defer { sqlite3_finalize(stmt) }

        let colCount = Int(sqlite3_column_count(stmt))
        let colNames = (0..<colCount).map { String(cString: sqlite3_column_name(stmt, Int32($0))) }
        var rows = [SQLiteRow]()
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                var dict = [String: SQLiteValue](minimumCapacity: colCount)
                for idx in 0..<colCount {
                    let i32 = Int32(idx)
                    let name = colNames[idx]
                    switch sqlite3_column_type(stmt, i32) {
                    case SQLITE_NULL:
                        dict[name] = .null
                    case SQLITE_INTEGER:
                        dict[name] = .int(sqlite3_column_int64(stmt, i32))
                    case SQLITE_FLOAT:
                        dict[name] = .double(sqlite3_column_double(stmt, i32))
                    case SQLITE_TEXT:
                        let cStr = sqlite3_column_text(stmt, i32)
                        dict[name] = .text(cStr.map { String(cString: $0) } ?? "")
                    case SQLITE_BLOB:
                        let len = Int(sqlite3_column_bytes(stmt, i32))
                        if let ptr = sqlite3_column_blob(stmt, i32), len > 0 {
                            dict[name] = .blob(Data(bytes: ptr, count: len))
                        } else {
                            dict[name] = .blob(Data())
                        }
                    default:
                        dict[name] = .null
                    }
                }
                rows.append(SQLiteRow(values: dict))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw YunXError.server(code: "SQLite(\(rc))", message: String(cString: sqlite3_errmsg(db)))
            }
        }
        return rows
    }

    public func userVersion() throws -> Int {
        let rows = try query("PRAGMA user_version;")
        return rows.first?.int("user_version") ?? 0
    }

    public func setUserVersion(_ version: Int) throws {
        try execute("PRAGMA user_version = \(version);")
    }

    private func prepare(_ sql: String, params: [SQLiteValue], db: OpaquePointer) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let prepared = stmt else {
            throw YunXError.server(code: "SQLite(\(rc))", message: String(cString: sqlite3_errmsg(db)))
        }
        for (i, param) in params.enumerated() {
            let idx = Int32(i + 1)
            let bindRc: Int32
            switch param {
            case .null:
                bindRc = sqlite3_bind_null(prepared, idx)
            case .int(let v):
                bindRc = sqlite3_bind_int64(prepared, idx, v)
            case .double(let v):
                bindRc = sqlite3_bind_double(prepared, idx, v)
            case .text(let s):
                bindRc = sqlite3_bind_text(prepared, idx, s, -1, sqliteTransient)
            case .blob(let data):
                if data.isEmpty {
                    bindRc = sqlite3_bind_zeroblob(prepared, idx, 0)
                } else {
                    bindRc = data.withUnsafeBytes { buf in
                        sqlite3_bind_blob(prepared, idx, buf.baseAddress, Int32(data.count), sqliteTransient)
                    }
                }
            }
            if bindRc != SQLITE_OK {
                sqlite3_finalize(prepared)
                throw YunXError.server(code: "SQLite(\(bindRc))", message: String(cString: sqlite3_errmsg(db)))
            }
        }
        return prepared
    }
}
