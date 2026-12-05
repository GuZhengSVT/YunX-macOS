// YunX-macOS - Native macOS port of YunX (AGPL-3.0)
// Upstream reference: CYQawa/YunX @ 0a651c4 (MotionPhotoWriter.kt)

import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 将静图 + MP4 动图流式封装为单文件 Motion Photo（兼容 Google Motion Photo + OPPO/realme oplus_8388608 标记）
public enum MotionPhotoWriter {
    private static let xmpIdentifier = Data("http://ns.adobe.com/xap/1.0/\u{0000}".utf8)
    private static let oppoExifHex =
        "FFE100724578696600004D4D002A0000000800040100000400000001000005A001010004000000010000043C" +
        "87690004000000010000003E011200030000000100000000000000000002928600020000000E0000005C" +
        "920800040000000100000000000000006F706C75735F3833383836303800"

    public static func write(stillURL: URL, motionURL: URL, outputURL: URL) -> Bool {
        guard let motionSize = fileSize(motionURL), motionSize > 0 else { return false }
        let prepared = ensureJpegStill(stillURL, workingDir: outputURL.deletingLastPathComponent())
        guard let jpegURL = prepared.url else { return false }
        defer {
            if prepared.isTemporary {
                try? FileManager.default.removeItem(at: jpegURL)
            }
        }

        guard let inHandle = try? FileHandle(forReadingFrom: jpegURL),
              let head = try? inHandle.read(upToCount: 8),
              head.count >= 4,
              head[0] == 0xFF, head[1] == 0xD8 else {
            return false
        }
        try? inHandle.seek(toOffset: 0)

        let insertAt = jfifEndOffset(head: head)
        let dims = imageDimensions(at: jpegURL)
        let xmpSegment = app1Segment(xmp: xmpPacket(videoLength: motionSize))
        let exifSegment = oppoExif(width: dims.width, height: dims.height)

        FileManager.default.createFile(atPath: outputURL.path, contents: nil)
        guard let outHandle = try? FileHandle(forWritingTo: outputURL),
              let motionHandle = try? FileHandle(forReadingFrom: motionURL) else {
            return false
        }
        defer {
            try? inHandle.close()
            try? motionHandle.close()
            try? outHandle.close()
        }

        do {
            let prefixData = try inHandle.read(upToCount: insertAt) ?? Data()
            try outHandle.write(contentsOf: prefixData)
            try outHandle.write(contentsOf: xmpSegment)
            try outHandle.write(contentsOf: exifSegment)

            while let chunk = try inHandle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                try outHandle.write(contentsOf: chunk)
            }
            while let chunk = try motionHandle.read(upToCount: 64 * 1024), !chunk.isEmpty {
                try outHandle.write(contentsOf: chunk)
            }
            return (fileSize(outputURL) ?? 0) > 0
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            return false
        }
    }

    public static func jfifEndOffset(head: Data) -> Int {
        guard head.count >= 6, head[2] == 0xFF, head[3] == 0xE0 else { return 2 }
        let segmentLength = (Int(head[4]) << 8) | Int(head[5])
        return 4 + segmentLength
    }

    public static func oppoExif(width: Int, height: Int) -> Data {
        var data = HashAndCipher.dataFromHex(oppoExifHex) ?? Data()
        if width > 0 && height > 0 && data.count >= 44 {
            data[28] = UInt8((width >> 24) & 0xFF)
            data[29] = UInt8((width >> 16) & 0xFF)
            data[30] = UInt8((width >> 8) & 0xFF)
            data[31] = UInt8(width & 0xFF)
            data[40] = UInt8((height >> 24) & 0xFF)
            data[41] = UInt8((height >> 16) & 0xFF)
            data[42] = UInt8((height >> 8) & 0xFF)
            data[43] = UInt8(height & 0xFF)
        }
        return data
    }

    public static func app1Segment(xmp: Data) -> Data {
        let payloadSize = xmpIdentifier.count + xmp.count
        let length = payloadSize + 2
        var segment = Data(capacity: 4 + payloadSize)
        segment.append(0xFF)
        segment.append(0xE1)
        segment.append(UInt8((length >> 8) & 0xFF))
        segment.append(UInt8(length & 0xFF))
        segment.append(xmpIdentifier)
        segment.append(xmp)
        return segment
    }

    public static func xmpPacket(videoLength: Int64) -> Data {
        let xml = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:GCamera="http://ns.google.com/photos/1.0/camera/"
            xmlns:OpCamera="http://ns.oplus.com/photos/1.0/camera/"
            xmlns:Container="http://ns.google.com/photos/1.0/container/"
            xmlns:Item="http://ns.google.com/photos/1.0/container/item/"
           GCamera:MotionPhoto="1"
           GCamera:MotionPhotoVersion="1"
           GCamera:MotionPhotoPresentationTimestampUs="0"
           OpCamera:MotionPhotoPrimaryPresentationTimestampUs="0"
           OpCamera:MotionPhotoOwner="oplus"
           OpCamera:OLivePhotoVersion="2"
           OpCamera:VideoLength="\(videoLength)">
           <Container:Directory>
            <rdf:Seq>
             <rdf:li rdf:parseType="Resource">
              <Container:Item Item:Mime="image/jpeg" Item:Semantic="Primary" Item:Length="0" Item:Padding="0"/>
             </rdf:li>
             <rdf:li rdf:parseType="Resource">
              <Container:Item Item:Mime="video/mp4" Item:Semantic="MotionPhoto" Item:Length="\(videoLength)"/>
             </rdf:li>
            </rdf:Seq>
           </Container:Directory>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """
        return Data(xml.utf8)
    }

    private static func ensureJpegStill(_ url: URL, workingDir: URL) -> (url: URL?, isTemporary: Bool) {
        if let handle = try? FileHandle(forReadingFrom: url),
           let head = try? handle.read(upToCount: 4),
           head.count >= 2, head[0] == 0xFF, head[1] == 0xD8 {
            try? handle.close()
            return (url, false)
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return (nil, false)
        }
        let converted = workingDir.appendingPathComponent("still_converted_\(UUID().uuidString).jpg")
        guard let dest = CGImageDestinationCreateWithURL(
            converted as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return (nil, false)
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.92]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest), (fileSize(converted) ?? 0) > 0 else {
            try? FileManager.default.removeItem(at: converted)
            return (nil, false)
        }
        return (converted, true)
    }

    private static func imageDimensions(at url: URL) -> (width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return (0, 0)
        }
        let w = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        return (w, h)
    }

    private static func fileSize(_ url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return nil
        }
        return size.int64Value
    }
}
