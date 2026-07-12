import Kernel
import Contract

/// Pipeline: `Compute.Agent.startPlan ▶ fork(keep-plan, Infrastructure.Files.requireCwd on \.spec.cwd) ▶ fork(keep-plan, Infrastructure.Sessions.save on \.meta) ▶ effect(SessionsState.upsert + beginStreaming(seeding:)) ▶ map(\.spec) ▶ Infrastructure.Agent.spawn ▶ map(→ StreamCursor) ▶ effect(ActiveRunsState.begin) ▶ Bridge (.divert → streamLoopPipe)`
///
/// The whole saga is ONE pipe: the prepare composition comes back from a
/// single `Compute.Agent.startPlan` call as the `StartPlan` carrier, and
/// because that Return holds everything downstream needs (meta, seed turns,
/// ready `SpawnSpec`), every later stage is a projection (`.map`) or a
/// placement (`.effect`) — no value rides "alongside", no Circuit closure
/// composes (the carrier-Return doctrine, `arch-circuit.md`). There is no
/// `tap(symbol, adapt:)` shape: `requireCwd`/`save` each need to run on one field of the plan
/// while the whole plan keeps flowing, so each is a `fork` (pass-through
/// branch + `.map { project }.pipe(sym)` branch) collapsed back with
/// `.map { $0.0 }` — two forks, not one, so `requireCwd`'s fail-before-spawn
/// ordering ahead of the persist stays sequential (fork's own branches run
/// concurrently, but the fork stages themselves are still pipe-sequential).
///
/// The spawn is a plain pipe stage (plan ⇒ handle, A ⇒ B): the only context
/// downstream needs is the session id, and that is the captured
/// `payload.sessionID` — identity travels as a parameter, never rides
/// alongside (`plan.meta.id == payload.sessionID` by construction:
/// `Compute.Agent.startPlan` builds `meta` from `payload.sessionID`, see
/// `AgentCompute.swift`). The handle is published into `ActiveRunsState`
/// right after, so *nothing* has to hold it locally: the stop saga, the
/// executor's release and the error boundary all fetch it from the buffer
/// (`StreamHandle` is a Sendable id — "only ids cross the bus" holds).
///
/// `requireCwd` runs before the spawn because a Cmd+Enter pick can point at a
/// directory that vanished between selection and send, and
/// `Infrastructure.Agent.spawn` has no clearer failure mode than an opaque
/// `Process.run()` error.
///
/// Session id: Presentation mints it and the spawn passes `--session-id`, so
/// Claude Code writes under the same id — see `streamLoopPipe`'s init effect
/// for the defensive reconcile.

// MARK: - The pipe

package func startAgentPipe(_ payload: StartAgentPayload) -> Pipe<StartAgentPayload, AgentResult> {
    pipeline(Callable.Compute.Agent.startPlan)                    // payload → StartPlan
    .fork(
        pipeline(note: "b1: keep the plan as-is") {
            (_: Kernel, plan: StartPlan) -> Verb<StartPlan> in
            .next(plan)
        }.seal(),
        pipeline(note: "b2: the pick may have vanished between selection and send — fail before any spawn") {
            (_: Kernel, plan: StartPlan) -> Verb<StartPlan> in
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
            (_: Kernel, plan: StartPlan) -> Verb<StartPlan> in
            .next(plan)
        }.seal(),
        pipeline(note: "b2: persist the new managed record") {
            (_: Kernel, plan: StartPlan) -> Verb<StartPlan> in
            .next(plan)
        }
        .map(note: "project the record") { $0.meta }
        .pipe(Callable.Infrastructure.Sessions.save)
        .seal(),
        note: "A,B — Sessions.save runs on the record while the whole plan flows on; joined as a flat tuple, collapsed below"
    )
    .map(note: "collapse — branch B was the persist side effect only") { $0.0 }
    .effect(note: "publish: SessionsState.upsert + beginStreaming(seeding:) — the own-instruction visibility fix; one atomic mutate each") { kernel, plan in
        await kernel.buffer.mutate(SessionsState.self) {
            $0.upsert(plan.meta)
        }
        await kernel.buffer.mutate(ConversationState.self) {
            $0.beginStreaming(seeding: plan.seed, for: plan.meta.id)
        }
    }
    .map(note: "project the ready spec") { $0.spec }
    .pipe(Callable.Infrastructure.Agent.spawn)                    // plan ⇒ handle
    .map(note: "→ StreamCursor (handle + session id — the captured payload.sessionID; identity travels as a parameter)") {
        StreamCursor(handle: $0, sessionID: payload.sessionID)
    }
    .effect(note: "publish the run's handle into ActiveRunsState — from here the run is operable (stop saga) without any local state") { kernel, cursor in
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

/// Executor: a stateless error boundary. Everything else — composition,
/// persistence, publishes, the spawn, the loop — is the pipe. The catch
/// reaches `publishAgentRunFailure` with `payload.sessionID` (identity
/// travels as a parameter — never re-derived), and its own `releaseRun`
/// releases the run for this UNEXPECTED-throw exit path only (handle fetched
/// from `ActiveRunsState`; a run the stop saga already released is a no-op).
/// The SUCCESS path's release lives in the shared `streamLoopPipe`'s own
/// terminal effect (`StreamLoop.swift`'s publish effect /
/// `EndingReason.swift`'s `endingReasonSettlePipe`, the loop's two
/// AgentResult-producing termini): every normal completion of the loop
/// (success, CLI-level failure, stop) reaches one of those without throwing,
/// so this executor's own `do` block does not need its own release call.
package func startAgent(_ kernel: Kernel, _ payload: StartAgentPayload) async throws {
    do {
        try await kernel.run(startAgentPipe(payload), payload)
    } catch {
        await publishAgentRunFailure(
            kernel, sessionID: payload.sessionID,
            symbolID: Callable.Circuit.Agent.start.id, error: error
        )
        await releaseRun(kernel, sessionID: payload.sessionID)
        throw error
    }
}

// MARK: - Shared executor helpers

/// The shared release: dispatch the existing `Circuit.Agent.stop` saga
/// (idempotent — its own head-stage gate reads `ActiveRunsState` and aborts
/// silently when the run already has no live handle, the same "stale Stop is
/// silently done" no-op the user-facing affordance relies on) rather than
/// resolving+stopping the handle here itself. Fire-and-forget: release is
/// always the last thing on every exit path, so nothing downstream needs to
/// await it finishing. Called from two kinds of exit path: each agent
/// executor's own `catch` here (the UNEXPECTED-throw path), and
/// `StreamLoop.swift`'s publish effect /
/// `EndingReason.swift`'s `endingReasonSettlePipe`, the shared
/// `streamLoopPipe`'s own two AgentResult-producing termini (the NORMAL
/// completion path: success, CLI-level failure, or stop). Every run takes
/// exactly one of the two kinds, so this still fires exactly once per run.
func releaseRun(_ kernel: Kernel, sessionID: SessionID) async {
    kernel.dispatch(Callable.Circuit.Agent.stop, sessionID)
}

/// The agent executors' shared `catch` body. **Cancellation first**: a
/// teardown Task cancellation (quit — the loop's `readLine` throws
/// `CancellationError` when its handler SIGTERMs the child) lands as
/// `.stopped`, never `.failed(reason:)`. Anything else (spawn error,
/// decode-side `.fail`, vanished cwd, a failed resolve) is a real failure:
/// settle `.failed(reason:)` for the session's status footer AND raise the
/// global banner (`KernelErrorState` — the same channel `dispatch`'s error
/// sink targets; the agent sagas are `call`-driven from a Presentation `Task`
/// whose `try?` drops the throw, so without this write a big-picture failure
/// would never reach the banner). Both writes go through
/// `ConversationState.settle` — a `.stopped` the stop saga already published
/// must survive (the terminal invariant). Reasons come from
/// `localizedDescription` — the Contract domain errors are `DescribedError`,
/// so that is their real message, and Foundation errors (e.g.
/// `Process.run()`'s "doesn't exist") are already human-readable. Buffer
/// writes are Circuit-native (arch-circuit's effects rule) — this helper
/// never migrates to Compute/Infrastructure.
func publishAgentRunFailure(
    _ kernel: Kernel,
    sessionID: SessionID,
    symbolID: String,
    error: any Error
) async {
    if error is CancellationError {
        await kernel.buffer.mutate(ConversationState.self) {
            $0.settle(.stopped, for: sessionID)
        }
        // A settle-time sweep (see StreamLoop.swift's own call
        // site for the invariant) — covers a teardown Task cancellation of
        // start/resume/rewind, one of the 4 places ConversationState.settle
        // is called.
        await kernel.buffer.mutate(SubagentsState.self) {
            $0.markAllRunningDone(forParent: sessionID)
        }
        return
    }
    let reason = error.localizedDescription
    await kernel.buffer.mutate(ConversationState.self) {
        $0.settle(.failed(reason: reason), for: sessionID)
    }
    await kernel.buffer.mutate(SubagentsState.self) {
        $0.markAllRunningDone(forParent: sessionID)
    }
    await kernel.buffer.mutate(KernelErrorState.self) {
        $0.message = "\(symbolID): \(reason)"
    }
}
