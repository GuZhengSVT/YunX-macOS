// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import AppKit
import SwiftUI
import YunXCore

public struct VideoResultView: View {
    @ObservedObject public var model: AppModel
    public let result: VideoParseResult

    @State private var currentPage = 0
    @State private var videoIndex: Int?
    @State private var inlineItem: PreviewMediaItem?

    private var caption: String {
        if result.platform == .wechatMP, VideoLinkParser.parse(result.originalUrl)?.kind == "direct" { return "" }
        return result.text.isEmpty ? result.title : result.text
    }
    private var videoIndices: [Int] { result.medias.indices.filter { result.medias[$0].kind == .video } }

    @State private var isExpandedCaption = false
    @State private var isMultiSelect = false
    @State private var selectedIds: Set<String> = []

    private var pageSize: Int {
        model.videoImageInfiniteScroll ? max(1, result.medias.count) : 10
    }

    private var pageCount: Int {
        max(1, (result.medias.count + pageSize - 1) / pageSize)
    }

    private var visibleIndices: Range<Int> {
        let start = min(currentPage, pageCount - 1) * pageSize
        return start..<min(start + pageSize, result.medias.count)
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !result.author.isEmpty || result.timestampSeconds > 0 || !caption.isEmpty {
                        metaCard
                    }

                    if let notice = result.notice, !notice.isEmpty {
                        Label(notice, systemImage: "info.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.orange)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                    }

                    if result.isImageNote {
                        imageGallerySection
                    } else {
                        if let index = videoIndex ?? videoIndices.first {
                            inlinePreview(at: index)
                        }
                        videoAndMixedSection
                    }
                }
                .padding(20)
            }
            .id(currentPage)
            .onChange(of: model.videoImageInfiniteScroll) { _, _ in currentPage = 0 }

            Divider()
            bottomActionBar
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Button {
                model.clearResolveResult()
            } label: {
                Label("返回解析", systemImage: "chevron.left")
            }
            .buttonStyle(.bordered)

            PlatformBadge.forVideo(result.platform)

            VStack(alignment: .leading, spacing: 2) {
                Text(result.title.isEmpty ? "\(result.platform.displayName)作品" : result.title)
                    .font(.headline)
                    .lineLimit(1)
                Text(result.hasQualityOptions ? "1 个视频 · \(result.medias.count) 种画质，按分辨率从高到低排列" : "共 \(result.medias.count) 个媒体项")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if let entry = ResolveHistoryRecord.make(link: result.originalUrl, title: result.title) {
                let saved = model.bookmarkedResources.contains(entry.id)
                Button { model.bookmarkHistory(entry) } label: {
                    Label(saved ? "已收藏" : "收藏", systemImage: saved ? "bookmark.fill" : "bookmark")
                }
                .disabled(saved)
            }
            if result.medias.count > 1 {
                Toggle(isOn: $isMultiSelect) {
                    Label("多选", systemImage: "checklist")
                }
                .toggleStyle(.button)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var metaCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if !result.author.isEmpty {
                    Label(result.author, systemImage: "person.circle")
                        .font(.subheadline.weight(.medium))
                }
                if result.timestampSeconds > 0 {
                    Text(formatDate(result.timestampSeconds))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if !caption.isEmpty {
                    Button("复制文案") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(caption, forType: .string)
                        model.showToast("文案已复制")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if !caption.isEmpty {
                let isLong = caption.count > 90
                Text(caption)
                    .font(.callout)
                    .lineLimit(isExpandedCaption || !isLong ? nil : 3)
                    .textSelection(.enabled)
                if isLong {
                    Button(isExpandedCaption ? "收起文案" : "展开全部") {
                        isExpandedCaption.toggle()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private var imageGallerySection: some View {
        VStack(spacing: 14) {
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                ForEach(visibleIndices, id: \.self) { idx in
                    let media = result.medias[idx]
                    ZStack(alignment: .topLeading) {
                        AsyncAuthImage(url: media.url, headers: media.headers, cornerRadius: 10)
                            .aspectRatio(1, contentMode: .fit)
                            .onTapGesture {
                                if isMultiSelect {
                                    toggle(media.id)
                                } else {
                                    openGalleryPreview(startAt: idx)
                                }
                            }

                        HStack {
                            Text("\(idx + 1)/\(result.medias.count)")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.65), in: Capsule())
                                .foregroundStyle(.white)
                            if !media.motionUrl.isEmpty {
                                Text("实况")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(.blue.opacity(0.85), in: Capsule())
                                    .foregroundStyle(.white)
                            }
                            Spacer()
                        }
                        .padding(8)

                        VStack {
                            Spacer()
                            HStack {
                                Spacer()
                                if isMultiSelect {
                                    Image(systemName: selectedIds.contains(media.id) ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundStyle(selectedIds.contains(media.id) ? Color.accentColor : .white)
                                        .padding(8)
                                } else {
                                    Button {
                                        Task { await downloadSingle(media) }
                                    } label: {
                                        Image(systemName: "arrow.down.circle.fill")
                                            .font(.title2)
                                            .foregroundStyle(.white, .black.opacity(0.6))
                                    }
                                    .buttonStyle(.plain)
                                    .padding(8)
                                }
                            }
                        }
                    }
                }
            }

            if pageCount > 1 {
                HStack {
                    Button("上一页") { currentPage = max(0, currentPage - 1) }
                        .disabled(currentPage == 0)
                    Spacer()
                    Text("第 \(currentPage + 1) / \(pageCount) 页")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("下一页") { currentPage = min(pageCount - 1, currentPage + 1) }
                        .disabled(currentPage >= pageCount - 1)
                }
                .padding(.top, 4)
            }
        }
    }

    private func inlinePreview(at index: Int) -> some View {
        let media = result.medias[index]
        return VStack(spacing: 8) {
            Color.black
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    if let inlineItem {
                        ProxyAVPlayerPane(item: inlineItem)
                    } else {
                        if !result.coverUrl.isEmpty {
                            AsyncAuthImage(url: result.coverUrl, headers: media.headers, cornerRadius: 0, fit: true)
                        }
                        Button {
                            inlineItem = previewItem(media)
                        } label: {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 48)).foregroundStyle(.white, .black.opacity(0.55))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("播放视频")
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .frame(maxWidth: 520)
            if videoIndices.count > 1 {
                HStack {
                    Picker(result.hasQualityOptions ? "清晰度" : "视频", selection: Binding(
                        get: { index },
                        set: { next in
                            videoIndex = next
                            if inlineItem != nil { inlineItem = previewItem(result.medias[next]) }
                        }
                    )) {
                        ForEach(videoIndices, id: \.self) { i in
                            let item = result.medias[i]
                            let name = item.partLabel.isEmpty ? item.fileName : item.partLabel
                            Text(result.hasQualityOptions ? item.quality : name).tag(i)
                        }
                    }
                    Button("下载当前项") { Task { await downloadSingle(media) } }
                }
                .frame(maxWidth: 520)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var videoAndMixedSection: some View {
        LazyVStack(spacing: 10) {
            ForEach(result.medias.indices, id: \.self) { idx in
                let media = result.medias[idx]
                HStack(spacing: 12) {
                    if isMultiSelect {
                        Toggle(media.fileName, isOn: Binding(
                            get: { selectedIds.contains(media.id) },
                            set: { selected in
                                if selected { selectedIds.insert(media.id) } else { selectedIds.remove(media.id) }
                            }
                        ))
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                    }
                    if !result.coverUrl.isEmpty && media.kind == .video {
                        AsyncAuthImage(url: result.coverUrl, headers: media.headers, cornerRadius: 6, placeholderSymbol: "film")
                            .frame(width: 72, height: 48)
                    } else if media.kind == .image {
                        AsyncAuthImage(url: media.url, headers: media.headers, cornerRadius: 6)
                            .frame(width: 72, height: 48)
                    } else {
                        Image(systemName: media.kind == .audio ? "waveform" : "film")
                            .frame(width: 40, height: 40)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(media.partLabel.isEmpty ? media.fileName : media.partLabel)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(model.fileNameLines)
                            .truncationMode(.middle)
                            .help(media.fileName)
                        HStack(spacing: 8) {
                            Text(media.kind == .video ? "视频" : (media.kind == .audio ? "音频" : "图片"))
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                            if !media.quality.isEmpty {
                                Text(media.quality)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if media.size > 0 {
                                Text(FormattingHelpers.formatBytes(media.size))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if media.isHls {
                                Text("HLS")
                                    .font(.caption2)
                                    .foregroundStyle(.purple)
                            }
                            if !media.audioUrl.isEmpty {
                                Text("DASH 音视频合轨")
                                    .font(.caption2)
                                    .foregroundStyle(.pink)
                            }
                        }
                    }

                    Spacer()

                    Button {
                        openGalleryPreview(startAt: idx)
                    } label: {
                        Image(systemName: "eye")
                    }
                    .buttonStyle(.bordered)
                    .help("在线预览")

                    if media.kind == .video {
                        Button {
                            Task { await downloadAudioOnly(media) }
                        } label: {
                            Image(systemName: "music.note")
                        }
                        .buttonStyle(.bordered)
                        .help("仅提取并下载音频 (M4A)")
                    }

                    Button {
                        Task { await downloadSingle(media) }
                    } label: {
                        Label("下载", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(10)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private var bottomActionBar: some View {
        HStack {
            if isMultiSelect {
                Button(selectedIds.count == result.medias.count ? "取消全选" : "全选 (\(result.medias.count))") {
                    if selectedIds.count == result.medias.count {
                        selectedIds.removeAll()
                    } else {
                        selectedIds = Set(result.medias.map(\.id))
                    }
                }
                Spacer()
                Button("下载已选 (\(selectedIds.count))") {
                    let chosen = result.medias.filter { selectedIds.contains($0.id) }
                    Task { await downloadBatch(chosen) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedIds.isEmpty)
            } else {
                Text("平台：\(result.platform.displayName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if result.hasQualityOptions, let best = result.medias.first {
                    Button("下载全部画质") { Task { await downloadBatch(result.medias) } }
                    Button("下载最高画质 · \(best.quality)") { Task { await downloadSingle(best) } }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("下载全部 (\(result.medias.count))") {
                        Task { await downloadBatch(result.medias) }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func toggle(_ id: String) {
        if selectedIds.contains(id) { selectedIds.remove(id) } else { selectedIds.insert(id) }
    }

    private func previewItem(_ media: VideoMedia) -> PreviewMediaItem {
        if !media.motionUrl.isEmpty {
            return PreviewMediaItem(title: media.fileName, kind: .video, url: media.motionUrl, headers: media.headers)
        }
        let kind: PreviewKind = media.kind == .audio ? .audio : (media.kind == .video ? .video : .image)
        return PreviewMediaItem(
            title: media.fileName, kind: kind, url: media.url, headers: media.headers,
            isHls: media.isHls, audioUrl: media.audioUrl, audioHeaders: media.audioHeaders
        )
    }

    private func openGalleryPreview(startAt idx: Int) {
        inlineItem = nil
        let items = result.medias.map(previewItem)
        model.activePreview = PreviewSession(
            items: items,
            initialIndex: idx,
            onDownloadAtIndex: { index in
                guard index >= 0 && index < result.medias.count else { return }
                let m = result.medias[index]
                Task { await downloadSingle(m) }
            }
        )
    }

    private func downloadSingle(_ media: VideoMedia, audioOnly: Bool = false) async {
        let name: String
        if audioOnly {
            let stem = (media.fileName as NSString).deletingPathExtension
            name = "\(stem)_音频.m4a"
        } else {
            name = media.fileName
        }
        do {
            try await model.enqueueMedia(media, name: name, audioOnly: audioOnly)
            model.refreshTasks()
            model.showToast("已加入下载队列：\(name)")
        } catch {
            model.showError(error.localizedDescription)
        }
    }

    private func downloadAudioOnly(_ media: VideoMedia) async {
        await downloadSingle(media, audioOnly: true)
    }

    private func downloadBatch(_ items: [VideoMedia]) async {
        guard !items.isEmpty else { return }
        let useFolder = items.count > 1 && model.settings.batchDownloadFolderEnabled
        let folder = useFolder ? MediaNaming.folderName(for: result) : ""
        var queued = 0
        for media in items {
            let finalName = folder.isEmpty ? media.fileName : "\(folder)/\(media.fileName)"
            do {
                try await model.enqueueMedia(media, name: finalName)
                queued += 1
            } catch {
                model.showError(error.localizedDescription, title: "已添加 \(queued) 项，其余媒体未加入队列")
                break
            }
        }
        model.refreshTasks()
        guard queued > 0 else { return }
        model.showToast("已批量添加 \(queued) 个媒体到下载队列")
        model.sidebarSelection = .tab(.downloads)
    }

    private func formatDate(_ sec: Int64) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm"
        return fmt.string(from: Date(timeIntervalSince1970: TimeInterval(sec)))
    }
}
