// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import SwiftUI
import YunXCore

public struct PlatformBadge: View {
    public let title: String
    public let shortCode: String
    public let color: Color
    public let symbolName: String
    public let dimmed: Bool

    public init(title: String, shortCode: String, color: Color, symbolName: String, dimmed: Bool = false) {
        self.title = title
        self.shortCode = shortCode
        self.color = color
        self.symbolName = symbolName
        self.dimmed = dimmed
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(color.gradient.opacity(dimmed ? 0.35 : 0.92))
                .frame(width: 32, height: 32)
            Image(systemName: symbolName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(dimmed ? 0.7 : 1.0))
        }
        .accessibilityLabel(title)
    }

    public static func forCloud(_ platform: CloudPlatform, dimmed: Bool = false) -> PlatformBadge {
        switch platform {
        case .quark: return PlatformBadge(title: platform.displayName, shortCode: "夸克", color: Color(red: 0.16, green: 0.45, blue: 0.96), symbolName: "sparkle", dimmed: dimmed)
        case .uc: return PlatformBadge(title: platform.displayName, shortCode: "UC", color: Color(red: 0.95, green: 0.50, blue: 0.14), symbolName: "circle.hexagongrid.fill", dimmed: dimmed)
        case .xunlei: return PlatformBadge(title: platform.displayName, shortCode: "迅雷", color: Color(red: 0.10, green: 0.56, blue: 0.95), symbolName: "bolt.fill", dimmed: dimmed)
        case .baidu: return PlatformBadge(title: platform.displayName, shortCode: "百度", color: Color(red: 0.12, green: 0.40, blue: 0.92), symbolName: "cloud.fill", dimmed: dimmed)
        case .c139: return PlatformBadge(title: platform.displayName, shortCode: "139", color: Color(red: 0.08, green: 0.65, blue: 0.48), symbolName: "antenna.radiowaves.left.and.right", dimmed: dimmed)
        case .pan123: return PlatformBadge(title: platform.displayName, shortCode: "123", color: Color(red: 0.27, green: 0.48, blue: 0.96), symbolName: "number.square.fill", dimmed: dimmed)
        case .pan115: return PlatformBadge(title: platform.displayName, shortCode: "115", color: Color(red: 0.18, green: 0.62, blue: 0.86), symbolName: "tray.full.fill", dimmed: dimmed)
        case .guangya: return PlatformBadge(title: platform.displayName, shortCode: "光鸭", color: Color(red: 0.92, green: 0.68, blue: 0.12), symbolName: "sun.max.fill", dimmed: dimmed)
        case .ilanzou: return PlatformBadge(title: platform.displayName, shortCode: "优享", color: Color(red: 0.35, green: 0.45, blue: 0.90), symbolName: "paperplane.fill", dimmed: dimmed)
        case .lanzou: return PlatformBadge(title: platform.displayName, shortCode: "蓝奏", color: Color(red: 0.25, green: 0.52, blue: 0.88), symbolName: "wind", dimmed: dimmed)
        }
    }

    public static func forShare(_ platform: SharePlatform, dimmed: Bool = false) -> PlatformBadge {
        if let cloud = platform.cloudPlatform {
            return forCloud(cloud, dimmed: dimmed)
        }
        return PlatformBadge(title: "GitHub", shortCode: "GH", color: Color(red: 0.20, green: 0.22, blue: 0.26), symbolName: "chevron.left.forwardslash.chevron.right", dimmed: dimmed)
    }

    public static func forVideo(_ platform: VideoPlatform, dimmed: Bool = false) -> PlatformBadge {
        switch platform {
        case .douyin: return PlatformBadge(title: platform.displayName, shortCode: "抖音", color: Color(red: 0.12, green: 0.12, blue: 0.16), symbolName: "music.note", dimmed: dimmed)
        case .kuaishou: return PlatformBadge(title: platform.displayName, shortCode: "快手", color: Color(red: 0.95, green: 0.36, blue: 0.12), symbolName: "video.fill", dimmed: dimmed)
        case .weibo: return PlatformBadge(title: platform.displayName, shortCode: "微博", color: Color(red: 0.88, green: 0.20, blue: 0.22), symbolName: "eye.fill", dimmed: dimmed)
        case .acfun: return PlatformBadge(title: platform.displayName, shortCode: "AcFun", color: Color(red: 0.96, green: 0.28, blue: 0.38), symbolName: "tv.fill", dimmed: dimmed)
        case .bilibili: return PlatformBadge(title: platform.displayName, shortCode: "B站", color: Color(red: 0.98, green: 0.45, blue: 0.60), symbolName: "play.tv.fill", dimmed: dimmed)
        case .xhs: return PlatformBadge(title: platform.displayName, shortCode: "小红书", color: Color(red: 0.96, green: 0.16, blue: 0.24), symbolName: "photo.stack.fill", dimmed: dimmed)
        case .pixiv: return PlatformBadge(title: platform.displayName, shortCode: "Pixiv", color: Color(red: 0.00, green: 0.59, blue: 0.98), symbolName: "paintbrush.fill", dimmed: dimmed)
        }
    }

    public static func forDownloadPlatform(_ raw: String) -> PlatformBadge {
        if raw == DownloadPlatform.magnet {
            return PlatformBadge(title: "磁力下载", shortCode: "BT", color: .purple, symbolName: "link.circle.fill")
        }
        if raw == DownloadPlatform.github {
            return PlatformBadge(title: "GitHub", shortCode: "GH", color: Color(red: 0.20, green: 0.22, blue: 0.26), symbolName: "chevron.left.forwardslash.chevron.right")
        }
        if raw == DownloadPlatform.video {
            return PlatformBadge(title: "视频图集", shortCode: "VID", color: .pink, symbolName: "film.fill")
        }
        if let cloud = CloudPlatform.from(raw: raw) {
            return forCloud(cloud)
        }
        return PlatformBadge(title: "直链下载", shortCode: "HTTP", color: .teal, symbolName: "arrow.down.doc.fill")
    }
}
