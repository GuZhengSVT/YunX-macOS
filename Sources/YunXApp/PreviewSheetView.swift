// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import AVFoundation
import AVKit
import SwiftUI
import YunXCore
import YunXEngine

public struct PreviewSheetView: View {
    @ObservedObject public var model: AppModel
    public let session: PreviewSession
    @Environment(\.dismiss) private var dismiss

    @State private var currentIndex: Int

    public init(model: AppModel, session: PreviewSession) {
        self.model = model
        self.session = session
        self._currentIndex = State(initialValue: session.initialIndex)
    }

    private var currentItem: PreviewMediaItem? {
        guard session.items.indices.contains(currentIndex) else { return nil }
        return session.items[currentIndex]
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(currentItem?.title ?? "媒体预览")
                    .font(.headline)
                    .lineLimit(1)
                if session.items.count > 1 {
                    Text("\(currentIndex + 1) / \(session.items.count)")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.16), in: Capsule())
                }
                Spacer()
                if session.items.count > 1 {
                    Button {
                        currentIndex = max(0, currentIndex - 1)
                    } label: { Image(systemName: "chevron.left") }
                    .disabled(currentIndex == 0)
                    .keyboardShortcut(.leftArrow, modifiers: [])

                    Button {
                        currentIndex = min(session.items.count - 1, currentIndex + 1)
                    } label: { Image(systemName: "chevron.right") }
                    .disabled(currentIndex >= session.items.count - 1)
                    .keyboardShortcut(.rightArrow, modifiers: [])
                }
                if let onDl = session.onDownloadAtIndex {
                    Button {
                        onDl(currentIndex)
                    } label: {
                        Label("下载当前项", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.bordered)
                }
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)

            Divider()

            if let item = currentItem {
                switch item.kind {
                case .image:
                    ZoomableImagePane(url: item.url, headers: item.headers)
                case .video, .audio:
                    ProxyAVPlayerPane(item: item)
                case .text:
                    TextPreviewPane(title: item.title, url: item.url, headers: item.headers)
                }
            }
        }
        .frame(minWidth: 820, minHeight: 580)
    }
}

private struct ZoomableImagePane: View {
    let url: String
    let headers: [String: String]

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            ScrollView([.horizontal, .vertical]) {
                AsyncAuthImage(url: url, headers: headers, cornerRadius: 0, fit: true)
                    .scaledToFit()
                    .frame(minWidth: 780 * scale, minHeight: 500 * scale)
                    .scaleEffect(scale)
                    .gesture(
                        MagnifyGesture()
                            .onChanged { val in
                                scale = min(5.0, max(1.0, lastScale * val.magnification))
                            }
                            .onEnded { _ in
                                lastScale = scale
                            }
                    )
            }
            HStack(spacing: 8) {
                Button("-") {
                    scale = max(1.0, scale - 0.5)
                    lastScale = scale
                }
                Text("\(Int(scale * 100))%")
                    .font(.caption.monospacedDigit())
                    .frame(width: 48)
                Button("+") {
                    scale = min(5.0, scale + 0.5)
                    lastScale = scale
                }
                if scale > 1.01 {
                    Button("还原") {
                        scale = 1.0
                        lastScale = 1.0
                    }
                }
            }
            .padding(8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .padding(16)
        }
        .onChange(of: url) { _, _ in
            scale = 1.0
            lastScale = 1.0
        }
    }
}

struct ProxyAVPlayerPane: View {
    let item: PreviewMediaItem
    @State private var player: AVPlayer?
    @State private var proxyURL: URL?
    @State private var errorMsg: String?

    var body: some View {
        ZStack {
            Color.black
            if let errorMsg {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.orange)
                    Text(errorMsg)
                        .foregroundStyle(.white)
                }
            } else if let player {
                AVPlayerContainer(player: player)
            } else {
                ProgressView("正在缓冲媒体流…")
                    .controlSize(.large)
                    .tint(.white)
            }
        }
        .task(id: item.id) {
            await preparePlayer()
        }
        .onDisappear { resetPlayer() }
    }

    private func resetPlayer() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        if let proxyURL { LocalMediaProxy.shared.unregister(proxyURL) }
        proxyURL = nil
    }

    private func preparePlayer() async {
        resetPlayer()
        errorMsg = nil
        do {
            let entry = ProxyMediaEntry(
                url: item.url,
                headers: item.headers,
                isHls: item.isHls,
                mimeTypeHint: item.audioUrl.isEmpty ? nil : "video/mp4",
                audioUrl: item.audioUrl.isEmpty ? nil : item.audioUrl,
                audioHeaders: item.audioHeaders
            )
            let localURL = try await LocalMediaProxy.shared.register(entry)
            var installed = false
            defer { if !installed { LocalMediaProxy.shared.unregister(localURL) } }
            try Task.checkCancellation()
            let avPlayer: AVPlayer
            if item.audioUrl.isEmpty {
                avPlayer = AVPlayer(url: localURL)
            } else {
                let composition = try await DashMuxer.previewComposition(videoURL: localURL)
                try Task.checkCancellation()
                avPlayer = AVPlayer(playerItem: AVPlayerItem(asset: composition))
            }
            installed = true
            proxyURL = localURL
            avPlayer.automaticallyWaitsToMinimizeStalling = true
            self.player = avPlayer
            avPlayer.play()
        } catch {
            guard !Task.isCancelled else { return }
            errorMsg = "无法播放媒体：\(error.localizedDescription)"
        }
    }
}

private struct AVPlayerContainer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: ()) {
        nsView.player?.pause()
        nsView.player = nil
    }
}

private struct TextPreviewPane: View {
    let title: String
    let url: String
    let headers: [String: String]

    @State private var result: TextPreviewResult?
    @State private var errorMsg: String?
    @State private var loading = true

    var body: some View {
        VStack(spacing: 0) {
            if let res = result {
                HStack {
                    Text("编码：\(res.encodingName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if res.truncated {
                        Label("已截取前 512 KB 内容预览", systemImage: "scissors")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color(nsColor: .controlBackgroundColor))

                Divider()

                ScrollView {
                    if PreviewTypes.isMarkdown(title),
                       let attr = try? AttributedString(markdown: res.content, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
                        Text(attr)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    } else {
                        Text(res.content)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(16)
                    }
                }
            } else if let errorMsg {
                ContentUnavailableView("无法预览文本", systemImage: "doc.text.fill", description: Text(errorMsg))
            } else if loading {
                ProgressView("正在加载前 512 KB 文本内容…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: url) {
            loading = true
            errorMsg = nil
            do {
                result = try await PreviewTextLoader.load(url: url, headers: headers)
            } catch {
                errorMsg = error.localizedDescription
            }
            loading = false
        }
    }
}
