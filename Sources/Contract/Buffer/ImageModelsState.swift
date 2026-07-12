import Foundation

/// Feature-unit Store for the installed image-generation model catalog
/// (settings imagegen tab's Default Model picker). Written by `Circuit.ImageGen.listModels`
/// (idempotent replace-whole — a fresh listing always wins, the
/// `refreshImageGenModels` shape `ArtifactsState.catalog`/`ModelDownloadState`
/// already use); Presentation only reads it. App must `allocate` it.
///
/// One global slot, not per-request: unlike `FileMentionState`'s
/// per-`ownerID` keying, there is exactly one on-disk `~/.gazzo/models`
/// catalog app-wide — every caller (today, only `SettingsViewModel`) wants
/// the same answer, so there is nothing to keep separate between callers.
package struct ImageModelsState: Sendable {
    package var installed: [ModelRef]
    /// Set before the listing call, cleared after (success or failure) — the
    /// picker's "Loading…" signal, the `ModelDownloadState`-adjacent shape
    /// applied to a single-shot listing instead of a long-running transfer.
    package var isLoading: Bool

    package init(installed: [ModelRef] = [], isLoading: Bool = false) {
        self.installed = installed
        self.isLoading = isLoading
    }
}
