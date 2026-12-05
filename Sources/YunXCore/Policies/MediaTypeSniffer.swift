// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (MediaTypeSniffer.kt)

import Foundation

public enum MediaTypeSniffer {
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif", "bmp"]

    public static func sniffImageExtension(head: Data) -> String? {
        let bytes = [UInt8](head)
        if bytes.count >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return "jpg"
        }
        if bytes.count >= 8 &&
            bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47 &&
            bytes[4] == 0x0D && bytes[5] == 0x0A && bytes[6] == 0x1A && bytes[7] == 0x0A {
            return "png"
        }
        if bytes.count >= 12 &&
            bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 &&
            bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50 {
            return "webp"
        }
        if bytes.count >= 4 && bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 {
            return "gif"
        }
        if bytes.count >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D {
            return "bmp"
        }
        return nil
    }

    public static func correctImageName(firstPartURL: URL, fileName: String) -> String {
        guard let dot = fileName.lastIndex(of: ".") else { return fileName }
        let currentExt = String(fileName[fileName.index(after: dot)...]).lowercased()
        guard imageExtensions.contains(currentExt) else { return fileName }

        guard let handle = try? FileHandle(forReadingFrom: firstPartURL) else { return fileName }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 16), let real = sniffImageExtension(head: head) else {
            return fileName
        }
        if real == currentExt || (currentExt == "jpeg" && real == "jpg") {
            return fileName
        }
        return String(fileName[..<dot]) + "." + real
    }
}
