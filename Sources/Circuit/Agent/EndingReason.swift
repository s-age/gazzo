import Kernel
import Contract

/// Pipeline: `resolve (fork(keep-lookup, Infrastructure.Sessions.resolve) then .pipe+Switch on its own Optional; miss ▶ settle tail) ▶ resolveRef (Infrastructure.History.resolveRef, .pipe+Switch on its own Optional; miss ▶ settle tail) ▶ read (fork(keep-carrier, Infrastructure.History.read) then .pipe+Switch on its own Optional; miss ▶ settle tail) ▶ apiReason (fork(keep-carrier, Compute.History.apiErrorReason) then .pipe+Switch; ALWAYS ▶ settle tail — nil is a valid answer, not a miss)`
///
/// Handles the case where a child dies on an **API error**: it emits no
/// `result` event and (usually) no stderr — stdout just EOFs and
/// `Compute.Stream.loopVerdict` can only say "claude exited with code 1".
/// The real reason ("prompt is too long: 211860 tokens > 200000 maximum",
/// 2026-07-03 live case) is recorded in the session's native jsonl as a
/// synthetic assistant record, so `EndingReasonRoute+Switch` detours an
/// `.ended`+`.failed` verdict here to read the jsonl tail back.
///
/// Strictly best-effort: every lookup's miss — always a plain `nil` —
/// diverts straight to `endingReasonSettlePipe()` with no `apiReason`,
/// keeping the verdict's own reason untouched.
///
/// ## Shared contract shape
///
/// All 4 stages (`resolve`, `resolveRef`, `read`, `apiReason`) are
/// `.pipe(symbol)` + Switch — no `kernel.call` anywhere in this file.
/// `resolve`/`read`/`resolveRef` each return an Optional for every caller
/// (miss severity is a fact of the calling context, not the port); each
/// fail-fast caller elsewhere declares its own fatality with its own
/// visible Switch (`SessionResolveMiss+Switch.swift`/
/// `HistoryReadMiss+Switch.swift` — `.fail(...)` instead of `.divert`).
/// This pipe is the swallow side of that same shared contract:
/// `resolve`/`read` are `fork(keep-carrier, .pipe(symbol))` + a Switch that
/// `.divert`s a miss to the settle tail, the exact shape `resolveRef`/
/// `apiReason` already use.
package func endingReasonPipe() -> Pipe<EndingReasonLookup, AgentResult> {
    pipeline(note: "head: EndingReasonLookup enters (EndingReasonRoute+Switch's own divert payload)") {
        (_: Kernel, lookup: EndingReasonLookup) -> Verb<EndingReasonLookup> in
        .next(lookup)
    }
    .fork(
        pipeline(note: "A: keep the lookup as-is") {
            (_: Kernel, lookup: EndingReasonLookup) -> Verb<EndingReasonLookup> in
            .next(lookup)
        }.seal(),
        pipeline(note: "B: project the SessionRef for the symbol call") {
            (_: Kernel, lookup: EndingReasonLookup) -> Verb<SessionRef> in
            .next(.id(lookup.final.sessionID))
        }
        .pipe(Callable.Infrastructure.Sessions.resolve)   // -> SessionMeta?
        .seal(),
        note: "A,B — the lookup flows on while resolve computes in parallel"
    )
    .pipe(note: "resolve — Switch on resolve's own Optional (kernel.call elimination: contract inverted for every caller); miss diverts to the settle tail with no apiReason, hit flows the managed record on",
          divertsTo: ["Circuit.Agent.endingReasonSettle"]) {
        (_: Kernel, joined: (EndingReasonLookup, SessionMeta?)) -> Verb<EndingReasonMeta> in
        guard let meta = joined.1 else {
            return .divert(Diversion(
                endingReasonSettlePipe(),
                EndingReasonOutcome(final: joined.0.final, verdictReason: joined.0.verdictReason, apiReason: nil)
            ))
        }
        return .next(EndingReasonMeta(final: joined.0.final, verdictReason: joined.0.verdictReason, meta: meta))
    }
    .fork(
        pipeline(note: "A: keep meta as-is") {
            (_: Kernel, meta: EndingReasonMeta) -> Verb<EndingReasonMeta> in
            .next(meta)
        }.seal(),
        pipeline(note: "B: build the resolveRef payload from the resolved managed record") {
            (_: Kernel, meta: EndingReasonMeta) -> Verb<ResolveHistoryRefPayload> in
            .next(ResolveHistoryRefPayload(id: meta.meta.id, scope: .project(meta.meta.cwd), sweepsAll: true))
        }
        .pipe(Callable.Infrastructure.History.resolveRef)   // -> SessionFileRef?
        .seal(),
        note: "A,B — meta flows on while resolveRef computes in parallel"
    )
    .pipe(note: "resolveRef — Switch on resolveRef's own Optional (contract unchanged — it already returned SessionFileRef?, matching every other caller's Switch); miss diverts to the settle tail, hit flows the native jsonl's ref on",
          divertsTo: ["Circuit.Agent.endingReasonSettle"]) {
        (_: Kernel, joined: (EndingReasonMeta, SessionFileRef?)) -> Verb<EndingReasonRef> in
        guard let ref = joined.1 else {
            return .divert(Diversion(
                endingReasonSettlePipe(),
                EndingReasonOutcome(final: joined.0.final, verdictReason: joined.0.verdictReason, apiReason: nil)
            ))
        }
        return .next(EndingReasonRef(final: joined.0.final, verdictReason: joined.0.verdictReason, ref: ref))
    }
    .fork(
        pipeline(note: "A: keep the ref as-is") {
            (_: Kernel, ref: EndingReasonRef) -> Verb<EndingReasonRef> in
            .next(ref)
        }.seal(),
        pipeline(note: "B: project ref.ref for the symbol call") {
            (_: Kernel, ref: EndingReasonRef) -> Verb<SessionFileRef> in
            .next(ref.ref)
        }
        .pipe(Callable.Infrastructure.History.read)   // -> SessionRaw?
        .seal(),
        note: "A,B — the ref flows on while read computes in parallel"
    )
    .pipe(note: "read — Switch on read's own Optional (kernel.call elimination: contract inverted for every caller); miss diverts to the settle tail, hit flows the raw jsonl lines on",
          divertsTo: ["Circuit.Agent.endingReasonSettle"]) {
        (_: Kernel, joined: (EndingReasonRef, SessionRaw?)) -> Verb<EndingReasonRaw> in
        guard let raw = joined.1 else {
            return .divert(Diversion(
                endingReasonSettlePipe(),
                EndingReasonOutcome(final: joined.0.final, verdictReason: joined.0.verdictReason, apiReason: nil)
            ))
        }
        return .next(EndingReasonRaw(final: joined.0.final, verdictReason: joined.0.verdictReason, raw: raw))
    }
    .fork(
        pipeline(note: "A: keep the raw carrier as-is") {
            (_: Kernel, raw: EndingReasonRaw) -> Verb<EndingReasonRaw> in
            .next(raw)
        }.seal(),
        pipeline(note: "B: project raw.raw for the symbol call") {
            (_: Kernel, raw: EndingReasonRaw) -> Verb<SessionRaw> in
            .next(raw.raw)
        }
        .pipe(Callable.Compute.History.apiErrorReason)   // SessionRaw -> String?
        .seal(),
        note: "A,B — the raw carrier flows on while apiErrorReason computes in parallel"
    )
    .pipe(note: "apiReason — Compute.History.apiErrorReason; nil here is a VALID \"no error record\" result, not a miss, so this stage always diverts to the settle tail (no .next branch at all)",
          divertsTo: ["Circuit.Agent.endingReasonSettle"]) {
        (_: Kernel, joined: (EndingReasonRaw, String?)) -> Verb<AgentResult> in
        .divert(Diversion(
            endingReasonSettlePipe(),
            EndingReasonOutcome(final: joined.0.final, verdictReason: joined.0.verdictReason, apiReason: joined.1)
        ))
    }
    .seal()
}

/// The chain's common tail — every miss along `endingReasonPipe()`, and its
/// own always-diverting last stage, land here, so settle always happens
/// regardless of which lookup (if any) succeeded.
package func endingReasonSettlePipe() -> Pipe<EndingReasonOutcome, AgentResult> {
    pipeline(note: "head: the outcome enters (endingReasonPipe's own every-miss + always-diverting-last-stage tail)") {
        (_: Kernel, outcome: EndingReasonOutcome) -> Verb<EndingReasonOutcome> in
        .next(outcome)
    }
    .fork(
        pipeline(note: "A: keep the outcome as-is") {
            (_: Kernel, outcome: EndingReasonOutcome) -> Verb<EndingReasonOutcome> in
            .next(outcome)
        }.seal(),
        pipeline(note: "B: enrich only when apiReason is present against a still-failed verdict — the guard aborts this branch early with a typed nil otherwise (apiReason-absent / status-not-.failed both skip the call, matching the original guard-let's short circuit), so Compute.Stream.enrichedFailureReason is never invoked on the skip path") {
            (_: Kernel, outcome: EndingReasonOutcome) -> Verb<EnrichedReasonComputePayload> in
            guard let apiReason = outcome.apiReason, case .failed = outcome.final.status else {
                return .abort(String?.none as Any)
            }
            return .next(EnrichedReasonComputePayload(apiReason: apiReason, verdictReason: outcome.verdictReason))
        }
        .pipe(Callable.Compute.Stream.enrichedFailureReason)   // EnrichedReasonComputePayload -> String
        .map(note: "wrap as Optional — the branch's declared output must match the early-abort's typed nil") { $0 as String? }
        .seal(),
        note: "A,B — the outcome flows on while the enrichment (if any) computes in parallel"
    )
    .map(note: "compose the final RunStatus — a computed enrichment (branch B non-nil) replaces the status; otherwise final.status flows through untouched") { (joined: (EndingReasonOutcome, String?)) -> (final: AgentResult, status: RunStatus) in
        guard let enriched = joined.1 else {
            return (final: joined.0.final, status: joined.0.final.status)
        }
        return (final: joined.0.final, status: .failed(reason: enriched))
    }
    .effect(note: "publish: ConversationState.settle(status, for: final.sessionID) — own SessionID key only") { kernel, pair in
        await kernel.buffer.mutate(ConversationState.self) {
            $0.settle(pair.status, for: pair.final.sessionID)
        }
        // the settle-time sweep (see StreamLoop.swift's own call
        // site for the invariant).
        await kernel.buffer.mutate(SubagentsState.self) {
            $0.markAllRunningDone(forParent: pair.final.sessionID)
        }
    }
    .effect(note: "release: releaseRun (kernel.dispatch(Circuit.Agent.stop), fire-and-forget, idempotent) — tail-ized here from Start/Resume/Rewind's own executors (this is one of the shared stream loop's TWO terminal points that produce the final AgentResult — the other is StreamLoop.swift's own publish effect; every run's completion passes through exactly one of the two, so the release still fires exactly once per run)") { kernel, pair in
        await releaseRun(kernel, sessionID: pair.final.sessionID)
    }
    .pipe(note: "abort with the ORIGINAL final — unchanged; enrichment only affects the published RunStatus, and AgentResult is purely informational (kernel.run discards it), so there is no reason to re-run StreamVerdict+Switch") {
        (_: Kernel, pair: (final: AgentResult, status: RunStatus)) -> Verb<AgentResult> in
        .abort(pair.final)
    }
    .seal()
}
