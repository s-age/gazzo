import Foundation
import Observation
import Kernel
import Contract

/// View model for the spy browser (two panes: native-session catalog + preview).
///
/// The membrane contract: every property below *reads* `kernel.buffer`
/// observably (evaluated in the SwiftUI body, the read registers the
/// observation that drives re-render); every action is a fire-and-forget
/// `kernel.dispatch` — the pipelines write the buffer, never return values.
@Observable
@MainActor
package final class SpyViewModel {
    /// The catalog, minus sessions gazzo already manages (`SessionsState`) —
    /// those belong to the Sessions pane, not the spy.
    var summaries: [SessionSummary] {
        let managed = Set(kernel.buffer.read(SessionsState.self).sessions.map(\.id))
        return kernel.buffer.read(SpyState.self).summaries.filter { !managed.contains($0.id) }
    }
    var scope: HistoryScope { kernel.buffer.read(SpyState.self).scope }
    var isLoading: Bool { kernel.buffer.read(SpyState.self).isLoading }
    var selectedID: SessionID? { kernel.buffer.read(SpyState.self).selectedID }
    var preview: [Turn] { kernel.buffer.read(SpyState.self).preview }
    /// Whether the catalog's bottom sentinel should still show — mirrors
    /// `ConversationViewModel.hasOlderTurns`: empty means either "nothing
    /// more" or "never fetched", so the sentinel simply never appears yet.
    var hasMoreSessions: Bool { !kernel.buffer.read(SpyState.self).remainingRefs.isEmpty }
    var isLoadingMoreSessions: Bool { kernel.buffer.read(SpyState.self).isLoadingMore }

    /// In-flight dedupe marker for `selectSession` (a dispatched command has no
    /// completion signal): set on dispatch, cleared by `selectionDidSettle()`
    /// once the buffer's `selectedID` slot reflects the request.
    private var pendingSelectID: SessionID?
    /// Dedupes the `.task` re-fires of the initial catalog fetch.
    private var didInitialFetch = false

    /// In-flight marker for `importSession` (also a fire-and-forget dispatch):
    /// set when the import fires, read back via `importedSessionID` once the
    /// id lands in `SessionsState`, cleared by `importDidSettle()`.
    private var pendingImportID: SessionID?

    private let kernel: Kernel

    /// The preview's inline-image reader. A spy preview's
    /// turns come from the ranges-less full parse, so they only ever carry
    /// `.file` refs (gazzo image paths) — but those render, QuickLook and
    /// copy exactly like the live conversation's.
    let imageLoader: TurnImageLoader

    package init(kernel: Kernel) {
        self.kernel = kernel
        self.imageLoader = TurnImageLoader(kernel: kernel)
    }

    /// The cwd the `.project` scope narrows to — the shared resolution in
    /// `Shared/WorkingDirectory.swift` (also anchors new sessions), so every
    /// cwd-shaped entry point agrees.
    private var projectCwd: String { usableWorkingDirectory() }

    /// First-appearance catalog load (scope `.all`), deduped across re-fires.
    func fetchOnAppear() {
        guard !didInitialFetch else { return }
        didInitialFetch = true
        fetch(scope)
    }

    /// Tab: project ↔ all.
    func toggleScope() {
        switch scope {
        case .all: fetch(.project(projectCwd))
        case .project: fetch(.all)
        }
    }

    func select(_ id: SessionID) {
        guard selectedID != id, pendingSelectID != id else { return }
        pendingSelectID = id
        kernel.dispatch(Callable.Circuit.Spy.selectSession, SelectSessionPayload(id: id))
    }

    /// Clear the in-flight marker once the buffer slot reflects what we asked
    /// for — driven by the view observing `selectedID`.
    func selectionDidSettle() {
        if selectedID == pendingSelectID { pendingSelectID = nil }
    }

    /// Import one native session by id — the sidebar rows' context-menu
    /// action, so the target is the row the menu was opened on, independent
    /// of the current selection. Takes an optional name (blank/whitespace-only
    /// becomes `nil` in the payload too, so the dispatch mirrors what the
    /// pipeline will persist).
    func importSession(_ id: SessionID, name: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingImportID = id
        kernel.dispatch(
            Callable.Circuit.Spy.importSession,
            ImportSessionPayload(id: id, name: trimmedName.isEmpty ? nil : trimmedName)
        )
    }

    /// The id of a just-completed import, once its `SessionMeta` has landed in
    /// `SessionsState` — what `RootView`'s `.onChange` watches to switch to
    /// the Sessions pane and open the imported session as a tab. `nil` while
    /// the import is still in-flight (or none was requested).
    var importedSessionID: SessionID? {
        guard let pendingImportID,
              kernel.buffer.read(SessionsState.self).sessions.contains(where: { $0.id == pendingImportID })
        else { return nil }
        return pendingImportID
    }

    /// Clear the in-flight marker once `RootView` has consumed
    /// `importedSessionID` — same settle idiom as `selectionDidSettle()`.
    func importDidSettle() {
        pendingImportID = nil
    }

    private func fetch(_ scope: HistoryScope) {
        kernel.dispatch(Callable.Circuit.Spy.fetchSessions, FetchSessionsPayload(scope: scope))
    }

    /// The sidebar's manual "Refresh" button — re-runs the current scope's
    /// fetch so newly appeared session files (written by `claude` since the
    /// last catalog load) show up without waiting for another trigger.
    /// `didInitialFetch` is untouched (it only guards the first `.task`
    /// re-fire); this always fires.
    ///
    /// Note: refresh resets paging to page 1. `fetchSpySessionsPipe` replaces
    /// `SpyState.summaries` with a fresh `SpyCatalog.pageSize` slice every
    /// time it runs and rebuilds `.remainingRefs` from the rest, so a Refresh
    /// after infinite-scrolling several pages in collapses the list back
    /// down to the first page. That is intended, not a bug — the list is
    /// newest-first, so "refresh" means "show me what's newest now",
    /// and the collapsed tail is still reachable via the same scroll-to-load
    /// sentinel.
    func refresh() {
        fetch(scope)
    }

    /// The infinite scroll's page-in — the bottom sentinel's `onAppear`. The
    /// pipeline dedupes in-flight loads via `isLoadingMore`, so a re-fire
    /// while loading (or after the tail is exhausted) is a no-op.
    func loadMoreSessions() {
        kernel.dispatch(Callable.Circuit.Spy.loadMoreSessions, LoadMoreSpySessionsPayload())
    }
}
