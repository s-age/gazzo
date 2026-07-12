import Foundation

// MARK: - Agent saga plans (Compute.Agent's carrier Returns)
//
// One plan per saga: the *whole* prepare composition — the updated/new
// record, the ready `SpawnSpec`, and the optimistic turn(s) to place — comes
// back from a single `Compute.Agent.*Plan` call. The plan is the pipe's
// cursor from that stage on: because the Return carries every value
// downstream stages need, nothing ever has to ride "alongside" the flow and
// no Circuit closure ever has to compose (the carrier-Return doctrine —
// `arch-circuit.md`). All three share the `meta` + `spec` shape so the saga
// pipes stay symmetric (`save`'s tap and `spawn`'s pipe both project the
// same field — `.meta` / `.spec` — via a `.map` ahead of the symbol stage,
// see `StartAgent.swift`/`ResumeAgent.swift`/`RewindAgent.swift`).

/// `Compute.Agent.startPlan`'s Return: the brand-new session's record, the
/// user's own instruction as the seed turn, and the resolved spawn spec.
package struct StartPlan: Sendable, Equatable {
    /// The new managed record (persist + `SessionsState.upsert`).
    package let meta: SessionMeta
    /// What `ConversationState.beginStreaming(seeding:for:)` places: the
    /// prompt as the optimistic user `Turn` (the own-instruction visibility
    /// fix — the loop only ever appends assistant turns).
    package let seed: [Turn]
    /// The ready spawn: mode `.start`, directive already applied.
    package let spec: SpawnSpec

    package init(meta: SessionMeta, seed: [Turn], spec: SpawnSpec) {
        self.meta = meta
        self.seed = seed
        self.spec = spec
    }
}

/// `Compute.Agent.resumePlan`'s Return: the updated record (labels appended,
/// `lastResumedAt` bumped), the follow-up instruction as the turn to append,
/// and the resolved spawn spec.
package struct ResumePlan: Sendable, Equatable {
    /// The updated managed record (persist + `SessionsState.upsert`).
    package let meta: SessionMeta
    /// What `ConversationState.beginStreaming(appending:for:)` places — a
    /// resume keeps the buffered conversation and appends only this.
    package let followUp: Turn
    /// The ready spawn: mode `.resume`, cwd verdict and effective model
    /// already applied, the record's persisted launch options re-applied.
    package let spec: SpawnSpec

    package init(meta: SessionMeta, followUp: Turn, spec: SpawnSpec) {
        self.meta = meta
        self.followUp = followUp
        self.spec = spec
    }
}

/// `Compute.Agent.rewindPlan`'s Return: the fork's new record, the seed the
/// new conversation starts from (the inherited prefix plus the edited
/// instruction as the optimistic user turn), and the resolved spawn spec
/// (mode `.fork` with the anchor uuid, or a plain `.start` when the anchor
/// is `.fresh` — the first-instruction edit has no history to inherit).
package struct RewindPlan: Sendable, Equatable {
    /// The NEW session's managed record (persist + `SessionsState.upsert`);
    /// the source session is never touched.
    package let meta: SessionMeta
    /// What `ConversationState.beginStreaming(seeding:for:)` places under
    /// the NEW id.
    package let seed: [Turn]
    package let spec: SpawnSpec

    package init(meta: SessionMeta, seed: [Turn], spec: SpawnSpec) {
        self.meta = meta
        self.seed = seed
        self.spec = spec
    }
}
