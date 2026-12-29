// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Platform artwork: CYQawa/YunX @ 0a651c4 (PlatformLogos.kt and res/drawable/logo_*.png).
// logo_wechat_mp.png rendered from CYQawa/YunX @ ae85eb0 (res/drawable/logo_wechat_mp.xml).

import AppKit
import SwiftUI
import YunXCore

public struct PlatformBadge: View {
    private enum Artwork {
        case logo(name: String, dimmed: Bool)
        case symbol(name: String, color: Color)
    }

    private let title: String
    private let artwork: Artwork
    @Environment(\.colorScheme) private var colorScheme

    // SwiftPM locates its bundle beside the executable in development. The app stores it in Contents/Resources.
    private static let logoBundle: Bundle = {
        if let url = Bundle.main.url(forResource: "YunXMacOS_YunXApp", withExtension: "bundle"),
           let bundle = Bundle(url: url) {
            return bundle
        }
        return .module
    }()

    private static let logos: [String: NSImage] = {
        // These PNGs are bundled as files, outside an asset catalog.
        let files = logoBundle.urls(forResourcesWithExtension: "png", subdirectory: nil) ?? []
        return Dictionary(uniqueKeysWithValues: files.compactMap { file in
            guard let image = NSImage(contentsOf: file) else { return nil }
            return (file.deletingPathExtension().lastPathComponent, image)
        })
    }()

    public init(title: String, color: Color, symbolName: String) {
        self.title = title
        self.artwork = .symbol(name: symbolName, color: color)
    }

    private init(title: String, logoName: String, dimmed: Bool) {
        self.title = title
        self.artwork = .logo(name: logoName, dimmed: dimmed)
    }

    public var body: some View {
        Group {
            switch artwork {
            case .logo(let name, let dimmed):
                if let logo = Self.logos[name] {
                    Image(nsImage: logo)
                        .renderingMode(name == "logo_github" ? .template : .original)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
                        .opacity(dimmed ? 0.45 : 1)
                }
            case .symbol(let name, let color):
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(color.gradient.opacity(0.92))
                    Image(systemName: name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: 32, height: 32)
        .accessibilityLabel(title)
    }

    public static func forCloud(_ platform: CloudPlatform, dimmed: Bool = false) -> PlatformBadge {
        // Keep the drawable names used by Android's PlatformLogos.kt.
        let name = platform == .pan123 ? "logo_123pan" : "logo_\(platform.rawValue)"
        return PlatformBadge(title: platform.displayName, logoName: name, dimmed: dimmed)
    }

    public static func forShare(_ platform: SharePlatform, dimmed: Bool = false) -> PlatformBadge {
        if let cloud = platform.cloudPlatform {
            return forCloud(cloud, dimmed: dimmed)
        }
        return PlatformBadge(title: platform.displayName, logoName: "logo_github", dimmed: dimmed)
    }

    public static func forVideo(_ platform: VideoPlatform, dimmed: Bool = false) -> PlatformBadge {
        PlatformBadge(title: platform.displayName, logoName: "logo_\(platform.rawValue.lowercased())", dimmed: dimmed)
    }

    public static func forDownloadPlatform(_ raw: String) -> PlatformBadge {
        if raw == DownloadPlatform.magnet {
            return PlatformBadge(title: "磁力下载", color: .purple, symbolName: "link.circle.fill")
        }
        if raw == DownloadPlatform.github {
            return forShare(.github)
        }
        if raw == DownloadPlatform.video {
            return PlatformBadge(title: "视频图集", color: .pink, symbolName: "film.fill")
        }
        if let cloud = CloudPlatform.from(raw: raw) {
            return forCloud(cloud)
        }
        return PlatformBadge(title: "直链下载", color: .teal, symbolName: "arrow.down.doc.fill")
    }
}
