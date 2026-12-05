// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (BookmarkEntity.kt)

import Foundation

public struct BookmarkRecord: Identifiable, Equatable, Codable, Sendable {
    public static let defaultCategory = "未分类"
    public static let presetCategories = [
        "未分类", "视频", "文档", "软件", "音乐", "图片", "压缩包", "其他"
    ]

    public var id: Int64
    public var link: String
    public var title: String
    public var platform: String
    public var pwd: String
    public var category: String
    public var homePinned: Bool
    public var homeLabel: String
    public var createTime: Int64

    public init(
        id: Int64 = 0,
        link: String,
        title: String = "",
        platform: String = "",
        pwd: String = "",
        category: String = BookmarkRecord.defaultCategory,
        homePinned: Bool = false,
        homeLabel: String = "",
        createTime: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.link = link
        self.title = title
        self.platform = platform
        self.pwd = pwd
        self.category = category.isEmpty ? Self.defaultCategory : category
        self.homePinned = homePinned
        self.homeLabel = homeLabel
        self.createTime = createTime
    }
}
