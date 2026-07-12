import Kernel
import Contract

/// Pipeline: `fork(keep-cursor, readLine on \.handle) ▶ assemble StreamLoopRead (conditional cursor advance) ▶ fork(keep-read, parseEvent on \.line — .eof aborts the branch early) ▶ assemble StreamLoopUpdate (.eof short-circuits to .ended) ▶ StreamInitRoute+Switch (system/init → detour into handshakePipe) ▶ fork(keep-update, Compute.Stream.loopVerdict — the decision, computed once) ▶ EndingReasonRoute+Switch (.ended+.failed → detour into endingReasonPipe) ▶ effect(publish ConversationState) ▶ Switch (abort | self-divert)`
///
/// gazzo's signature `.divert` loop — **one** `Pipe<StreamCursor, AgentResult>`
/// value shared by `startAgent`, `resumeAgent` and `rewindAgent`: all three
/// enter through the shared Bridge (`StreamLoopPipe+Bridge.swift`), and the
/// loop's own Switch (`StreamVerdict+Switch.swift`) re-diverts into a fresh
/// `streamLoopPipe()` for every line. The framework guarantees a self-divert
/// is an *iteration*, not a recursion (`runStages` replaces its stage list —
/// O(1) stack no matter how many lines flow); never rewrite it as a recursive
/// call.
///
/// The port symbols (`readLine`, `parseEvent`) take only their own payloads
/// (`StreamHandle` / `String`), so keeping the `StreamCursor`/`StreamLoopRead`
/// riding alongside each call (how the cursor survives the loop and reaches
/// the next `Diversion`) is the `fork(pass-through, map{project}.pipe(sym))`
/// idiom: `readLine` runs on
/// branch B while branch A keeps the whole cursor flowing, collapsed by the
/// `.map` right after. The read stage's *conditional cursor advance*
/// (`markingEventSeen` only on `.line`) and the parse stage's *conditional
/// call* (`.eof` flows through as `.ended` without ever reaching
/// `parseEvent`) are both pure logic living in the `.map`/fork-branch stages
/// right after each fork — no kernel call in either, so no verb decision is
/// needed for the advance, and the parse branch's `.eof` case aborts that ONE
/// branch early with `nil` (the `pickListedFileStage`/`searchCatalogPipe`
/// per-branch-abort precedent — see `PipeBuilder+Fork.swift`'s doc: an abort
/// inside a fork branch fills only that branch's join slot, the fork itself
/// still completes) rather than ever invoking the symbol for `.eof`. The
/// verdict stage, similarly, is a `fork(keep-update, loopVerdict)` whose join
/// is a flat `(StreamLoopUpdate, AgentResult?)` pair (A ⇒ B,C: the update
/// flows on while the decision, computed once, is derived from it).
/// The loop payloads (`StreamLoopRead`/`Update`, `AgentResult`) live in
/// Contract — `Compute.Stream.loopVerdict`'s signature takes them, so they
/// are shared vocabulary, not Circuit-locals. The loop-ending rule itself is
/// `Compute.Stream.loopVerdict` (its contract lives on the port
/// requirement); this file owns only the wiring and the buffer publishes.
///
/// The one event that needs saga work rather than a publish — the
/// `system/init` handshake (MCP-server health warning, drifted-id
/// reconcile + save) — never reaches the verdict or the effect:
/// `StreamInitRoute+Switch` detours it into `handshakePipe()`
/// (`Handshake.swift`), whose every exit re-diverts back into this loop.
/// That keeps the publish effect within its budget (fetch + place only) and
/// keeps init's I/O off the per-line hot path (init arrives once per child).
///
/// The other detour, on the verdict's own output rather than a raw event: a
/// child that dies on an **API error** emits no `result` event and (usually)
/// no stderr — stdout just EOFs and `Compute.Stream.loopVerdict` can only say
/// "claude exited with code 1". The real reason ("prompt is too long: 211860
/// tokens > 200000 maximum", 2026-07-03 live case) is recorded in the
/// session's native jsonl as a synthetic assistant record, so
/// `EndingReasonRoute+Switch` detours an `.ended`+`.failed` pair into
/// `endingReasonPipe()` (`EndingReason.swift`) to read the jsonl tail back
/// and (best-effort — every lookup is `try?`) prepend that message to the
/// reason. Its settle tail (`endingReasonSettlePipe()`) publishes the
/// (possibly enriched) status and `.abort`s in place of the rest of this
/// loop iteration — success and stop endings, and result-event failures
/// (which already carry the CLI's own text), never take this detour.

// MARK: - The pipe

package func streamLoopPipe() -> Pipe<StreamCursor, AgentResult> {
    pipeline(note: "head: the StreamCursor enters (the Bridge's initial payload, or a self-divert's carried-forward cursor)") {
        (_: Kernel, cursor: StreamCursor) -> Verb<StreamCursor> in
        .next(cursor)
    }
    .fork(
        pipeline(note: "b1: keep the cursor as-is") {
            (_: Kernel, cursor: StreamCursor) -> Verb<StreamCursor> in
            .next(cursor)
        }.seal(),
        pipeline(note: "b2: read the next line/EOF chunk") {
            (_: Kernel, cursor: StreamCursor) -> Verb<StreamCursor> in
            .next(cursor)
        }
        .map(note: "project the run's handle") { $0.handle }
        .pipe(Callable.Infrastructure.Agent.readLine)
        .seal(),
        note: "A,B — readLine runs on the handle while the whole cursor flows on; joined as a flat tuple, collapsed below"
    )
    .map(note: "assemble StreamLoopRead — a .line advances the cursor's sawEvent (so the ending verdict can tell a clean post-stream EOF from a child that died mute); everything else keeps the cursor unchanged") { pair in
        let (cursor, chunk) = pair
        let advanced = if case .line = chunk { cursor.markingEventSeen() } else { cursor }
        return StreamLoopRead(cursor: advanced, chunk: chunk)
    }
    .fork(
        pipeline(note: "b1: keep the read as-is") {
            (_: Kernel, read: StreamLoopRead) -> Verb<StreamLoopRead> in
            .next(read)
        }.seal(),
        pipeline(note: "b2: only .line reaches Compute.Stream.parseEvent — a guarded project so .eof aborts this branch early with nil, the symbol never called (the pickListedFileStage/searchCatalogPipe per-branch-abort precedent, applied to a conditional CALL rather than a conditional error)") {
            (_: Kernel, read: StreamLoopRead) -> Verb<String> in
            guard case .line(let line) = read.chunk else {
                return .abort(StreamEvent?.none as Any)
            }
            return .next(line)
        }
        .pipe(Callable.Compute.Stream.parseEvent)
        .map(note: "wrap so .eof's early-abort nil and .line's parsed event share one Optional type for the join") { StreamEvent?.some($0) }
        .seal(),
        note: "A,B — parseEvent runs on the line while the read flows on; joined as a flat (read, parsedEvent?) pair"
    )
    .map(note: "assemble StreamLoopUpdate — .eof flows through as .ended (parsedEvent is nil, untouched); .line unwraps the parsed event (never nil on this arm — the fork branch above only aborts to nil on .eof)") { pair in
        let (read, parsedEvent) = pair
        switch read.chunk {
        case .line:
            return StreamLoopUpdate(cursor: read.cursor, signal: .event(parsedEvent!))
        case .eof(let exitCode, let stderr):
            return StreamLoopUpdate(cursor: read.cursor, signal: .ended(exitCode: exitCode, stderr: stderr))
        }
    }
    .pipe(note: "Switch: system/init → detour into handshakePipe (warning + drift reconcile — once per child, off the hot path); everything else flows to the verdict (StreamInitRoute+Switch)",
          divertsTo: ["Circuit.Agent.handshake"]) {
        (_: Kernel, update: StreamLoopUpdate) -> Verb<StreamLoopUpdate> in
        streamInitRouteSwitch(update)
    }
    .fork(
        pipeline(note: "b1: keep the update as-is") {
            (_: Kernel, update: StreamLoopUpdate) -> Verb<StreamLoopUpdate> in
            .next(update)
        }.seal(),
        pipeline(note: "b2: the loop-ending decision, computed ONCE (Compute.Stream.loopVerdict)") {
            (_: Kernel, update: StreamLoopUpdate) -> Verb<StreamLoopUpdate> in
            .next(update)
        }
        .pipe(Callable.Compute.Stream.loopVerdict)
        .seal(),
        note: "A ⇒ B,C — the update flows on while the ending decision is computed; joined as a flat (update, final) pair so the effect can publish the final status before the Switch aborts"
    )
    .pipe(note: "Switch: .ended+.failed → detour into endingReasonPipe (the jsonl-enrichment lookup chain, off the per-line hot path); everything else flows to the publish effect unchanged (EndingReasonRoute+Switch)",
          divertsTo: ["Circuit.Agent.endingReason"]) {
        (_: Kernel, pair: (StreamLoopUpdate, AgentResult?)) -> Verb<(StreamLoopUpdate, AgentResult?)> in
        endingReasonRouteSwitch(update: pair.0, final: pair.1)
    }
    .effect(note: "publish into ConversationState (own SessionID key only)") { kernel, pair in
        let update = pair.0
        let sessionID = update.cursor.sessionID
        switch update.signal {
        case .event(.assistant(let turn)):
            await kernel.buffer.mutate(ConversationState.self) {
                $0.appendStreamedTurn(turn, for: sessionID)
            }
        case .event(.toolResults(let updates)):
            // A tool's result arrives after its tool_use turn was published —
            // attach it back onto that turn (matched by tool_use_id) so the
            // accordion can show what the tool returned.
            await kernel.buffer.mutate(ConversationState.self) {
                $0.applyToolResults(updates, for: sessionID)
            }
        case .event(.taskNotification(let toolUseID)):
            // A live-tail optimization — the match-then-place
            // idiom `ConversationState.applyToolResults` already
            // establishes, applied to SubagentsState: the toolUseID lookup
            // is the state type's own decision, not a Circuit predicate. See
            // SubagentsState.markAllRunningDone's doc for why a miss here
            // (e.g. this parent has no detected subagents yet) is harmless.
            await kernel.buffer.mutate(SubagentsState.self) {
                $0.markDone(matchingToolUseID: toolUseID, forSession: sessionID)
            }
        case .event, .ended:
            // .initialized never arrives here — StreamInitRoute+Switch
            // detoured it into handshakePipe() before the verdict.
            break
        }
        // The run's completion signal: a final decision settles the session's
        // RunStatus *before* the Switch aborts (an .abort discards the rest
        // of the pipe, so this cannot live after it). `settle`, not a plain
        // write: a SIGTERM'd child's EOF reads as `.failed("exited …")` here,
        // but the stop saga already published `.stopped` before sending the
        // SIGTERM — the terminal invariant keeps it. An `.ended`+`.failed`
        // pair never reaches here — EndingReasonRoute+Switch already detoured
        // it into endingReasonPipe's own settle tail.
        if let final = pair.1 {
            await kernel.buffer.mutate(ConversationState.self) {
                $0.settle(final.status, for: sessionID)
            }
            // A settle-time sweep — the parent can only run a
            // subagent while it is itself alive, so its settle is the one
            // moment every still-.running subagent is PROVABLY done, closing
            // every window the task-notification taps can miss.
            await kernel.buffer.mutate(SubagentsState.self) {
                $0.markAllRunningDone(forParent: sessionID)
            }
            // release: releaseRun (kernel.dispatch(Circuit.Agent.stop),
            // fire-and-forget, idempotent) — this is one
            // of the shared loop's TWO terminal points that produce the
            // final AgentResult; the other is EndingReason.swift's own
            // endingReasonSettlePipe, for the .ended+.failed detour. Every
            // run's completion passes through exactly one of the two — the
            // Switch below only reaches .abort when `final` is non-nil,
            // same guard as this block — so release still fires exactly
            // once per run.
            await releaseRun(kernel, sessionID: sessionID)
        }
    }
    .pipe(note: "Switch: result/.eof end the run; anything else re-arms the loop (self-divert — an iteration, not a recursion). Translation only — the decision was Compute.Stream.loopVerdict's",
          divertsTo: ["Circuit.Agent.streamLoop"]) {
        (_: Kernel, pair: (StreamLoopUpdate, AgentResult?)) -> Verb<AgentResult> in
        streamVerdictSwitch(update: pair.0, final: pair.1)
    }
    .seal()
}
