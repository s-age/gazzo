import Foundation

/// Feature-unit Store for materialized `.base64` turn-image bytes (the "pass
/// a path, not bytes" scheme): gazzo never carries image bytes through `kernel.buffer` — only
/// a lightweight path token. `Circuit.TurnImages.materialize` writes the
/// decoded bytes to a per-session disk cache
/// (`Infrastructure.TurnImageCache`) and publishes the resulting path here —
/// or `.missing` on any drift (a stale index, a decode failure) — so a
/// reader can always tell "not yet materialized" (no entry) apart from
/// "materialized, and it's confirmed gone" (`.missing`, a determined value),
/// never silently. Only `.base64` refs are ever materialized here — `.file`
/// refs already read straight off `~/.gazzo/images`
/// (`TurnImageLoader.existingFileURL`), no cache needed. Keyed by
/// `TurnImageMaterializeKey` so N sessions' galleries never collide.
/// Written by `Circuit.TurnImages.materialize` (publish) and
/// `Circuit.Sessions.delete`'s sweep (prune, alongside the disk cache's own
/// `Infrastructure.TurnImageCache.sweep`); Presentation only reads it. App
/// must `allocate` it.
package struct TurnImagesState: Sendable {
    package enum MaterializeResult: Sendable, Equatable {
        /// The cache file's path — ready for `NSImage(contentsOf:)`/`QLPreviewPanel`.
        case path(String)
        /// Resolved but undecodable (a stale index, a format drift, an
        /// unhydrated session) — terminal, not retried.
        case missing
    }

    package var results: [TurnImageMaterializeKey: MaterializeResult]

    package init(results: [TurnImageMaterializeKey: MaterializeResult] = [:]) {
        self.results = results
    }
}

/// One `.base64` turn-image's materialize identity: which session (the disk
/// cache's per-session subdirectory, and the session-delete sweep's filter
/// key) and which ref (`TurnImageRef.id` — stable across re-materialize
/// attempts, since `.base64` refs never change identity once minted).
package struct TurnImageMaterializeKey: Sendable, Hashable {
    package let sessionID: SessionID
    package let refID: String

    package init(sessionID: SessionID, refID: String) {
        self.sessionID = sessionID
        self.refID = refID
    }
}
