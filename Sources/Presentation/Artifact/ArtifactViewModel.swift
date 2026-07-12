import Foundation
import Observation
import Kernel
import Contract

/// View model for the Artifact pane: the thumbnail grid's selection, the
/// delete gesture, and the pane-lifetime images-directory watch.
///
/// The membrane contract: every derived property *reads* `kernel.buffer`
/// observably; every action is a fire-and-forget `kernel.dispatch` — even
/// `watch`, the long-running self-diverting loop: `ArtifactCircuit.watch`
/// fire-and-forgets its own run in a detached `Task`, so the serial
/// `CommandBus` is never parked for the watch's whole lifetime — see that
/// method's doc comment in `Sources/Circuit/Circuit.swift`. Armed once on
/// the pane's first appearance; there is nothing worth awaiting completion
/// of (the pane stays mounted for the app's whole lifetime per `RootView`'s
/// "both view models stay alive" design, so in practice this arms exactly
/// once and never "completes" until quit). Quit-time teardown
/// (`cancelWatch`) dispatches `Circuit.Artifact.unwatch` with the handle
/// read from `ArtifactsState.watch` — the `SessionsViewModel.endWatch`
/// shape; there is no VM-held `Task` to cancel.
///
/// UI-local state (the grid's selection, the relay marker for opening an
/// originating session) stays here, not in the buffer.
@Observable
@MainActor
package final class ArtifactViewModel {
    // MARK: Buffer reads (observable)

    /// The catalog, newest first (already sorted by `Compute.Artifact.pair`).
    var catalog: [ArtifactRef] { kernel.buffer.read(ArtifactsState.self).catalog }

    // MARK: UI-local state

    var selectedID: ArtifactID?

    var selected: ArtifactRef? {
        guard let selectedID else { return nil }
        return catalog.first { $0.id == selectedID }
    }

    /// The relay conduit `RootView` observes to open the originating
    /// session's tab in the Sessions pane — the `SpyViewModel.importedSessionID`
    /// shape (Presentation cannot reach another pane's view model directly;
    /// only `RootView` holds both).
    private(set) var pendingOpenSessionID: SessionID?

    private var didInitialRefresh = false

    private let kernel: Kernel

    package init(kernel: Kernel) {
        self.kernel = kernel
    }

    // MARK: Actions

    /// First-appearance load, deduped across `.task` re-fires (the
    /// `ImageGenViewModel.refreshOnAppear` idiom): dispatches the initial
    /// scan and arms the pane-lifetime watch — both fire-and-forget, neither
    /// awaited (see the type's doc comment).
    func refreshOnAppear() {
        guard !didInitialRefresh else { return }
        didInitialRefresh = true
        kernel.dispatch(Callable.Circuit.Artifact.scan, ())
        kernel.dispatch(Callable.Circuit.Artifact.watch, ())
    }

    /// Manual refresh — re-lists `~/.gazzo/images` (the watch already covers
    /// this in the common case; the button is the discoverable escape hatch
    /// the Spy pane's own manual-refresh precedent established).
    func refresh() {
        kernel.dispatch(Callable.Circuit.Artifact.scan, ())
    }

    func select(_ id: ArtifactID) {
        selectedID = id
    }

    /// Delete one artifact — the confirmation dialog lives in the view.
    /// Clears the selection first if it named the row being removed, so the
    /// detail pane doesn't keep showing a row about to disappear from the
    /// buffer.
    func delete(_ id: ArtifactID) {
        if selectedID == id {
            selectedID = nil
        }
        ArtifactThumbnailCache.shared.invalidate(id)
        kernel.dispatch(Callable.Circuit.Artifact.delete, id)
    }

    /// Copy one artifact's PNG to `url` — the download gesture (tile hover /
    /// detail view / context menu all share this one call). The
    /// `NSSavePanel` (destination pick + overwrite confirmation) lives in the
    /// view, the same split `delete`'s confirmation dialog uses; this only
    /// forwards the confirmed destination. A short, stateless `dispatch`
    /// (never `call` — `export` mutates no persisted/shared state, so there
    /// is nothing to hold a local alert for): a failed copy surfaces via the
    /// existing global error banner.
    func export(_ id: ArtifactID, to url: URL) {
        kernel.dispatch(Callable.Circuit.Artifact.export, ExportArtifactPayload(id: id, destination: url))
    }

    /// Whether `id` still names a managed session — the gate that hides the
    /// tile's "Open Originating Session" context-menu item when it does not.
    /// Presentation may read any buffer state, not only
    /// the one its own device writes (`arch-presentation`'s membrane
    /// contract is about *writing*, never about *which* state a read may
    /// name).
    func originSessionExists(_ id: SessionID) -> Bool {
        kernel.buffer.read(SessionsState.self).sessions.contains { $0.id == id }
    }

    func requestOpenOriginSession(_ id: SessionID) {
        pendingOpenSessionID = id
    }

    func openOriginSessionDidSettle() {
        pendingOpenSessionID = nil
    }

    /// Quit-time teardown (wired in App next to `imageGen.cancelAllJobs()`):
    /// dispatch `Circuit.Artifact.unwatch` with the live handle read from
    /// `ArtifactsState.watch` — there is no VM-held `Task` to cancel;
    /// `unwatch` is idempotent and a no-op when no handle is recorded, the
    /// `SessionsViewModel.endWatch` shape.
    package func cancelWatch() {
        guard let handle = kernel.buffer.read(ArtifactsState.self).watch else { return }
        kernel.dispatch(Callable.Circuit.Artifact.unwatch, handle)
    }
}
