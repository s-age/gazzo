import Foundation

/// Feature-unit Store for the Artifact browser. Written by the
/// `Circuit.Artifact` pipelines (scan replaces the whole catalog, delete
/// removes one row, the watch loop publishes its own handle); Presentation
/// only *reads* it. App must `allocate` it.
package struct ArtifactsState: Sendable {
    /// Every `~/.gazzo/images/<id>.png` this scan found, newest first
    /// (`Compute.Artifact.pair`'s own sort — `createdAt` descending, `id`
    /// descending on ties for a deterministic listing when two images share a
    /// timestamp).
    package var catalog: [ArtifactRef]
    /// The images-directory watch's live handle — published by
    /// `Circuit.Artifact.watch` right after arming so its executor's catch can
    /// release the kqueue without holding a local (the `ImageGenState.mcpWatch`
    /// "resources live in the buffer" rule). `nil` when the loop is not armed.
    package var watch: ArtifactWatchHandle?

    package init(catalog: [ArtifactRef] = [], watch: ArtifactWatchHandle? = nil) {
        self.catalog = catalog
        self.watch = watch
    }
}
