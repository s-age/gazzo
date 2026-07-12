import Kernel
import Contract

/// Pipeline: `sourceID → SessionRef ▶ Infrastructure.Sessions.resolve ▶ fork(keep-record, Infrastructure.History.resolveRef — the preflight lookup) ▶ SessionHistoryPreflight+Switch ▶ buffer.read(ConversationState) + Compute.Agent.rewindPlan ▶ Infrastructure.Files.requireCwd (tap \.spec.cwd) ▶ Infrastructure.Sessions.save (tap \.meta) ▶ effect(SessionsState.upsert + beginStreaming(seeding:)) ▶ Infrastructure.Agent.spawn (\.spec) ▶ map(→ StreamCursor) ▶ effect(ActiveRunsState.begin) ▶ Bridge (.divert → streamLoopPipe)`
///
/// Same one-pipe shape as `startAgent`/`resumeAgent` (see StartAgent.swift's
/// header for the ActiveRuns rationale); rewind's differences are stages.
/// No `Carried` anywhere — every pairing is plain pipeline composition:
///
/// - **Preflight** (`fork` + the SAME `SessionHistoryPreflight+Switch` resume
///   uses): the spawned `--fork-session` child replays the source's native
///   jsonl — a source with none (stale record) would only fail inside the CLI
///   with "No conversation found with session ID: …" after a wasted spawn.
///   The record ⇒ lookup is A ⇒ B,C — the lookup consumes the record AND the
///   record itself flows on — so a `fork` (b1: keep-record pass-through, b2:
///   the `resolveRef` call) joins them as a flat `(record, ref)` pair the
///   Switch translates onto verbs.
/// - **The plan stage reads the buffer directly**: the payload names the
///   edited turn by its render id (`Turn.id`), and render ids are minted
///   fresh on every parse — only the very turn array the user clicked in can
///   resolve one. A single anonymous stage reads `ConversationState`
///   (`kernel.buffer.read`), projects `turns[source.id]`, and calls
///   `Compute.Agent.rewindPlan` with the flat `(source, turns)` composition.
///   The plan owns the fork-point rule, the new record (source's
///   model/cwd/options) and the seed (inherited prefix + the edited
///   instruction; `--fork-session` copies the inherited history into the
///   fork's own jsonl very early, so the fork is
///   self-contained from the first line). The assistant `sourceUUID`s inside
///   that array came from the same jsonl/stream Claude Code wrote, so they
///   are valid `--resume-session-at` addresses either way.
/// - **The spawn is a plain pipe stage** (plan ⇒ handle, A ⇒ B): the only
///   context downstream needs is the NEW session id, and that is the
///   captured `payload.newSessionID` — identity travels as a parameter,
///   never rides alongside.
/// - Everything publishes under the NEW id (`plan.meta.id` — the minted
///   `payload.newSessionID`); the source session is never touched.

// MARK: - The pipe

/// The pipeline as a value — the payload is captured (`newSessionID`,
/// `editedTurnID` and `instruction` fold into the plan; `sourceID` starts
/// the resolve).
package func rewindAgentPipe(_ payload: RewindAgentPayload) -> Pipe<RewindAgentPayload, AgentResult> {
    pipeline(note: "sourceID -> SessionRef") {
        (_: Kernel, payload: RewindAgentPayload) -> Verb<SessionRef> in
        .next(.id(payload.sourceID))
    }
    .pipe(Callable.Infrastructure.Sessions.resolve)               // SessionRef → SessionMeta? (the source)
    .pipe(note: "Switch: not-found is fatal here (sessionResolveMissSwitch)") {
        (_: Kernel, meta: SessionMeta?) -> Verb<SessionMeta> in
        sessionResolveMissSwitch(ref: .id(payload.sourceID), meta: meta)
    }
    .fork(
        pipeline(note: "b1: keep the source record as-is") {
            (_: Kernel, source: SessionMeta) -> Verb<SessionMeta> in
            .next(source)
        }.seal(),
        pipeline(note: "b2: preflight lookup — the source's native jsonl (the spawned --fork-session child replays it)") {
            (_: Kernel, source: SessionMeta) -> Verb<SessionMeta> in
            .next(source)
        }
        .map(note: "build the resolveRef payload from the source record") { source in
            ResolveHistoryRefPayload(id: source.id, scope: .project(source.cwd), sweepsAll: true)
        }
        .pipe(Callable.Infrastructure.History.resolveRef)
        .seal(),
        note: "A ⇒ B,C — the record flows on while its jsonl is looked up; joined as a flat (record, ref) pair"
    )
    .pipe(note: "Switch: stale record (no native jsonl) → SessionHistoryMissingError, no child ever spawned; found → the record flows on (SessionHistoryPreflight+Switch)") {
        (_: Kernel, pair: (SessionMeta, SessionFileRef?)) -> Verb<SessionMeta> in
        sessionHistoryPreflightSwitch(record: pair.0, ref: pair.1)
    }
    .pipe(note: "buffer.read(ConversationState) — assemble the rewindPlan payload (render ids resolve only in the source's buffered turns; the captured payload folds in newSessionID/editedTurnID/instruction)") {
        (kernel: Kernel, source: SessionMeta) -> Verb<RewindPlanComputePayload> in
        let turns = await kernel.buffer.read(ConversationState.self).turns[source.id] ?? []
        return .next(RewindPlanComputePayload(
            source: source,
            turns: turns,
            newSessionID: payload.newSessionID,
            editedTurnID: payload.editedTurnID,
            instruction: payload.instruction
        ))
    }
    .pipe(Callable.Compute.Agent.rewindPlan)   // RewindPlanComputePayload -> RewindPlan
    .fork(
        pipeline(note: "b1: keep the plan as-is") {
            (_: Kernel, plan: RewindPlan) -> Verb<RewindPlan> in
            .next(plan)
        }.seal(),
        pipeline(note: "b2: the source's stored cwd may have vanished — fail before any spawn") {
            (_: Kernel, plan: RewindPlan) -> Verb<RewindPlan> in
            .next(plan)
        }
        .map(note: "project the spec's cwd") { $0.spec.cwd }
        .pipe(Callable.Infrastructure.Files.requireCwd)
        .seal(),
        note: "A,B — requireCwd runs on the spec's cwd while the whole plan flows on; joined as a flat tuple, collapsed below"
    )
    .map(note: "collapse — branch B was the cwd guard only") { $0.0 }
    .fork(
        pipeline(note: "b1: keep the plan as-is") {
            (_: Kernel, plan: RewindPlan) -> Verb<RewindPlan> in
            .next(plan)
        }.seal(),
        pipeline(note: "b2: persist the NEW record") {
            (_: Kernel, plan: RewindPlan) -> Verb<RewindPlan> in
            .next(plan)
        }
        .map(note: "project the record") { $0.meta }
        .pipe(Callable.Infrastructure.Sessions.save)
        .seal(),
        note: "A,B — Sessions.save runs on the record while the whole plan flows on; joined as a flat tuple, collapsed below"
    )
    .map(note: "collapse — branch B was the persist side effect only") { $0.0 }
    .effect(note: "publish under the NEW id: SessionsState.upsert + beginStreaming(seeding:) — the inherited prefix + edited instruction land atomically with .streaming") { kernel, plan in
        await kernel.buffer.mutate(SessionsState.self) {
            $0.upsert(plan.meta)
        }
        await kernel.buffer.mutate(ConversationState.self) {
            $0.beginStreaming(seeding: plan.seed, for: plan.meta.id)
        }
    }
    .map(note: "project the ready spec") { $0.spec }
    .pipe(Callable.Infrastructure.Agent.spawn)                    // plan ⇒ handle (`--resume <source> --fork-session --session-id <new>`, or a plain start when the anchor is fresh)
    .map(note: "→ StreamCursor (handle + NEW session id — the captured payload.newSessionID; identity travels as a parameter)") {
        StreamCursor(handle: $0, sessionID: payload.newSessionID)
    }
    .effect(note: "publish the run's handle into ActiveRunsState") { kernel, cursor in
        await kernel.buffer.mutate(ActiveRunsState.self) {
            $0.begin(cursor.handle, for: cursor.sessionID)
        }
    }
    .pipe(note: "enter the shared Bridge — start, resume and rewind converge on the same stream loop",
          divertsTo: ["Circuit.Agent.streamLoop"]) {
        (_: Kernel, cursor: StreamCursor) -> Verb<AgentResult> in
        .divert(Diversion(streamLoopBridgePipe(), cursor))
    }
    .seal()
}

/// Executor: a stateless error boundary (the `startAgent` shape — see its
/// header: the SUCCESS path's `releaseRun` lives in the shared
/// `streamLoopPipe`'s own terminal effect). Failures are
/// published under the NEW id, whose tab Presentation already opened
/// optimistically.
package func rewindAgent(_ kernel: Kernel, _ payload: RewindAgentPayload) async throws {
    do {
        try await kernel.run(rewindAgentPipe(payload), payload)
    } catch {
        await publishAgentRunFailure(
            kernel, sessionID: payload.newSessionID,
            symbolID: Callable.Circuit.Agent.rewind.id, error: error
        )
        await releaseRun(kernel, sessionID: payload.newSessionID)
        throw error
    }
}
