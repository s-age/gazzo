import Foundation

/// The `@`-mention picker's search status for one `(cwd, query)` pair — three
/// real states instead of a bare candidate array: `.idle` (the pre-first-
/// search default), `.loading` (set by the executor before the listing call),
/// `.success`/`.failed` (set by the pipe's final effect / the executor's
/// catch). Lets a reader tell "still searching" apart from "confirmed zero
/// matches" apart from "the search itself threw" — collapsing all three to an
/// empty candidate array left a failing search (a stale cwd, a `git`
/// invocation error) silently stuck with no feedback.
package enum MentionSearchResult: Equatable, Sendable {
    case idle
    case loading(cwd: String, query: String)
    case success(cwd: String, query: String, candidates: [FileMentionMatch])
    case failed(cwd: String, query: String)
}

/// Feature-unit Store for the composer's `@`-mention picker.
///
/// Written by the `Circuit.FileMention.search` pipeline (`.loading` set by
/// the executor before `Infrastructure.Files`/`Compute.FileMention` run,
/// `.success`/`.failed` published by the pipe's effect / the executor's
/// catch); Presentation only *reads* it, via `ComposerViewModel`'s injected
/// provider closures — the composer itself stays kernel-free per its own
/// doc comment. UI-local concerns (the live mention query/selection tracked
/// while typing, the debounce timer) stay in the view model; this holds only
/// what the pipeline produced.
///
/// Keyed by `ComposerMentionOwnerID` — one id per `ComposerViewModel`
/// instance, minted at construction — rather than a single global slot: a
/// prior design published into one app-wide slot, which let a background
/// tab's search results bleed into a foreground tab's picker (and a cwd
/// switch mid-search show stale-directory candidates), since one slot cannot
/// distinguish "whose query is this." Owner-keying makes that structurally
/// impossible, the same shape `ConversationState`'s `SessionID`-keyed maps
/// use for N concurrent stream loops applied here to N concurrent composer
/// instances instead. App must `allocate` it.
package struct FileMentionState: Sendable {
    package var resultsByOwner: [ComposerMentionOwnerID: MentionSearchResult]
    /// Monotonic per-owner request counter — the stale-write guard for
    /// `Circuit.FileMention.search`, which is `dispatch`-driven and
    /// therefore fire-and-forget: a dispatched command cannot be recalled
    /// once enqueued, so staleness is declared as data instead. Bumped by the CALLER
    /// (`SessionsViewModel`'s `mentionSearchTrigger` closures), synchronously,
    /// before the dispatch — never by the executor — so two back-to-back
    /// triggers for the same owner disagree on "current" from the instant the
    /// second one fires, even before either dispatch reaches the front of the
    /// serial `CommandBus`. Missing key defaults to `0` (`FileMentionSearchPayload`
    /// mints its first generation as `1`, so a never-searched owner's `0`
    /// never matches a real payload's generation, matching the pre-search
    /// "nothing published yet" state `resultsByOwner`'s own missing-key case
    /// already means).
    package var generation: [ComposerMentionOwnerID: Int]

    package init(
        resultsByOwner: [ComposerMentionOwnerID: MentionSearchResult] = [:],
        generation: [ComposerMentionOwnerID: Int] = [:]
    ) {
        self.resultsByOwner = resultsByOwner
        self.generation = generation
    }
}
