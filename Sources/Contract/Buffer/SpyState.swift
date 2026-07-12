import Foundation

/// Feature-unit Store for the spy browser.
///
/// Source of truth for the catalog of Claude Code's native sessions and its
/// loading flag, written by the `Circuit.Spy` pipelines. UI-local concerns
/// (list selection, search focus) stay in the view model — Presentation only
/// *reads* this. `Sendable` because values cross from an off-main writer into
/// the `@MainActor` buffer; the buffer is keyed by *type*, so this struct is
/// both the schema and the key of its one store (App must `allocate` it).
package struct SpyState: Sendable {
    /// The scope the catalog below was (or is being) built for.
    package var scope: HistoryScope
    /// The catalog of native sessions, last-modified descending.
    package var summaries: [SessionSummary]
    /// The last fetch's full listing minus every page already folded into
    /// `summaries` — newest-first, stat-only (no file has been read for these
    /// yet). Empty means either "nothing more" or "never fetched", the same
    /// convention as `ConversationState.older`. What the infinite scroll's
    /// bottom sentinel pages in from.
    package var remainingRefs: [SessionFileRef]
    /// The session whose conversation currently fills `preview`.
    package var selectedID: SessionID?
    /// The selected session's parsed conversation (the right pane).
    package var preview: [Turn]
    package var isLoading: Bool
    /// In-flight guard for the page-in dispatch (the sentinel's spinner +
    /// double-fire guard — the `isLoadingOlder` precedent).
    package var isLoadingMore: Bool

    package init(
        scope: HistoryScope = .all,
        summaries: [SessionSummary] = [],
        remainingRefs: [SessionFileRef] = [],
        selectedID: SessionID? = nil,
        preview: [Turn] = [],
        isLoading: Bool = false,
        isLoadingMore: Bool = false
    ) {
        self.scope = scope
        self.summaries = summaries
        self.remainingRefs = remainingRefs
        self.selectedID = selectedID
        self.preview = preview
        self.isLoading = isLoading
        self.isLoadingMore = isLoadingMore
    }
}

extension SpyState {
    /// Fold one "load more" page in: append the newly summarized rows
    /// (already ordered — a contiguous newest-first slice of `remainingRefs`
    /// concatenates without re-sorting) and drop what this page *consumed*
    /// from `remainingRefs`, not what it *returned* — a vanished file still
    /// occupied a slot, and leaving it in `remainingRefs` would re-attempt it
    /// forever (the `applyOlderPage` precedent). Clears `isLoadingMore`.
    package mutating func applyNextPage(_ page: [SessionSummary], consumed: Int) {
        summaries.append(contentsOf: page)
        remainingRefs.removeFirst(min(consumed, remainingRefs.count))
        isLoadingMore = false
    }
}
