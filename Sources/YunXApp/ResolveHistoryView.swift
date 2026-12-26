// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ efed58f (HistoryScreen.kt)

import AppKit
import SwiftUI
import YunXCore

struct ResolveHistoryView: View {
    @ObservedObject var model: AppModel
    @State private var query = ""
    @State private var source: ResolveHistoryRecord.Source?
    @State private var selection = Set<String>()
    @State private var pendingDeletion = Set<String>()
    @State private var confirmingDelete = false

    private var filtered: [ResolveHistoryRecord] {
        model.history.filter { (source == nil || $0.source == source) && $0.matches(query) }
    }

    var body: some View {
        let entries = filtered
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("解析历史").font(.title2.weight(.semibold))
                    Text("\(entries.count) 条记录 · 仅保存在本机，最多 \(ResolveHistoryRecord.limit) 条")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                TextField("搜索标题、作者、平台或链接", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 232)
                Button("清空历史", role: .destructive) { confirm(Set(model.history.map(\.id))) }
                    .disabled(model.history.isEmpty || model.historyLoadFailed)
            }
            .padding(16)
            HStack {
                Picker("来源", selection: $source) {
                    Text("全部").tag(nil as ResolveHistoryRecord.Source?)
                    ForEach(ResolveHistoryRecord.Source.allCases, id: \.self) { kind in
                        Text(kind.title).tag(Optional(kind))
                    }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 320)
                Spacer()
                if !selection.isEmpty {
                    Button("删除所选（\(selection.count)）", role: .destructive) { confirm(selection) }
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 12)
            Divider()
            if model.historyLoadFailed {
                ContentUnavailableView {
                    Label("读取解析历史失败", systemImage: "exclamationmark.triangle")
                } actions: {
                    Button("重试") { model.refreshHistory() }
                }
            } else if entries.isEmpty {
                ContentUnavailableView {
                    Label(model.history.isEmpty ? "还没有解析记录" : "没有匹配的记录", systemImage: "clock.arrow.circlepath")
                } description: {
                    Text(model.history.isEmpty ? "成功解析的网盘分享、视频、图集和 GitHub 链接会出现在这里。" : "试试其他关键词或来源。")
                } actions: {
                    if model.history.isEmpty {
                        Button("去解析") { model.sidebarSelection = .tab(.resolve) }
                    } else {
                        Button("清除筛选") { source = nil; query = "" }
                    }
                }
            } else {
                let days = Dictionary(grouping: entries) { Calendar.current.startOfDay(for: $0.date) }
                List(selection: $selection) {
                    ForEach(days.keys.sorted(by: >), id: \.self) { day in
                        Section(dayName(day)) {
                            ForEach(days[day] ?? []) { entry in
                                row(entry).tag(entry.id)
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .onDeleteCommand { confirm(selection) }
            }
        }
        .onAppear { model.refreshHistory() }
        .onChange(of: entries.map(\.id)) { _, ids in selection.formIntersection(ids) }
        .alert("删除 \(pendingDeletion.count) 条解析历史？", isPresented: $confirmingDelete) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                do {
                    try model.database.deleteHistory(ids: pendingDeletion)
                    model.refreshHistory()
                    selection.subtract(pendingDeletion)
                } catch {
                    model.showError(error.localizedDescription, title: "删除历史失败")
                }
            }
        } message: {
            Text("删除后无法恢复，已有的收藏和下载会保留。")
        }
    }

    private func row(_ item: ResolveHistoryRecord) -> some View {
        let bookmarked = model.bookmarkedResources.contains(item.id)
        return HStack(spacing: 12) {
            if let share = SharePlatform(rawValue: item.platform) {
                PlatformBadge.forShare(share)
            } else if let video = VideoPlatform.from(name: item.platform) {
                PlatformBadge.forVideo(video)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title.isEmpty ? item.link : item.title).font(.body.weight(.medium))
                Text([item.platformName, item.author, item.detail].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.callout).foregroundStyle(.secondary)
                if !item.title.isEmpty {
                    Text(item.link).font(.caption).foregroundStyle(.secondary).truncationMode(.middle)
                }
            }
            .lineLimit(1)
            Spacer()
            if !item.pwd.isEmpty { Image(systemName: "key").help("已保存提取码") }
            Text(item.date, style: .time).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Button { model.bookmarkHistory(item) } label: {
                Label(bookmarked ? "已收藏" : "添加收藏", systemImage: bookmarked ? "bookmark.fill" : "bookmark")
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .disabled(bookmarked).help(bookmarked ? "已收藏" : "添加收藏")
            Button("再次解析") { reopen(item) }
                .buttonStyle(.bordered).disabled(model.isResolving)
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { reopen(item) }
        .contextMenu {
            Button("再次解析") { reopen(item) }.disabled(model.isResolving)
            Button("复制链接") { copy(item.link, label: "链接") }
            if !item.pwd.isEmpty { Button("复制提取码") { copy(item.pwd, label: "提取码") } }
            Button(bookmarked ? "已收藏" : "添加收藏") { model.bookmarkHistory(item) }.disabled(bookmarked)
            Divider()
            Button("删除记录", role: .destructive) { confirm(selection.contains(item.id) ? selection : [item.id]) }
        }
    }

    private func dayName(_ day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return "今天" }
        if Calendar.current.isDateInYesterday(day) { return "昨天" }
        return day.formatted(date: .abbreviated, time: .omitted)
    }

    private func confirm(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        pendingDeletion = ids
        confirmingDelete = true
    }

    private func reopen(_ item: ResolveHistoryRecord) {
        guard !model.isResolving else { return }
        model.sidebarSelection = .tab(.resolve)
        Task { await model.startResolve(overrideInput: item.link, overridePasscode: item.pwd) }
    }

    private func copy(_ value: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        model.showToast("已复制\(label)")
    }
}
