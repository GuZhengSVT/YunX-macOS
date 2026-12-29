// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (VideoModels.kt)

import Foundation

public enum VideoMediaKind: String, Codable, Sendable {
    case video = "VIDEO"
    case image = "IMAGE"
    case audio = "AUDIO"
}

public struct VideoMedia: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { "\(kind.rawValue)|\(url)|\(audioUrl)|\(motionUrl)|\(fileName)" }
    public let kind: VideoMediaKind
    public let url: String
    public let fileName: String
    public let size: Int64
    public let quality: String
    public let partLabel: String
    public let headers: [String: String]
    public let isHls: Bool
    public let audioUrl: String
    public let audioHeaders: [String: String]
    public let motionUrl: String

    public init(
        kind: VideoMediaKind,
        url: String,
        fileName: String,
        size: Int64 = 0,
        quality: String = "",
        partLabel: String = "",
        headers: [String: String] = [:],
        isHls: Bool = false,
        audioUrl: String = "",
        audioHeaders: [String: String] = [:],
        motionUrl: String = ""
    ) {
        self.kind = kind
        self.url = url
        self.fileName = fileName
        self.size = size
        self.quality = quality
        self.partLabel = partLabel
        self.headers = headers
        self.isHls = isHls
        self.audioUrl = audioUrl
        self.audioHeaders = audioHeaders
        self.motionUrl = motionUrl
    }

    public func withUrls(url: String, audioUrl: String? = nil) -> VideoMedia {
        VideoMedia(
            kind: kind,
            url: url,
            fileName: fileName,
            size: size,
            quality: quality,
            partLabel: partLabel,
            headers: headers,
            isHls: isHls,
            audioUrl: audioUrl ?? self.audioUrl,
            audioHeaders: audioHeaders,
            motionUrl: motionUrl
        )
    }

    public func withFileName(_ fileName: String) -> VideoMedia {
        VideoMedia(
            kind: kind,
            url: url,
            fileName: fileName,
            size: size,
            quality: quality,
            partLabel: partLabel,
            headers: headers,
            isHls: isHls,
            audioUrl: audioUrl,
            audioHeaders: audioHeaders,
            motionUrl: motionUrl
        )
    }
}

public struct VideoParseResult: Equatable, Sendable {
    public let platform: VideoPlatform
    public let title: String
    public let text: String
    public let author: String
    public let authorId: String
    public let authorAvatar: String
    public let coverUrl: String
    public let timestampSeconds: Int64
    public let medias: [VideoMedia]
    public let originalUrl: String
    public let notice: String?

    public init(
        platform: VideoPlatform,
        title: String,
        text: String = "",
        author: String = "",
        authorId: String = "",
        authorAvatar: String = "",
        coverUrl: String = "",
        timestampSeconds: Int64 = 0,
        medias: [VideoMedia],
        originalUrl: String,
        notice: String? = nil
    ) {
        self.platform = platform
        self.title = title
        self.text = text
        self.author = author
        self.authorId = authorId
        self.authorAvatar = authorAvatar
        self.coverUrl = coverUrl
        self.timestampSeconds = timestampSeconds
        self.medias = medias
        self.originalUrl = originalUrl
        self.notice = notice
    }

    public var hasQualityOptions: Bool {
        platform == .xhs && medias.count > 1 && medias.allSatisfy { $0.kind == .video }
    }

    public var isImageNote: Bool {
        !medias.isEmpty && medias.allSatisfy { $0.kind == .image }
    }

    public func withMedias(_ medias: [VideoMedia]) -> VideoParseResult {
        VideoParseResult(
            platform: platform,
            title: title,
            text: text,
            author: author,
            authorId: authorId,
            authorAvatar: authorAvatar,
            coverUrl: coverUrl,
            timestampSeconds: timestampSeconds,
            medias: medias,
            originalUrl: originalUrl,
            notice: notice
        )
    }
}

public enum VideoParseErrorKind: String, Sendable {
    case blocked
    case notFound
    case network
    case unsupported
    case unknown
}

public struct VideoParseError: LocalizedError, Sendable {
    public let kind: VideoParseErrorKind
    public let message: String

    public init(kind: VideoParseErrorKind, message: String) {
        self.kind = kind
        self.message = message
    }

    public var errorDescription: String? { message }
}

public struct DetectedVideoLink: Equatable, Sendable {
    public let platform: VideoPlatform
    public let kind: String
    public let id: String
    public let url: String
    public let isShortLink: Bool

    public init(platform: VideoPlatform, kind: String, id: String, url: String, isShortLink: Bool = false) {
        self.platform = platform
        self.kind = kind
        self.id = id
        self.url = url
        self.isShortLink = isShortLink
    }
}
