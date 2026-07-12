import Foundation
import Contract

/// Disk cache for materialized `.base64` turn-image bytes:
/// `Circuit.TurnImages.materialize` decodes a `.base64` ref's bytes exactly
/// once and writes them here; gazzo never carries image bytes through
/// `kernel.buffer` — only the resulting path.
///
/// One subdirectory per session (`<root>/turn-image-cache/<sessionID>/`), the
/// `ArtifactStore` shape applied to a per-session rather than a single global
/// directory — `sweep(sessionID:)` (wired into `Circuit.Sessions.delete`'s
/// saga) drops a whole session's cache in one `removeItem`, rather than
/// needing to enumerate+filter a shared directory.
actor TurnImageCacheStore {
    private let cacheRoot: URL

    init(root: URL) {
        cacheRoot = root.appendingPathComponent("turn-image-cache", isDirectory: true)
    }

    /// Write `payload.data` under `<cacheRoot>/<sessionID>/<fileName>`,
    /// creating the session subdirectory if absent. Idempotent: an existing
    /// file at the computed path is left as-is (the caller already knows a
    /// re-materialize of the same ref would write identical bytes) and its
    /// path is returned without a rewrite.
    func write(_ payload: TurnImageCacheWritePayload) async throws -> String {
        let sessionDirectory = cacheRoot.appendingPathComponent(payload.sessionID, isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDirectory, withIntermediateDirectories: true)
        let url = sessionDirectory.appendingPathComponent(payload.fileName)
        if !FileManager.default.fileExists(atPath: url.path) {
            try payload.data.write(to: url, options: .atomic)
        }
        return url.path
    }

    /// Delete one session's whole cache subdirectory. A no-op (not a throw)
    /// if it was never created — nothing was ever materialized for that
    /// session, the common case for most deletes.
    func sweep(_ sessionID: SessionID) async throws {
        try? FileManager.default.removeItem(at: cacheRoot.appendingPathComponent(sessionID, isDirectory: true))
    }
}
