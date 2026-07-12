import Kernel
import Contract

/// The reload stage sequence shared by `loadSessionConversationPipe`
/// (`LoadConversation.swift`, normal mode) and `reloadRewatchPipe`
/// (`WatchLoop.swift`, watch mode, feat: reflecting external updates) —
/// resolve ▶ preflight decision ▶ hydration verdict ▶ index ▶ digest ▶
/// effect. Extracted so the two callers share ONE implementation of the
/// resolve/index/digest logic (arch-circuit: "no business logic in stages,"
/// and never duplicated); only the 3 Switch translations differ per caller —
/// normal mode's skip-is-abort (`StreamingOwnership+Switch`,
/// `HydrationPreflight+Switch`, `HydrationVerdict+Switch`, all unchanged) vs.
/// watch mode's skip-is-re-arm (`WatchMode+Switch.swift`'s twins) — supplied
/// as translation closures, never a second implementation of the underlying
/// decisions.
///
/// `id` is a plain captured parameter, not something read off the flowing
/// `Cursor` — the Cursor's type changes shape through this sequence
/// (`SessionRef` → `SessionMeta` → `SessionFileRef?` → … →
/// `ConversationDigest`) and can no longer carry it past the first stage.
/// Both callers already know their id before entering (`payload.id` /
/// `cursor.id`), so it travels the same way `payload.id` already does
/// throughout `ResumeAgent.swift`/`RewindAgent.swift` — a captured
/// parameter, per "identity travels as a parameter."
extension PipeBuilder where Cursor == SessionID {
    func appendingSharedReloadStages(
        id: SessionID,
        streamingSwitch: @escaping @Sendable (RunStatus?) -> Verb<SessionRef>,
        preflightSwitch: @escaping @Sendable (SessionFileRef?) -> Verb<SessionFileRef>,
        verdictSwitch: @escaping @Sendable (SessionFileRef, Bool) -> Verb<SessionFileRef>
    ) -> PipeBuilder<Input, ConversationDigest> {
        self
        .pipe(note: "read the session's RunStatus, then the streaming guard (translation supplied by the caller)",
              divertsTo: ["Circuit.Sessions.watchLoop"]) {
            (kernel: Kernel, _: SessionID) -> Verb<SessionRef> in
            let status = await kernel.buffer.read(ConversationState.self).status[id]
            return streamingSwitch(status)
        }
        .pipe(Callable.Infrastructure.Sessions.resolve)
        .pipe(note: "Switch: not-found is fatal here (sessionResolveMissSwitch)") {
            (_: Kernel, meta: SessionMeta?) -> Verb<SessionMeta> in
            sessionResolveMissSwitch(ref: .id(id), meta: meta)
        }
        .map(note: "build the resolveRef payload from the resolved record") { meta in
            ResolveHistoryRefPayload(id: meta.id, scope: .project(meta.cwd), sweepsAll: true)
        }
        .pipe(Callable.Infrastructure.History.resolveRef)
        .pipe(note: "Switch: file gone (translation supplied by the caller)",
              divertsTo: ["Circuit.Sessions.cleanupWatch"]) {
            (_: Kernel, ref: SessionFileRef?) -> Verb<SessionFileRef> in
            preflightSwitch(ref)
        }
        .fork(
            pipeline(note: "b1: keep the ref as-is") {
                (_: Kernel, ref: SessionFileRef) -> Verb<SessionFileRef> in
                .next(ref)
            }.seal(),
            pipeline(note: "b2: the digest-or-skip verdict — an unchanged file, or a session gone .streaming meanwhile, keeps what the buffer has") {
                (_: Kernel, ref: SessionFileRef) -> Verb<SessionFileRef> in
                .next(ref)
            }
            .pipe(note: "read status + last-digest stamp — assemble the hydrationVerdict payload") {
                (kernel: Kernel, ref: SessionFileRef) -> Verb<HydrationVerdictComputePayload> in
                let state = await kernel.buffer.read(ConversationState.self)
                return .next(HydrationVerdictComputePayload(
                    status: state.status[id],
                    indexed: state.indexedRef[id]?.stamp,
                    file: ref
                ))
            }
            .pipe(Callable.Compute.Sessions.hydrationVerdict)   // HydrationVerdictComputePayload -> Bool
            .seal(),
            note: "A ⇒ B,C — the ref flows on while the verdict is computed; joined as a flat (ref, verdict) pair"
        )
        .pipe(note: "Switch: verdict (translation supplied by the caller)",
              divertsTo: ["Circuit.Sessions.watchLoop"]) {
            (_: Kernel, pair: (SessionFileRef, Bool)) -> Verb<SessionFileRef> in
            verdictSwitch(pair.0, pair.1)
        }
        .pipe(Callable.Infrastructure.History.index)
        .fork(
            pipeline(note: "A: keep the indexed raw as-is") {
                (_: Kernel, raw: SessionRawIndexed) -> Verb<SessionRawIndexed> in
                .next(raw)
            }.seal(),
            pipeline(note: "B: scan this reload's raw lines for a parent task-notification answering a still-.running known subagent's toolUseID — an immediacy optimization ahead of SubagentsState.markAllRunningDone's settle-time sweep, which alone guarantees correctness, so a miss here costs nothing but promptness. Filtered to .running (SubagentsState.runningSubagents): a long-lived tab with every subagent already settled aborts this branch early with a typed nil — Compute.Subagent.detectCompletions is never invoked (the original early-return's behavior, expressed as a branch abort instead of a guard inside an effect) — and A's raw still flows on undisturbed") {
                (kernel: Kernel, raw: SessionRawIndexed) -> Verb<DetectSubagentCompletionsPayload> in
                let running = await kernel.buffer.read(SubagentsState.self).runningSubagents(forParent: id)
                guard !running.isEmpty else { return .abort([String]?.none as Any) }
                return .next(DetectSubagentCompletionsPayload(lines: raw.lines, subagents: running))
            }
            .pipe(Callable.Compute.Subagent.detectCompletions)
            .map(note: "wrap as Optional — the branch's declared output must match the early-abort's typed nil") { $0 as [String]? }
            .seal(),
            note: "A,B — the indexed raw flows on while the completion scan (if any subagents are still running) computes alongside it"
        )
        .effect(note: "place: settle any matched subagent(s) to .done — fetch already happened inside branch B (SubagentsState.runningSubagents), so this is place-only, matching arch-circuit's effect budget") { kernel, joined in
            guard let matched = joined.1, !matched.isEmpty else { return }
            await kernel.buffer.mutate(SubagentsState.self) {
                for agentID in matched { $0.runStatus[agentID] = .done }
            }
        }
        .map(note: "collapse back to the indexed raw — attach the window size (ConversationWindow.size)") { (joined: (SessionRawIndexed, [String]?)) in
            DigestComputePayload(raw: joined.0)
        }
        .pipe(Callable.Compute.History.digest)
        .effect(note: "publish window/older/aggregate/indexedRef (applyDigest — streaming re-checked atomically inside mutate)") { kernel, digest in
            await kernel.buffer.mutate(ConversationState.self) {
                $0.applyDigest(digest, for: id)
            }
        }
    }
}
