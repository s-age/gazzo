import Foundation

/// Feature-unit Store for the cross-catalog session search (the window-top
/// search field — managed names + jsonl content + native content in one
/// sweep).
///
/// Written by the `Circuit.Search.catalog` pipeline; Presentation only
/// *reads* it. UI-local concerns (the live text field, whether the results
/// list is showing) stay in the view model — this holds only what the
/// pipeline produced. App must `allocate` it.
package struct SearchState: Sendable {
    /// The query the hits below were last built for (mirrors what was
    /// actually dispatched, not necessarily the live text field).
    package var query: String
    /// The unified results, last-modified descending (name-only managed hits
    /// order by their last activity).
    package var hits: [CatalogSearchHit]
    /// A search is in flight: set by the executor before the sizing call,
    /// cleared by the pipe's final effect — and by the executor's catch, so
    /// a thrown search can never strand it true. Drives the sidebar's
    /// loading overlay.
    package var isSearching: Bool

    package init(
        query: String = "",
        hits: [CatalogSearchHit] = [],
        isSearching: Bool = false
    ) {
        self.query = query
        self.hits = hits
        self.isSearching = isSearching
    }

    /// The executor's pre-pipe transition: raise the in-flight flag and
    /// record what is being searched for. A named method so the mutate
    /// closure stays one move (the `ConversationState.applyToolResult`
    /// precedent — arch-circuit's effect budget). The previous `hits` stay
    /// on screen until the sweep publishes.
    package mutating func beginSearch(query: String) {
        isSearching = true
        self.query = query
    }

    /// The pipe's final-effect transition: replace the hits and the query
    /// they were built for, and clear the in-flight flag — one mutation, so
    /// the overlay can never show stale hits as "done".
    package mutating func publish(hits: [CatalogSearchHit], query: String) {
        self.hits = hits
        self.query = query
        isSearching = false
    }
}
