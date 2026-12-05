import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count == 3 else {
    throw CocoaError(.fileReadInvalidFileName)
}

let sourceURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outputURL = URL(fileURLWithPath: CommandLine.arguments[2])
guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
      let artwork = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    throw CocoaError(.fileReadCorruptFile)
}

let canvasSize = 1024
guard let canvas = CGContext(
    data: nil, width: canvasSize, height: canvasSize,
    bitsPerComponent: 8, bytesPerRow: 0,
    space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    throw CocoaError(.fileWriteUnknown)
}

// Use the macOS icon grid. The artwork fills the rounded tile, with transparency outside it.
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let mask = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
let scale = max(tile.width / CGFloat(artwork.width), tile.height / CGFloat(artwork.height))
let width = CGFloat(artwork.width) * scale
let height = CGFloat(artwork.height) * scale
let artworkRect = CGRect(x: tile.midX - width / 2, y: tile.midY - height / 2, width: width, height: height)

canvas.addPath(mask)
canvas.clip()
canvas.setFillColor(gray: 1, alpha: 1)
canvas.fill(tile)
canvas.interpolationQuality = .high
canvas.draw(artwork, in: artworkRect)

guard let image = canvas.makeImage(),
      let destination = CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    throw CocoaError(.fileWriteUnknown)
}
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else {
    throw CocoaError(.fileWriteUnknown)
}
