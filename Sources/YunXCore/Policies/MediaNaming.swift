// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (MediaNaming.kt)

import Foundation

public enum MediaNaming {
    public static func platformTag(_ platform: VideoPlatform) -> String {
        platform.namingTag
    }

    public static func kindTag(_ media: VideoMedia) -> String {
        if !media.motionUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "motion"
        }
        switch media.kind {
        case .image: return "photo"
        case .audio: return "audio"
        case .video: return "video"
        }
    }

    public static func folderName(for result: VideoParseResult) -> String {
        let authorPart = buildAuthorPart(author: result.author, authorId: result.authorId)
        let timePart = formatPublishTime(seconds: result.timestampSeconds)
        var parts = [platformTag(result.platform)]
        if !authorPart.isEmpty { parts.append(authorPart) }
        if !timePart.isEmpty { parts.append(timePart) }
        if authorPart.isEmpty && timePart.isEmpty {
            let tail = result.originalUrl
                .split(separator: "/").last.map(String.init)?
                .split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
            let cleaned = DownloadPathPolicy.sanitizeName(tail)
            if !cleaned.isEmpty {
                parts.append(cleaned)
            }
        }
        return String(parts.joined(separator: "_").prefix(80))
    }

    public static func detailed(result: VideoParseResult) -> VideoParseResult {
        let total = result.medias.count
        guard total > 0 else { return result }
        let width = String(total).count
        let authorPart = buildAuthorPart(author: result.author, authorId: result.authorId)
        let titlePart = truncateCodePoints(
            DownloadPathPolicy.sanitizeName(result.title.trimmingCharacters(in: .whitespacesAndNewlines)),
            max: 15
        )
        let platform = platformTag(result.platform)
        let timePart = formatPublishTime(seconds: result.timestampSeconds)

        let updated = result.medias.enumerated().map { index, media -> VideoMedia in
            let seqRaw = String(index + 1)
            let seq = seqRaw.count >= width ? seqRaw : String(repeating: "0", count: width - seqRaw.count) + seqRaw
            let ext = extensionOf(media)
            var segments = [platform]
            if !authorPart.isEmpty { segments.append(authorPart) }
            if !titlePart.isEmpty { segments.append(titlePart) }
            if !timePart.isEmpty { segments.append(timePart) }
            segments.append(kindTag(media))
            // 无论采用哪种命名策略，跳过失败分 P 后都保留原始页码。
            segments.append(media.partLabel.isEmpty ? seq : media.partLabel)
            if result.hasQualityOptions {
                segments.append(media.quality.replacingOccurrences(of: " · ", with: "_").replacingOccurrences(of: ".", with: ""))
            }
            let fileName = segments.joined(separator: "_") + ".\(ext)"
            return media.withFileName(fileName)
        }
        return result.withMedias(updated)
    }

    private static func buildAuthorPart(author: String, authorId: String) -> String {
        let cleanName = truncateCodePoints(
            DownloadPathPolicy.sanitizeName(author.trimmingCharacters(in: .whitespacesAndNewlines)),
            max: 20
        )
        let cleanId = DownloadPathPolicy.sanitizeName(authorId.trimmingCharacters(in: .whitespacesAndNewlines))
        var out = cleanName
        if !cleanId.isEmpty {
            out += "(@\(cleanId))"
        }
        return out
    }

    public static func truncateCodePoints(_ text: String, max: Int) -> String {
        guard !text.isEmpty, text.unicodeScalars.count > max else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.prefix(max)))
    }

    private static func formatPublishTime(seconds: Int64) -> String {
        guard seconds > 0 else { return "" }
        let date = Date(timeIntervalSince1970: TimeInterval(seconds))
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = .current
        fmt.dateFormat = "yyyyMMdd-HHmm"
        return fmt.string(from: date)
    }

    private static func extensionOf(_ media: VideoMedia) -> String {
        if let dot = media.fileName.lastIndex(of: ".") {
            let ext = String(media.fileName[media.fileName.index(after: dot)...])
            if !ext.isEmpty && ext.count <= 5 && ext.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) {
                return ext.lowercased()
            }
        }
        switch media.kind {
        case .image: return "jpg"
        case .audio: return "m4a"
        case .video: return "mp4"
        }
    }
}
