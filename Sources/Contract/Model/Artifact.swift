import Foundation

// MARK: - Artifact model vocabulary
//
// The device noun is `Artifact` (per arch.md's "pick a noun once, reuse it
// across every ring") — the left-pane browser over what `SDEngine` already
// writes: `~/.gazzo/images/<jobID>.png` + the sidecar `<jobID>.json`
// (`GenImageMeta`). This device only READS/deletes that pair;
// it never generates.

/// One artifact's identity — the PNG/sidecar pair's shared basename, i.e. the
/// generation job's own `GenJobID`. A plain `String` (not a fresh wrapper
/// type) matches `GenJobID`'s own precedent: both are minted as the file
/// basename, and reusing the same underlying representation means
/// `GenImageMeta.id`/`ArtifactRef.id` compare directly.
package typealias ArtifactID = String

/// What `Infrastructure.Artifact.scan` hands back for ONE `<id>.png` file —
/// still undecoded on the meta side (parsing/pairing is `Compute.Artifact`'s
/// job, per the Compute ring's "everything arrives as data" rule). A PNG with
/// no readable sidecar still produces an entry (`metaData == nil`) — a
/// generation whose sidecar write crashed mid-way, or a foreign PNG dropped
/// into the directory by hand, is shown as "no metadata" rather than hidden.
package struct ArtifactFileEntry: Sendable, Equatable {
    /// The shared basename (`<id>.png` / `<id>.json`).
    package let id: ArtifactID
    /// Absolute path to the PNG.
    package let imagePath: String
    /// The sidecar's raw bytes, or `nil` when the file is missing/unreadable —
    /// decoding into `GenImageMeta` is `Compute.Artifact.pair`'s job.
    package let metaData: Data?
    /// The PNG file's own modification date — the `createdAt` fallback when
    /// `metaData` is `nil` or fails to decode (a metadata-less entry still
    /// needs a sort key).
    package let fileCreatedAt: Date

    package init(id: ArtifactID, imagePath: String, metaData: Data?, fileCreatedAt: Date) {
        self.id = id
        self.imagePath = imagePath
        self.metaData = metaData
        self.fileCreatedAt = fileCreatedAt
    }
}

/// One catalog row — `Compute.Artifact.pair`'s output, `ArtifactsState.catalog`'s
/// element. `meta == nil` renders as "no metadata" in the browser; the row
/// still lists and previews (the PNG itself is always readable).
package struct ArtifactRef: Sendable, Equatable, Identifiable {
    package let id: ArtifactID
    package let imageURL: URL
    package let meta: GenImageMeta?
    /// `meta?.createdAt ?? ` the backing file's own mtime — the catalog's
    /// sort key (`ArtifactsState.catalog` is newest-first).
    package let createdAt: Date

    package init(id: ArtifactID, imageURL: URL, meta: GenImageMeta?, createdAt: Date) {
        self.id = id
        self.imageURL = imageURL
        self.meta = meta
        self.createdAt = createdAt
    }
}

// MARK: - Watch vocabulary
//
// A single-level kqueue on `~/.gazzo/images` (created on demand — the
// directory may not exist until the first generation ever completes; the
// `Infrastructure.ImageGenQueue.watchRequests` precedent for "this side owns
// `~/.gazzo`, so it creates what it watches"). Deliberately simpler than
// `SubagentWatchSignal`'s staged 3-level escalation (there is only ever ONE
// level here) and carries no `.vanished` case: `~/.gazzo/images` is expected
// to persist for the app's whole lifetime once created, and a v1 external
// deletion of the whole directory degrades to an empty catalog on the next
// scan rather than a distinct terminal signal — see `ArtifactStore`'s doc for
// the tradeoff this accepts.

/// The identifier of one armed images-directory watch — an id, not a
/// resource: the real `DispatchSourceFileSystemObject` stays inside
/// `ArtifactStore` (Infrastructure); only this crosses the bus.
package struct ArtifactWatchHandle: Sendable, Hashable {
    package let id: UUID

    package init(id: UUID = UUID()) {
        self.id = id
    }
}

/// One low-level signal, as `Infrastructure.Artifact.nextChange` reports it —
/// internal to the watch loop; never crosses further than the loop's own
/// Switch.
package enum ArtifactWatchSignal: Sendable, Equatable {
    /// The images directory changed (write/rename/delete of any entry) — the
    /// loop re-scans unconditionally; `Compute.Artifact.pair`'s whole-replace
    /// output makes every re-scan idempotent regardless of which file moved.
    case changed
    /// The watch has already ended (unwatched, or the handle was never
    /// known) — returned immediately rather than parking the caller on a
    /// continuation that would never resume.
    case stopped
}
