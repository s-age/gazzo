import AppKit
import Foundation
import Kernel
import Contract

/// Display-time reader for `TurnImageRef`s — the piece that keeps pixel data
/// out of the buffer: `ConversationState` carries position refs only, and
/// this loader resolves bytes exactly when a thumbnail, QuickLook preview or
/// clipboard copy needs them.
///
/// - `.file` refs (gazzo's `~/.gazzo/images` PNGs) decode straight from disk
///   — the `ArtifactThumbnailCache` precedent (Presentation already reads
///   artifact PNGs with ImageIO); the cache key is the derived `ArtifactID`,
///   so conversation thumbnails and Artifact-pane tiles share entries.
/// - `.base64` refs go through `Circuit.TurnImages.materialize`, resolving
///   the decoded bytes' on-disk path: `dispatch` + `awaitBufferCondition` on
///   `TurnImagesState`, never a direct `Infrastructure.*`/`Compute.*`
///   `kernel.call` — the saga decodes once, writes the bytes to a
///   per-session disk cache, and publishes only the resulting path. Every
///   caller here (thumbnail decode, full image, QuickLook) resolves through
///   that SAME materialized path via the standard image APIs
///   (`NSImage(contentsOf:)`) — there is no separate ad-hoc temp-file
///   writing for QuickLook.
///
/// Thumbnails land in the shared `ArtifactThumbnailCache` (`NSCache`,
/// 300 entries / 64 MB — bounded regardless of session size); full-size data
/// is never cached in memory.
@MainActor
final class TurnImageLoader {
    /// One thumbnail request's outcome — `missing` is the deleted-`.file`
    /// case the UI distinguishes with its own placeholder, `failed` is every
    /// other degradation (stale index, drift, undecodable bytes) — including
    /// a `.base64` ref the materialize saga could not resolve.
    enum ThumbnailResult {
        case image(NSImage)
        case missing
        case failed
    }

    private let kernel: Kernel
    private let cache = ArtifactThumbnailCache.shared

    init(kernel: Kernel) {
        self.kernel = kernel
    }

    // MARK: - Thumbnails

    /// Fetch one ref's bounded thumbnail — cache-first; a miss decodes off
    /// the main thread (file refs) or resolves the materialized cache file
    /// (base64 refs).
    func thumbnail(for ref: TurnImageRef, in sessionID: SessionID) async -> ThumbnailResult {
        let key = cacheKey(for: ref, in: sessionID)
        if let cached = cache.cached(forKey: key) {
            return .image(cached)
        }
        switch ref {
        case .file:
            guard let url = existingFileURL(for: ref) else { return .missing }
            guard let image = await ArtifactThumbnailCache.decodeThumbnail(fromURL: url) else { return .failed }
            cache.store(image, forKey: key)
            return .image(image)
        case .base64:
            guard let url = await materializedURL(for: ref, in: sessionID),
                  let image = await ArtifactThumbnailCache.decodeThumbnail(fromURL: url)
            else { return .failed }
            cache.store(image, forKey: key)
            return .image(image)
        }
    }

    // MARK: - Full-size access (QuickLook / copy)

    /// The full-size image for the clipboard — read fresh, never cached (a
    /// copy is rare; holding full bitmaps would defeat the thumbnail cap).
    func fullImage(for ref: TurnImageRef, in sessionID: SessionID) async -> NSImage? {
        switch ref {
        case .file:
            guard let url = existingFileURL(for: ref) else { return nil }
            return NSImage(contentsOf: url)
        case .base64:
            guard let url = await materializedURL(for: ref, in: sessionID) else { return nil }
            return NSImage(contentsOf: url)
        }
    }

    /// A URL `QLPreviewPanel` can show: the file itself for `.file` refs; for
    /// `.base64` refs, the SAME materialized disk-cache file `thumbnail`/
    /// `fullImage` read — no separate per-ref temp file anymore, the
    /// materialize saga's own cache already serves this exact purpose.
    func quickLookURL(for ref: TurnImageRef, in sessionID: SessionID) async -> URL? {
        switch ref {
        case .file:
            return existingFileURL(for: ref)
        case .base64:
            return await materializedURL(for: ref, in: sessionID)
        }
    }

    // MARK: - Ref projections

    /// The ref's on-disk URL, tilde-expanded, existence-checked — `nil` for
    /// `.base64` refs and for a `.file` whose PNG was deleted (the Finder
    /// reveal / Artifact relay gates on this).
    func existingFileURL(for ref: TurnImageRef) -> URL? {
        guard case .file(let path) = ref else { return nil }
        let expanded = (path as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else { return nil }
        return URL(fileURLWithPath: expanded)
    }

    /// The `ArtifactID` a gazzo `.file` ref names — `.file` is only ever
    /// minted for `~/.gazzo/images/<id>.png` paths (see `TurnImageRef`), so
    /// the basename sans extension IS the artifact's identity. What the
    /// "Show in Artifact Pane" relay selects.
    func artifactID(for ref: TurnImageRef) -> ArtifactID? {
        guard case .file(let path) = ref else { return nil }
        return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }

    // MARK: - Private

    /// `.file` → the derived `ArtifactID` (shared with the Artifact pane's
    /// tiles — one decode serves both, and artifact deletion invalidates
    /// both); `.base64` → a per-session/per-position key.
    private func cacheKey(for ref: TurnImageRef, in sessionID: SessionID) -> String {
        artifactID(for: ref) ?? "\(sessionID):\(ref.id)"
    }

    /// One `.base64` ref's materialized cache file: dispatch
    /// `Circuit.TurnImages.materialize` (idempotent — a second caller for
    /// the same ref is a cheap buffer-read no-op, the saga's own head-stage
    /// guard) and wait for `TurnImagesState.results[key]` to resolve, then
    /// hand back the path as a `URL` — or `nil` on `.missing` (a stale
    /// index, format drift, an unhydrated session).
    private func materializedURL(for ref: TurnImageRef, in sessionID: SessionID) async -> URL? {
        guard case .base64(let line, let imageIndex, let mediaType) = ref else { return nil }
        let key = TurnImageMaterializeKey(sessionID: sessionID, refID: ref.id)
        if kernel.buffer.read(TurnImagesState.self).results[key] == nil {
            kernel.dispatch(
                Callable.Circuit.TurnImages.materialize,
                MaterializeTurnImagePayload(
                    sessionID: sessionID, refID: ref.id, line: line, imageIndex: imageIndex, mediaType: mediaType
                )
            )
        }
        _ = await awaitBufferCondition(kernel, TurnImagesState.self) { $0.results[key] != nil }
        guard case .path(let path) = kernel.buffer.read(TurnImagesState.self).results[key] else { return nil }
        return URL(fileURLWithPath: path)
    }
}
