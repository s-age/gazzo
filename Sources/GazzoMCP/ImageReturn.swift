import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// The return-payload shaping for generate_image: the full-size PNG stays on
// disk (`~/.gazzo/images/<id>.png` — the result text carries its path); what
// travels back through MCP as base64 image content is capped at a 1024-px
// long side, re-encoded from a thumbnail. Context-bloat protection: a
// 1024x1024 PNG is already ~1-2 MB of base64; a 2048² one would quadruple
// that for no visual gain in a chat transcript.

/// The long-side cap for the returned image content.
package let generateImageReturnMaxDimension = 1024

/// Shape one PNG for the MCP return: pass small images through untouched;
/// downscale anything whose long side exceeds `maxDimension` (aspect
/// preserved, ImageIO thumbnailing) and re-encode as PNG. Any decode/encode
/// hiccup falls back to the original bytes — a slightly bigger return beats
/// a lost image.
package func imageReturnPNGData(_ pngData: Data, maxDimension: Int = generateImageReturnMaxDimension) -> Data {
    guard
        let source = CGImageSourceCreateWithData(pngData as CFData, nil),
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        let width = properties[kCGImagePropertyPixelWidth] as? Int,
        let height = properties[kCGImagePropertyPixelHeight] as? Int
    else { return pngData }
    guard max(width, height) > maxDimension else { return pngData }
    let thumbnailOptions: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: maxDimension,
        kCGImageSourceCreateThumbnailWithTransform: true,
    ]
    guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
    else { return pngData }
    let encoded = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
        encoded, UTType.png.identifier as CFString, 1, nil
    ) else { return pngData }
    CGImageDestinationAddImage(destination, thumbnail, nil)
    guard CGImageDestinationFinalize(destination) else { return pngData }
    return encoded as Data
}
