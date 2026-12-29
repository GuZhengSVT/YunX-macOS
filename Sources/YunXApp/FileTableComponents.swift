// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import AppKit
import SwiftUI
import YunXCore
import YunXEngine
import YunXPlatforms

public struct CrumbItem: Identifiable, Hashable {
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

public struct CrumbBar: View {
    public let crumbs: [CrumbItem]
    public let onSelect: (Int) -> Void

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(crumbs.enumerated()), id: \.offset) { idx, crumb in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        onSelect(idx)
                    } label: {
                        Text(crumb.title)
                            .font(.subheadline)
                            .fontWeight(idx == crumbs.count - 1 ? .semibold : .regular)
                            .foregroundStyle(idx == crumbs.count - 1 ? Color.primary : Color.accentColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(idx == crumbs.count - 1 ? Color.secondary.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

@MainActor
private final class ImageMemoryCache {
    static let shared = ImageMemoryCache()
    private let cache = NSCache<NSString, NSImage>()
    init() { cache.countLimit = 200 }
    func get(_ key: String) -> NSImage? { cache.object(forKey: key as NSString) }
    func set(_ img: NSImage, for key: String) { cache.setObject(img, forKey: key as NSString) }
}

public struct AsyncAuthImage: View {
    public let url: String
    public let headers: [String: String]
    public let cornerRadius: CGFloat
    public let placeholderSymbol: String
    public let fit: Bool

    @State private var image: NSImage?
    @State private var failed = false

    public init(url: String, headers: [String: String] = [:], cornerRadius: CGFloat = 8, placeholderSymbol: String = "photo", fit: Bool = false) {
        self.url = url
        self.headers = headers
        self.cornerRadius = cornerRadius
        self.placeholderSymbol = placeholderSymbol
        self.fit = fit
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.secondary.opacity(0.1))
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: fit ? .fit : .fill)
                    .clipped()
            } else if failed {
                Image(systemName: "photo.badge.exclamationmark")
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: placeholderSymbol)
                    .foregroundStyle(.secondary.opacity(0.6))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: url) {
            await load()
        }
    }

    private func load() async {
        image = nil
        failed = false
        let httpsUrl = PlatformHelpers.ensureHttps(url)
        guard !httpsUrl.isEmpty, let u = URL(string: httpsUrl) else {
            failed = true
            return
        }
        if let cached = ImageMemoryCache.shared.get(httpsUrl) {
            image = cached
            return
        }
        var hdrs = headers
        if hdrs["User-Agent"] == nil {
            hdrs["User-Agent"] = PlatformHelpers.chromeDesktopUA
        }
        do {
            let resp = try await HTTPClient.shared.get(u, headers: hdrs)
            guard !Task.isCancelled else { return }
            guard resp.isSuccessful, let nsImg = NSImage(data: resp.data) else {
                failed = true
                return
            }
            ImageMemoryCache.shared.set(nsImg, for: httpsUrl)
            image = nsImg
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }
}

public struct DownloadLinkSheet: View {
    @ObservedObject public var model: AppModel
    public let prompt: DownloadLinkPrompt
    @Environment(\.dismiss) private var dismiss

    @State private var didStart = false

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                PlatformBadge.forShare(prompt.platform)
                VStack(alignment: .leading, spacing: 2) {
                    Text(prompt.file.fname)
                        .font(.headline)
                        .lineLimit(model.fileNameLines)
                        .help(prompt.file.fname)
                    Text(prompt.link.size > 0 ? FormattingHelpers.formatBytes(prompt.link.size) : "大小未知")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if prompt.platform == .baidu && prompt.file.fsize > 300 * 1024 * 1024 && !model.settings.baiduLimitHintDismissed {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("百度网盘大文件限速提示")
                            .font(.subheadline.weight(.semibold))
                        Text("非 SVIP 账号下载超过 300 MB 的文件可能触发服务端限速或分片超时，可随时在「下载设置」中调整线程数。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("不再提示") {
                        model.settings.baiduLimitHintDismissed = true
                    }
                    .font(.caption)
                }
                .padding(10)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(prompt.link.baiduPlan == nil ? "直链地址" : "优先使用 P2P 下载，预览和复制使用以下 CDN 直链")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Text(prompt.link.downloadUrl)
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("复制") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(prompt.link.downloadUrl, forType: .string)
                        model.showToast("直链已复制到剪贴板")
                    }
                }
                .padding(8)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            }

            if !prompt.altSources.isEmpty {
                Label("已预取 \(prompt.altSources.count) 个备用同盘源，可参与 C2 多源加速下载", systemImage: "bolt.horizontal.circle")
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            HStack {
                Spacer()
                Button("取消") {
                    if !didStart {
                        prompt.onCancelCleanup()
                    }
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("开始下载") {
                    didStart = true
                    prompt.onStart()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onDisappear {
            if !didStart {
                prompt.onCancelCleanup()
            }
        }
    }
}

public struct CreateShareSheet: View {
    public let title: String
    public let passcodeMode: PasscodeMode
    public let expireOptions: [Int]
    public let onConfirm: (String, Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var passcode: String = ""
    @State private var selectedExpire: Int

    public init(
        title: String,
        passcodeMode: PasscodeMode,
        expireOptions: [Int],
        onConfirm: @escaping (String, Int) -> Void
    ) {
        self.title = title
        self.passcodeMode = passcodeMode
        self.expireOptions = expireOptions
        self.onConfirm = onConfirm
        self._selectedExpire = State(initialValue: expireOptions.first ?? ShareExpire.forever)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("创建分享：\(title)")
                .font(.headline)
                .lineLimit(1)

            if !expireOptions.isEmpty {
                Picker("有效期", selection: $selectedExpire) {
                    ForEach(expireOptions, id: \.self) { code in
                        Text(ShareExpire.displayTitle(for: code)).tag(code)
                    }
                }
                .pickerStyle(.segmented)
            }

            switch passcodeMode {
            case .none, .serverGenerated, .unsupported:
                EmptyView()
            case .optional:
                TextField("提取码（可选，留空为公开分享）", text: $passcode)
                    .textFieldStyle(.roundedBorder)
            case .required:
                TextField("提取码（必填，4 位字母或数字）", text: $passcode)
                    .textFieldStyle(.roundedBorder)
            case .requiredOrAuto:
                TextField("提取码（留空将自动生成）", text: $passcode)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("生成分享") {
                    onConfirm(passcode.trimmingCharacters(in: .whitespacesAndNewlines), selectedExpire)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled({
                    if case .required = passcodeMode {
                        return passcode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                    return false
                }())
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

public struct ShareResultSheet: View {
    public let shareInfo: ShareInfo
    public let onCopy: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("分享链接已生成", systemImage: "checkmark.seal.fill")
                .font(.headline)
                .foregroundStyle(.green)

            if let warn = shareInfo.warning, !warn.isEmpty {
                Text(warn)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(8)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
            }

            LabeledContent("链接") {
                Text(shareInfo.shareUrl)
                    .textSelection(.enabled)
                    .font(.system(.body, design: .monospaced))
            }
            if !shareInfo.passcode.isEmpty {
                LabeledContent("提取码") {
                    Text(shareInfo.passcode)
                        .textSelection(.enabled)
                        .font(.system(.body, design: .monospaced).bold())
                }
            }
            LabeledContent("有效期") {
                Text(ShareExpire.displayTitle(for: shareInfo.expiredType))
            }

            HStack {
                Button("复制链接与提取码") {
                    let combined = shareInfo.passcode.isEmpty
                        ? shareInfo.shareUrl
                        : "\(shareInfo.shareUrl) 提取码：\(shareInfo.passcode)"
                    onCopy(combined)
                }
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
