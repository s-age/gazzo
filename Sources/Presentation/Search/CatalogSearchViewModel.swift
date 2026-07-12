import Foundation
import Observation
import Kernel
import Contract

/// View model for the cross-catalog session search (the window-top field
/// that took the old tab bar's place): managed sessions by name + jsonl
/// content, unmanaged native ones by content, one unified results list in
/// the sidebar.
///
/// Same membrane as the other VMs: `hits`/`isSearching` read `SearchState`
/// observably; `runSearch()` is a fire-and-forget dispatch of
/// `Circuit.Search.catalog`. The live field text and whether the results
/// list is showing are UI-local.
@Observable
@MainActor
package final class CatalogSearchViewModel {
    /// The search field's live text — typing alone never searches; Enter
    /// (`runSearch()`) does.
    var searchText: String = ""
    /// Whether the sidebar shows the unified results instead of the selected
    /// pane's own list — flips on `runSearch()`, clears on Esc
    /// (`clearSearch()`). UI-local: `SearchState.hits` is simply not read
    /// while this is false.
    private(set) var isSearchActive = false

    /// The unified results, **reclassified against the live managed catalog**
    /// on every read: the sweep baked each hit's managed/native verdict in at
    /// search time, but importing a hit (or deleting/renaming a managed
    /// session) moves the catalog under the list — and `source` drives both
    /// the badge and the click routing, so a stale one strands a
    /// just-imported session in the Spy preview where it cannot be resumed.
    /// Reading `SessionsState` here (observably, alongside `SearchState`) is
    /// what makes the row flip to Managed the moment the import pipeline
    /// publishes the record — no re-search needed.
    var hits: [CatalogSearchHit] {
        let managedByID = Dictionary(
            kernel.buffer.read(SessionsState.self).sessions.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return kernel.buffer.read(SearchState.self).hits
            .compactMap { $0.reclassified(against: managedByID) }
    }
    /// A search is in flight — drives the sidebar's loading overlay (and the
    /// re-Enter guard in `runSearch`).
    var isSearching: Bool { kernel.buffer.read(SearchState.self).isSearching }

    private let kernel: Kernel

    package init(kernel: Kernel) {
        self.kernel = kernel
    }

    /// Enter in the search field: dispatch a whole-catalog search. A
    /// blank/whitespace-only query is a no-op — Esc (`clearSearch()`) is the
    /// way back to the pane lists. Re-Enter while a search is already in
    /// flight is swallowed: the pipeline's fork has no cancellation seam, so
    /// stacking a second sweep behind the first would only double the work
    /// and race the `SearchState` replace.
    func runSearch() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, !isSearching else { return }
        isSearchActive = true
        kernel.dispatch(Callable.Circuit.Search.catalog, SearchCatalogPayload(query: query))
    }

    /// Esc in the search field: back to the selected pane's list. Local-only
    /// — no dispatch; a search already in flight finishes into `SearchState`
    /// unwatched.
    func clearSearch() {
        searchText = ""
        isSearchActive = false
    }
}
