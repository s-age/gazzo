import AppKit
import CoreGraphics
import ImageIO
import Contract

/// The image-thumbnail decoder + cache shared by the Artifact grid
/// and the conversation's inline turn images —
/// `NSCache`-backed, never holding a full-size image: every consumer asks for
/// a small (`maxPixelSize`-bounded) `CGImageSource` thumbnail, the same
/// ImageIO technique `GazzoMCP/ImageReturn.swift` uses to shrink a
/// generation's return payload. `NSCache` is documented thread-safe, so this
/// type carries no lock of its own; the actual decode work runs on a detached
/// background task (`Task.detached`) so a grid/conversation scroll never
/// blocks the main thread on disk + PNG-decode I/O.
///
/// One process-lifetime instance (`shared`) — a `NSCache` that outlives any
/// one screen is the point (revisiting the pane after scrolling away must not
/// re-decode everything). `countLimit`/`totalCostLimit` bound its footprint:
/// 300 thumbnails at the 240px cap is at most ~300 × 240×240×4 bytes ≈ 66 MB
/// of decoded bitmap data in the worst case (opaque RGBA, no compression) —
/// `totalCostLimit` caps it at 64 MB, `countLimit` at 300 entries; `NSCache`
/// evicts under either pressure (LRU-ish, plus system memory-pressure
/// eviction) — never a full-size image is cached, only the bounded thumbnail.
///
/// Key spaces: Artifact tiles key by `ArtifactID` (the PNG's basename), and
/// the turn-image loader keys its `.file` refs by the SAME derived
/// `ArtifactID` — deliberately, so a gazzo image decoded in the conversation
/// is a cache hit in the Artifact pane (and `invalidate` on delete clears
/// both consumers at once). `.base64` refs use their own
/// `b64:<session>:<offset>:<index>` keys (see `TurnImageLoader`), which can
/// never collide with a UUID basename.
final class ArtifactThumbnailCache: @unchecked Sendable {
    static let shared = ArtifactThumbnailCache()

    /// The thumbnail's long-side cap — neither the grid tiles nor the inline
    /// turn thumbnails ever render larger than this, so decoding past it
    /// would waste both memory and CPU.
    static let maxPixelSize: CGFloat = 240

    private let cache = NSCache<NSString, NSImage>()

    init() {
        cache.countLimit = 300
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    /// Fetch `ref`'s thumbnail — a cache hit returns synchronously-fast (no
    /// hop needed beyond the `await`'s suspension point); a miss decodes off
    /// the main thread and caches the result before returning. `nil` when the
    /// PNG cannot be read/decoded (a vanished file, an unreadable format).
    func thumbnail(for ref: ArtifactRef) async -> NSImage? {
        if let cached = cached(forKey: ref.id) {
            return cached
        }
        guard let image = await Self.decodeThumbnail(fromURL: ref.imageURL) else { return nil }
        store(image, forKey: ref.id)
        return image
    }

    /// A cache read without any decode — the turn-image loader checks this
    /// first so a miss can fetch its (possibly expensive: jsonl slice read +
    /// base64 decode) source bytes lazily.
    func cached(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    /// Cache one decoded thumbnail, costed by its bitmap footprint.
    func store(_ image: NSImage, forKey key: String) {
        let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let cost = (cgImage?.bytesPerRow ?? 0) * (cgImage?.height ?? 0)
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    /// Drop one entry — called on delete so a reused id (impossible in
    /// practice, `GenJobID` is a fresh UUID per job, but cheap insurance)
    /// never serves a stale thumbnail. Also clears the conversation's inline
    /// thumbnail of the same gazzo image (shared key — see the type doc).
    func invalidate(_ id: ArtifactID) {
        cache.removeObject(forKey: id as NSString)
    }

    /// Decode one bounded thumbnail from a file URL, off the main thread.
    static func decodeThumbnail(fromURL url: URL) async -> NSImage? {
        await Task.detached(priority: .utility) { () -> NSImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return thumbnail(of: source)
        }.value
    }

    /// Decode one bounded thumbnail from in-memory image bytes (a `.base64`
    /// turn image's decoded data), off the main thread.
    static func decodeThumbnail(fromData data: Data) async -> NSImage? {
        await Task.detached(priority: .utility) { () -> NSImage? in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return thumbnail(of: source)
        }.value
    }

    private static func thumbnail(of source: CGImageSource) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: thumbnail, size: NSSize(width: thumbnail.width, height: thumbnail.height))
    }
}
