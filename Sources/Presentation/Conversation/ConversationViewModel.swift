import Foundation
import Observation
import Kernel
import Contract

/// View model for the live conversation renderer: per-session reads over
/// `ConversationState` (single source of truth, written only by the stream
/// loop). Evaluated in the SwiftUI body, each read registers the observation
/// that re-renders the turn list as the divert loop appends — nothing is ever
/// returned by value to the UI.
@Observable
@MainActor
package final class ConversationViewModel {
    private let kernel: Kernel
    /// The effective model catalog, read fresh per `stats(for:)` evaluation —
    /// the same injection seam as `ComposerViewModel.modelCatalog` (`GazzoApp`
    /// passes a closure deriving `ModelCatalog.effective` from the
    /// `SettingsState` buffer), so a user-defined model's context window
    /// sizes the gauge denominator without this VM knowing about settings.
    private let modelCatalog: @MainActor () -> ModelCatalog.Lineup

    /// The inline turn images' display-time reader — one per
    /// VM, but stateless beyond the kernel: the thumbnail cache behind it is
    /// the process-shared `ArtifactThumbnailCache`.
    let imageLoader: TurnImageLoader

    /// The relay conduit `RootView` observes to reveal a gazzo image in the
    /// Artifact pane's browser — the one-shot settle-marker
    /// shape `SpyViewModel.importedSessionID` / `ArtifactViewModel.
    /// pendingOpenSessionID` established: Presentation cannot reach another
    /// pane's view model directly; only `RootView` holds both.
    private(set) var pendingRevealArtifactID: ArtifactID?

    package init(
        kernel: Kernel,
        modelCatalog: @escaping @MainActor () -> ModelCatalog.Lineup = { ModelCatalog.builtin }
    ) {
        self.kernel = kernel
        self.modelCatalog = modelCatalog
        self.imageLoader = TurnImageLoader(kernel: kernel)
    }

    /// An inline image's "Show in Artifact Pane" gesture — publishes the
    /// one-shot intent `RootView`'s conduit consumes.
    func requestRevealArtifact(_ id: ArtifactID) {
        pendingRevealArtifactID = id
    }

    func revealArtifactDidSettle() {
        pendingRevealArtifactID = nil
    }

    func turns(for id: SessionID) -> [Turn] {
        kernel.buffer.read(ConversationState.self).turns[id] ?? []
    }

    func status(for id: SessionID) -> RunStatus? {
        kernel.buffer.read(ConversationState.self).status[id]
    }

    /// Whether older (not-yet-loaded) turns remain — the top sentinel's
    /// visibility: the infinite scroll only exists while there are pages.
    func hasOlderTurns(for id: SessionID) -> Bool {
        !(kernel.buffer.read(ConversationState.self).older[id]?.isEmpty ?? true)
    }

    /// Page one older-turn window in (the sentinel's `onAppear`). The
    /// pipeline dedupes in-flight loads via `isLoadingOlder`, so a re-fire
    /// while loading is a no-op.
    func loadOlderTurns(for id: SessionID) {
        kernel.dispatch(Callable.Circuit.Sessions.loadOlderTurns, LoadOlderTurnsPayload(id: id))
    }

    /// Lazily decode one tool invocation's body/result (the accordion's
    /// first expansion). Already-filled tools abort inside the pipeline —
    /// the buffer doubles as the cache.
    func loadToolDetail(for id: SessionID, toolUseID: String) {
        kernel.dispatch(
            Callable.Circuit.Sessions.loadToolDetail,
            LoadToolDetailPayload(id: id, toolUseID: toolUseID)
        )
    }

    /// The composer gauge's numbers, derived per read (observation keeps them
    /// live as the stream loop appends).
    ///
    /// **Group by `messageID`, never count raw turns.** One API call fans out
    /// into one record *per content block*, each repeating the same usage —
    /// counting turns or summing usage per turn over-counts several-fold
    /// (observed 471 records for 228 calls). A `nil` messageID (drift, old
    /// records) falls back to counting the turn as its own call.
    ///
    /// Context size is the newest usage-bearing turn's own reading — each
    /// assistant turn now carries its own call's `usage` (live-streamed or
    /// hydrated). Deliberately NOT the run's `.done` result usage: that event
    /// sums every call the invocation made, so on a multi-call run it inflates
    /// the context reading several-fold (verified: a 4-call run reporting a
    /// context of ~25k had a `result.usage` of ~99k, exactly the 4 calls'
    /// sum). `.done`'s usage stays reserved for the status footer's per-run
    /// token-spend display, a different (and correctly cumulative) metric.
    func stats(for id: SessionID) -> ConversationStats {
        let state = kernel.buffer.read(ConversationState.self)

        // Windowed sessions: the digest's whole-file aggregate (advanced live
        // by the stream loop) is the source — the buffered turns are only a
        // window, so walking them would under-count everything.
        if let aggregate = state.aggregate[id] {
            let current = aggregate.latestUsage?.contextTokens ?? 0
            let model = aggregate.latestUsage?.model
            return ConversationStats(
                apiCalls: aggregate.apiCallCount,
                toolUses: aggregate.toolUseCount,
                contextTokens: current,
                cumulativeNewInputTokens: aggregate.cumulativeNewInputTokens,
                cumulativeOutputTokens: aggregate.cumulativeOutputTokens,
                model: model,
                contextWindow: ModelCatalog.contextWindow(forModel: model, in: modelCatalog())
            )
        }

        // Never digested (a brand-new session streaming its first run): the
        // live turns are complete, so the original walk stays correct.
        let turns = state.turns[id] ?? []
        let assistantTurns = turns.filter { $0.role == .assistant }

        var seenCalls = Set<String>()
        var apiCalls = 0
        var cumulativeNewInput = 0
        var cumulativeOutput = 0
        for turn in assistantTurns {
            if let messageID = turn.messageID {
                guard seenCalls.insert(messageID).inserted else { continue }
            }
            apiCalls += 1
            if let usage = turn.usage {
                // Cache *reads* are replayed context, not new consumption —
                // summing them makes the total meaningless (13,000%+).
                cumulativeNewInput += usage.inputTokens + usage.cacheCreationTokens
                cumulativeOutput += usage.outputTokens
            }
        }

        let lastUsage = assistantTurns.last { $0.usage != nil }?.usage
        let current = lastUsage?.contextTokens ?? 0
        let model = lastUsage?.model

        return ConversationStats(
            apiCalls: apiCalls,
            toolUses: turns.reduce(0) { $0 + $1.toolUses.count },
            contextTokens: current,
            cumulativeNewInputTokens: cumulativeNewInput,
            cumulativeOutputTokens: cumulativeOutput,
            model: model,
            contextWindow: ModelCatalog.contextWindow(forModel: model, in: modelCatalog())
        )
    }
}
