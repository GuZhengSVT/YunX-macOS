import Foundation
import XCTest
@testable import YunXCore
@testable import YunXEngine

final class ResolveHistoryTests: XCTestCase {
    func testMigrationRetentionAndSelection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("test.sqlite").path
        do {
            let old = try YunXDatabase(path: path)
            try old.insertBookmark(BookmarkRecord(link: "https://pan.quark.cn/s/old", homePinned: true))
            try old.insertTask(DownloadTaskRecord(url: "https://example.org/a", fileName: "保留.txt"))
            try old.db.execute("DROP TABLE resolve_history; DROP TABLE baidu_p2p; DROP INDEX idx_task_status;")
            try old.db.execute("ALTER TABLE download_task DROP COLUMN companion_path;")
            try old.db.setUserVersion(1)
        }
        let db = try YunXDatabase(path: path)
        XCTAssertEqual(try db.db.userVersion(), YunXDatabase.currentSchemaVersion)
        XCTAssertEqual(try db.fetchBookmarks().first?.homePinned, true)
        XCTAssertEqual(try db.fetchTaskSummaries().first?.fileName, "保留.txt")
        XCTAssertTrue(try db.fetchHistory().isEmpty)
        for i in 0...202 {
            try db.recordHistory(XCTUnwrap(.make(link: "https://pan.quark.cn/s/item\(i)", at: Int64(i))))
        }
        let refreshed = try XCTUnwrap(ResolveHistoryRecord.make(
            link: "文案 https://pan.quark.cn/s/item44?pwd=abcd&token=secret 内容", pwd: "abcd", title: "新标题", at: 500
        ))
        try db.recordHistory(refreshed)
        try db.recordHistory(XCTUnwrap(.make(link: "https://pan.quark.cn/s/item44", title: "更早", at: 33)))
        let recent = try db.fetchHistory()
        XCTAssertEqual(recent.count, 200)
        XCTAssertEqual(recent.first, refreshed)
        XCTAssertEqual(recent.last?.lastResolvedAt, 3)
        XCTAssertEqual(refreshed.link, "https://pan.quark.cn/s/item44?pwd=abcd")
        XCTAssertTrue(refreshed.matches("夸克"))
        XCTAssertTrue(try db.bookmarkHistory(refreshed))
        XCTAssertFalse(try db.bookmarkHistory(refreshed))
        try db.deleteHistory(ids: [])
        XCTAssertEqual(try db.fetchHistory().count, 200)
        try db.deleteHistory(ids: [recent[2].id, recent[4].id])
        XCTAssertEqual(try db.fetchHistory().count, 198)
        try db.deleteHistory(ids: Set(recent.map(\.id)))
        XCTAssertTrue(try db.fetchHistory().isEmpty)
        XCTAssertEqual(try db.fetchBookmarks().first?.pwd, "abcd")
    }

    func testResourceIdentityAndLanguagePaths() throws {
        func id(_ link: String) throws -> String { try XCTUnwrap(ResolveHistoryRecord.resourceID(for: link)) }
        let original = "https://www.bilibili.com/video/BV1aB23cD45f"
        for locale in ["zh-Hant", "zh-CN", "en", "ja", "EN-us"] {
            let link = "https://www.bilibili.com/\(locale)/video/BV1aB23cD45f?p=2"
            XCTAssertEqual(try id(original), try id(link))
        }
        XCTAssertEqual(VideoLinkParser.parse("https://m.bilibili.com/zh-Hans/video/av123456")?.id, "av123456")
        XCTAssertNil(VideoLinkParser.parse("https://www.bilibili.com/not-a-locale/video/av1"))
        XCTAssertNotEqual(try id("https://b23.tv/abcdef"), try id("https://b23.tv/another"))
        XCTAssertNotEqual(try id("https://pan.quark.cn/s/xyz"), try id("https://drive.uc.cn/s/xyz"))
        XCTAssertEqual(try id("https://github.com/Org/Repo"), try id("https://github.com/org/repo/releases"))
        let raw = "https://raw.githubusercontent.com/ORG/Repo/main/a.txt"
        XCTAssertEqual(try id(raw), try id("https://github.com/org/repo/raw/main/a.txt?x=1"))
        XCTAssertNotEqual(try id(raw), try id("https://github.com/org/repo/raw/main/A.txt"))
        XCTAssertNotEqual(try id(raw), try id("https://github.com/org/repo/releases/download/main/a.txt"))
        XCTAssertNil(ResolveHistoryRecord.make(link: "https://cdn.example.org/a.bin?token=secret"))
        let db = try YunXDatabase(path: ":memory:")
        try db.insertBookmark(BookmarkRecord(link: original))
        let item = try XCTUnwrap(ResolveHistoryRecord.make(link: "https://www.bilibili.com/zh-TW/video/BV1aB23cD45f"))
        XCTAssertFalse(try db.bookmarkHistory(item))
    }

    func testFileSafetyAndConcurrentCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("downloads")
        for name in ["dir/ .. /b", "a/ . /x", "a\\\t.. \\b", ".. ", "./b", "/bad"] {
            XCTAssertNil(DownloadPathPolicy.sanitize(name))
            XCTAssertThrowsError(try DownloadSaver.prepareDestination(baseDir: dir, relativeFileName: name))
        }
        XCTAssertEqual(DownloadPathPolicy.sanitize("dir/", fallbackName: ".. ")?.fileName, "download")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("away"), withDestinationURL: root)
        XCTAssertThrowsError(try DownloadSaver.prepareDestination(baseDir: dir, relativeFileName: "away/out/file.bin"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("out").path))
        let targets = try (0..<5).map { i in
            let dest = try DownloadSaver.prepareDestination(baseDir: dir, relativeFileName: "same.txt")
            try Data([UInt8(i)]).write(to: dest.stagingURL)
            return dest
        }
        let outputs = try await withThrowingTaskGroup(of: URL.self) { group in
            for dest in targets { group.addTask { try dest.commit() } }
            var files = [URL]()
            for try await file in group { files.append(file) }
            return files
        }
        XCTAssertEqual(Set(outputs).count, 5)
        XCTAssertEqual(try outputs.flatMap { try Data(contentsOf: $0) }.sorted(), [0, 1, 2, 3, 4])
    }

    func testTerminalTasksAndSummaries() async throws {
        let db = try YunXDatabase(path: ":memory:")
        let manager = DownloadManager(database: db, settings: SettingsStore())
        for status in [DownloadStatus.completed, .failed] {
            let record = DownloadTaskRecord(
                url: "https://example.org/file", fileName: "file", status: status, errorMsg: "test",
                savePath: "/tmp/demo.file", requestHeadersJson: String(repeating: "X", count: 1_000_000)
            )
            let id = try db.insertTask(record)
            await manager.pause(taskId: id)
            try db.updateTaskStatus(id: id, status: .paused)
            XCTAssertEqual(try db.fetchTask(id: id)?.requestHeadersJson.count, 1_000_000)
            let summary = try XCTUnwrap(db.fetchTaskSummaries().first { $0.id == id })
            XCTAssertEqual(summary.status, status)
            XCTAssertEqual(summary.errorMsg, "test")
            XCTAssertEqual(summary.savePath, "/tmp/demo.file")
        }
        let a = try db.insertTask(DownloadTaskRecord(url: "a", fileName: "a"))
        let b = try db.insertTask(DownloadTaskRecord(url: "b", fileName: "b"))
        XCTAssertTrue(try db.claimDownloadSlot(id: a, limit: 1))
        XCTAssertFalse(try db.claimDownloadSlot(id: b, limit: 1))
        try db.updateTaskStatus(id: a, status: .completed)
        XCTAssertTrue(try db.claimDownloadSlot(id: b, limit: 1))
    }

    func testExportRedactsAuthorizationSchemesAndSnapshots() {
        let log = DiagnosticLog()
        for value in ["Bearer SECRETX", "basic SECRETXXX==", "Token  SECRETY", "SECRETZ"] {
            log.warn(.network, "Authorization: \(value) ok")
            log.warn(.network, "{\"Authorization\":\"\(value)\"}")
        }
        log.warn(.network, "baidu-p2p://SECRETPLAN?hello")
        XCTAssertFalse(log.exportText().contains("SECRET"))
        XCTAssertTrue(log.exportText().contains("Authorization: <redacted> ok"))
    }
}
