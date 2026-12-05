// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import AppKit
import SwiftUI
import YunXCore

public struct BookmarkView: View {
    @ObservedObject public var model: AppModel
    @State private var searchText = ""
    @State private var selectedCategory = "全部"
    @State private var showAddSheet = false
    @State private var editingBookmark: BookmarkRecord?

    private var allCategories: [String] {
        var cats = ["全部"] + BookmarkRecord.presetCategories
        for b in model.bookmarks where !cats.contains(b.category) {
            cats.append(b.category)
        }
        return cats
    }

    private var filtered: [BookmarkRecord] {
        model.bookmarks.filter { item in
            let matchesCat = selectedCategory == "全部" || item.category == selectedCategory
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let matchesText = q.isEmpty
                || item.title.lowercased().contains(q)
                || item.link.lowercased().contains(q)
                || item.category.lowercased().contains(q)
            return matchesCat && matchesText
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("收藏夹")
                    .font(.title2.weight(.semibold))
                Spacer()
                TextField("搜索标题或链接…", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                Button {
                    showAddSheet = true
                } label: {
                    Label("新建收藏", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(allCategories, id: \.self) { cat in
                        Button {
                            selectedCategory = cat
                        } label: {
                            Text(cat)
                                .font(.subheadline)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(selectedCategory == cat ? Color.accentColor : Color.secondary.opacity(0.14), in: Capsule())
                                .foregroundStyle(selectedCategory == cat ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }

            Divider()

            if filtered.isEmpty {
                ContentUnavailableView("暂无收藏条目", systemImage: "bookmark.slash", description: Text("解析链接后点击「收藏」，或点击右上角手动添加"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filtered) { item in
                    HStack(spacing: 12) {
                        badge(for: item)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(item.title.isEmpty ? item.link : item.title)
                                    .font(.body.weight(.medium))
                                    .lineLimit(1)
                                if item.homePinned {
                                    Image(systemName: "pin.fill")
                                        .font(.caption2)
                                        .foregroundStyle(Color.accentColor)
                                }
                                Text(item.category)
                                    .font(.caption2)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.secondary.opacity(0.15), in: Capsule())
                            }
                            Text(item.link)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button("解析") {
                            model.sidebarSelection = .tab(.resolve)
                            Task { await model.startResolve(overrideInput: item.link, overridePasscode: item.pwd) }
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        model.sidebarSelection = .tab(.resolve)
                        Task { await model.startResolve(overrideInput: item.link, overridePasscode: item.pwd) }
                    }
                    .contextMenu {
                        Button("立即解析") {
                            model.sidebarSelection = .tab(.resolve)
                            Task { await model.startResolve(overrideInput: item.link, overridePasscode: item.pwd) }
                        }
                        Button("复制链接") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(item.link, forType: .string)
                            model.showToast("已复制链接")
                        }
                        Button("编辑收藏与固定设置") {
                            editingBookmark = item
                        }
                        Button(item.homePinned ? "取消固定到主页" : "固定到主页") {
                            var copy = item
                            copy.homePinned.toggle()
                            try? model.database.updateBookmark(copy)
                            model.refreshBookmarks()
                        }
                        Divider()
                        Button("删除", role: .destructive) {
                            try? model.database.deleteBookmark(id: item.id)
                            model.refreshBookmarks()
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .sheet(isPresented: $showAddSheet) {
            EditBookmarkSheet(model: model, existing: nil)
        }
        .sheet(item: $editingBookmark) { item in
            EditBookmarkSheet(model: model, existing: item)
        }
    }

    @ViewBuilder
    private func badge(for item: BookmarkRecord) -> some View {
        if let sp = SharePlatform(rawValue: item.platform) {
            PlatformBadge.forShare(sp)
        } else if let vp = VideoPlatform.from(name: item.platform) {
            PlatformBadge.forVideo(vp)
        } else {
            PlatformBadge(title: "链接", shortCode: "LNK", color: .indigo, symbolName: "bookmark.fill")
        }
    }
}

private struct EditBookmarkSheet: View {
    @ObservedObject var model: AppModel
    let existing: BookmarkRecord?
    @Environment(\.dismiss) private var dismiss

    @State private var link: String
    @State private var title: String
    @State private var pwd: String
    @State private var category: String
    @State private var homePinned: Bool
    @State private var homeLabel: String

    init(model: AppModel, existing: BookmarkRecord?) {
        self.model = model
        self.existing = existing
        self._link = State(initialValue: existing?.link ?? "")
        self._title = State(initialValue: existing?.title ?? "")
        self._pwd = State(initialValue: existing?.pwd ?? "")
        self._category = State(initialValue: existing?.category ?? BookmarkRecord.defaultCategory)
        self._homePinned = State(initialValue: existing?.homePinned ?? false)
        self._homeLabel = State(initialValue: existing?.homeLabel ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(existing == nil ? "新建收藏" : "编辑收藏")
                .font(.headline)

            TextField("分享 / 视频 / 仓库链接", text: $link)
                .textFieldStyle(.roundedBorder)
            TextField("标题（可选）", text: $title)
                .textFieldStyle(.roundedBorder)
            TextField("提取码（可选）", text: $pwd)
                .textFieldStyle(.roundedBorder)
            TextField("分类（可填预置或自定义）", text: $category)
                .textFieldStyle(.roundedBorder)
            Toggle("固定到主页快捷网格", isOn: $homePinned)
            if homePinned {
                TextField("主页短标签（最多 4 字）", text: $homeLabel)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("保存") {
                    let detectedPlat = ShareLinkParser.parse(link)?.platform.rawValue
                        ?? VideoLinkParser.parse(link)?.platform.rawValue
                        ?? (GitHubLinkParser.parse(link) != nil ? SharePlatform.github.rawValue : "")
                    let cleanCat = category.trimmingCharacters(in: .whitespacesAndNewlines)
                    if var ex = existing {
                        ex.link = link.trimmingCharacters(in: .whitespacesAndNewlines)
                        ex.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        ex.pwd = pwd.trimmingCharacters(in: .whitespacesAndNewlines)
                        ex.platform = ex.platform.isEmpty ? detectedPlat : ex.platform
                        ex.category = cleanCat.isEmpty ? BookmarkRecord.defaultCategory : cleanCat
                        ex.homePinned = homePinned
                        ex.homeLabel = homeLabel
                        try? model.database.updateBookmark(ex)
                        model.refreshBookmarks()
                    } else {
                        model.addBookmark(
                            link: link.trimmingCharacters(in: .whitespacesAndNewlines),
                            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                            platform: detectedPlat,
                            pwd: pwd.trimmingCharacters(in: .whitespacesAndNewlines),
                            category: cleanCat.isEmpty ? BookmarkRecord.defaultCategory : cleanCat,
                            homePinned: homePinned,
                            homeLabel: homeLabel
                        )
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
