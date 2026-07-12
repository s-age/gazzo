import Kernel
import Contract

/// Pipeline: `id → SessionRef ▶ Infrastructure.Sessions.resolve ▶ fork(keep-record, Infrastructure.History.resolveRef — the preflight lookup) ▶ SessionHistoryPreflight+Switch ▶ Compute.Agent.resumePlan ▶ Infrastructure.Files.requireCwd (tap \.spec.cwd) ▶ Infrastructure.Sessions.save (tap \.meta) ▶ effect(SessionsState.upsert + beginStreaming(appending:)) ▶ Infrastructure.Agent.spawn (\.spec) ▶ map(→ StreamCursor) ▶ effect(ActiveRunsState.begin) ▶ Bridge (.divert → streamLoopPipe)`
///
/// Same one-pipe shape as `startAgent` (see that file's header for the
/// ActiveRuns rationale); resume's differences are all *stages*, not
/// executor code:
///
/// - **Preflight** (`fork` + `SessionHistoryPreflight+Switch`): a resume
///   whose native jsonl is nowhere under the history root would spawn
///   `claude -p --resume <id>` only to have the CLI fail with "No
///   conversation found with session ID: …" — the stale-record case. The
///   record ⇒ lookup is A ⇒ B,C (the lookup consumes the record AND the
///   record itself flows on), so a fork (b1: keep-record, b2: the
///   `resolveRef` call — the resolved record's own stored cwd) joins them
///   as a flat `(record, ref)` pair;
///   the shared Switch translates the Optional onto verbs —
///   `.fail(SessionHistoryMissingError)` before any spawn, no child process,
///   no wasted labels/lastResumedAt persist for a doomed run.
/// - **`Compute.Agent.resumePlan`** folds the cwd verdict, the effective
///   model, the label-appended record and the ready spec (the record's
///   persisted `launchOptions` re-applied — without that every resume would
///   silently drop the allowed-tools/system-prompt/… the session was started
///   with) into the `ResumePlan` carrier.
/// - **`beginStreaming(appending:)`** — a resume keeps the buffered
///   conversation and appends only the follow-up turn (the plan's
///   `followUp`); one atomic mutate, the own-instruction visibility fix.
///
/// Read-modify-write across two separate flock acquisitions (resolve's
/// listManaged, then the save tap) — see `GazzoSessionStore.resolve`'s doc
/// comment for why that is an accepted, documented gap today.
///
/// Session id after `--resume`: empirically verified (Claude Code 2.1.198,
/// non-interactive `-p --resume`) that the reported id in the `system/init`
/// handshake matches the `--resume` argument — no drift observed. The stream
/// loop's init-reconcile effect (written for start, unchanged here) still
/// covers a future CLI version that does drift.

// MARK: - The pipe

/// The pipeline as a value — the payload is captured (`instruction`,
/// `directive` and `appendLabels` fold into the plan; `id` starts the
/// resolve).
package func resumeAgentPipe(_ payload: ResumeAgentPayload) -> Pipe<ResumeAgentPayload, AgentResult> {
    pipeline(note: "id -> SessionRef") {
        (_: Kernel, payload: ResumeAgentPayload) -> Verb<SessionRef> in
        .next(.id(payload.id))
    }
    .pipe(Callable.Infrastructure.Sessions.resolve)               // SessionRef → SessionMeta?
    .pipe(note: "Switch: not-found is fatal here (sessionResolveMissSwitch)") {
        (_: Kernel, meta: SessionMeta?) -> Verb<SessionMeta> in
        sessionResolveMissSwitch(ref: .id(payload.id), meta: meta)
    }
    .fork(
        pipeline(note: "b1: keep the resolved record as-is") {
            (_: Kernel, meta: SessionMeta) -> Verb<SessionMeta> in
            .next(meta)
        }.seal(),
        pipeline(note: "b2: preflight lookup — the session's native jsonl (stored-cwd scope, sweeping .all)") {
            (_: Kernel, meta: SessionMeta) -> Verb<SessionMeta> in
            .next(meta)
        }
        .map(note: "build the resolveRef payload from the resolved record") { meta in
            ResolveHistoryRefPayload(id: meta.id, scope: .project(meta.cwd), sweepsAll: true)
        }
        .pipe(Callable.Infrastructure.History.resolveRef)
        .seal(),
        note: "A ⇒ B,C — the record flows on while its jsonl is looked up; joined as a flat (record, ref) pair"
    )
    .pipe(note: "Switch: stale record (no native jsonl) → SessionHistoryMissingError, no child ever spawned; found → the record flows on (SessionHistoryPreflight+Switch)") {
        (_: Kernel, pair: (SessionMeta, SessionFileRef?)) -> Verb<SessionMeta> in
        sessionHistoryPreflightSwitch(record: pair.0, ref: pair.1)
    }
    .map(note: "build the resumePlan payload from the resolved record") { meta in
        ResumePlanComputePayload(
            meta: meta,
            instruction: payload.instruction,
            directive: payload.directive,
            appendLabels: payload.appendLabels
        )
    }
    .pipe(Callable.Compute.Agent.resumePlan)                      // → ResumePlan
    .fork(
        pipeline(note: "b1: keep the plan as-is") {
            (_: Kernel, plan: ResumePlan) -> Verb<ResumePlan> in
            .next(plan)
        }.seal(),
        pipeline(note: "b2: the session's stored cwd may have vanished — fail before any spawn") {
            (_: Kernel, plan: ResumePlan) -> Verb<ResumePlan> in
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
            (_: Kernel, plan: ResumePlan) -> Verb<ResumePlan> in
            .next(plan)
        }.seal(),
        pipeline(note: "b2: persist the updated record (labels appended, lastResumedAt bumped, model refreshed to this resume's effective model)") {
            (_: Kernel, plan: ResumePlan) -> Verb<ResumePlan> in
            .next(plan)
        }
        .map(note: "project the record") { $0.meta }
        .pipe(Callable.Infrastructure.Sessions.save)
        .seal(),
        note: "A,B — Sessions.save runs on the record while the whole plan flows on; joined as a flat tuple, collapsed below"
    )
    .map(note: "collapse — branch B was the persist side effect only") { $0.0 }
    .effect(note: "publish: SessionsState.upsert + beginStreaming(appending:) — the follow-up turn lands atomically with .streaming") { kernel, plan in
        await kernel.buffer.mutate(SessionsState.self) {
            $0.upsert(plan.meta)
        }
        await kernel.buffer.mutate(ConversationState.self) {
            $0.beginStreaming(appending: plan.followUp, for: plan.meta.id)
        }
    }
    .map(note: "project the ready spec") { $0.spec }
    .pipe(Callable.Infrastructure.Agent.spawn)                    // plan ⇒ handle (`claude -p --resume <id>`)
    .map(note: "→ StreamCursor (handle + session id — the captured payload.id; identity travels as a parameter)") {
        StreamCursor(handle: $0, sessionID: payload.id)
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
/// `streamLoopPipe`'s own terminal effect). Every throw —
/// the resolve included, which the pre-pipe era could not attribute (the id
/// only arrived with the resolved record; now it travels on the payload) —
/// reaches `publishAgentRunFailure` under `payload.id`: banner +
/// `.failed(reason:)` on the row.
package func resumeAgent(_ kernel: Kernel, _ payload: ResumeAgentPayload) async throws {
    do {
        try await kernel.run(resumeAgentPipe(payload), payload)
    } catch {
        await publishAgentRunFailure(
            kernel, sessionID: payload.id,
            symbolID: Callable.Circuit.Agent.resume.id, error: error
        )
        await releaseRun(kernel, sessionID: payload.id)
        throw error
    }
}
