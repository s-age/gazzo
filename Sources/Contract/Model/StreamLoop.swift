import Foundation

// MARK: - Stream-loop payloads
//
// The divert loop's flowing values (`Circuit/Agent/StreamLoop.swift`). They
// live in Contract — not Circuit — because `Compute.Stream.loopVerdict`'s
// signature takes them: shared vocabulary, like every other cross-ring type.

/// After the read stage: the raw chunk plus the loop's cursor.
package struct StreamLoopRead: Sendable, Equatable {
    package let cursor: StreamCursor
    package let chunk: StreamChunk

    package init(cursor: StreamCursor, chunk: StreamChunk) {
        self.cursor = cursor
        self.chunk = chunk
    }
}

/// What one loop iteration observed: a decoded event, or end-of-stream.
package enum StreamLoopSignal: Sendable, Equatable {
    case event(StreamEvent)
    /// End-of-stream: the child's exit code plus its captured stderr tail
    /// (`StreamChunk.eof`'s raw diagnostics, carried through so the ending
    /// verdict can compose a failure reason).
    case ended(exitCode: Int32, stderr: String?)
}

/// After the decode stage: the signal plus the loop's cursor.
package struct StreamLoopUpdate: Sendable, Equatable {
    package let cursor: StreamCursor
    package let signal: StreamLoopSignal

    package init(cursor: StreamCursor, signal: StreamLoopSignal) {
        self.cursor = cursor
        self.signal = signal
    }
}

/// The init-handshake detour's flowing value: the loop's cursor plus the
/// decoded `system/init` handshake. `StreamInitRoute+Switch` diverts the
/// loop's one init line into `handshakePipe()` with this — the detour
/// publishes the MCP-server warning, reconciles a drifted session id, and
/// re-diverts back into the loop (the cursor is what survives the round
/// trip). Emitted at most once per spawned child, so none of the detour's
/// stages sit on the per-line hot path.
package struct StreamHandshake: Sendable, Equatable {
    package let cursor: StreamCursor
    package let handshake: StreamInit

    package init(cursor: StreamCursor, handshake: StreamInit) {
        self.cursor = cursor
        self.handshake = handshake
    }
}

/// The reconcile fork's flat fan-in: the untouched handshake (b1) paired with
/// whatever `reconciliationLookupPipe` resolved (b2), if anything. `fork`
/// already collects both branches into one value — this just names the two
/// positions so `HandshakeReconciliation+Switch` reads fields, not `.0`/`.1`
/// (or worse, an unnamed nested pair).
package struct HandshakeReconcileGather: Sendable, Equatable {
    package let shake: StreamHandshake
    package let reconciled: SessionMeta?

    package init(shake: StreamHandshake, reconciled: SessionMeta?) {
        self.shake = shake
        self.reconciled = reconciled
    }
}

// After the verdict fork (`fork(keep-update, loopVerdict)`) the loop flows a
// flat `(StreamLoopUpdate, AgentResult?)` pair — the decision, computed
// **once**, joins alongside the update so the effect stage can publish the
// final status *before* the Switch aborts (an `.abort` discards the rest of
// the pipe), and the Switch then only translates the same decision onto a
// verb. Just two positions, so a flat tuple carries them — no named Gather
// type, no bespoke step type.

/// The loop's final value — what the Switch `.abort`s with. Purely
/// informational (`kernel.run` discards it; the UI's completion signal is the
/// `RunStatus` the effect stage already published), but it types the pipe's
/// `Output` honestly.
package struct AgentResult: Sendable, Equatable {
    package let sessionID: SessionID
    package let status: RunStatus

    package init(sessionID: SessionID, status: RunStatus) {
        self.sessionID = sessionID
        self.status = status
    }
}

// MARK: - Ending-reason lookup (Circuit/Agent/EndingReason.swift)
//
// `EndingReasonRoute+Switch` detours an `.ended`+`.failed(reason)` verdict off
// the main loop into `endingReasonPipe()` — the visible replacement for the
// old private `enrichedEndingStatus` fold. Every stage of that chain carries
// `final`/`verdictReason` forward, unchanged, so the settle tail always has
// the original verdict to fall back to (best-effort enrichment, never a hard
// dependency) no matter which lookup misses first. One carrier per stage
// boundary — carrying is Return-type design here, not a closure substitute.

/// The detour's entry: the terminal verdict plus its own reason, before any
/// lookup has run.
package struct EndingReasonLookup: Sendable, Equatable {
    package let final: AgentResult
    package let verdictReason: String?

    package init(final: AgentResult, verdictReason: String?) {
        self.final = final
        self.verdictReason = verdictReason
    }
}

/// After `Infrastructure.Sessions.resolve` hits: the managed record, plus
/// everything the lookup so far still carries.
package struct EndingReasonMeta: Sendable, Equatable {
    package let final: AgentResult
    package let verdictReason: String?
    package let meta: SessionMeta

    package init(final: AgentResult, verdictReason: String?, meta: SessionMeta) {
        self.final = final
        self.verdictReason = verdictReason
        self.meta = meta
    }
}

/// After `Infrastructure.History.resolveRef` hits: the native jsonl's file ref.
package struct EndingReasonRef: Sendable, Equatable {
    package let final: AgentResult
    package let verdictReason: String?
    package let ref: SessionFileRef

    package init(final: AgentResult, verdictReason: String?, ref: SessionFileRef) {
        self.final = final
        self.verdictReason = verdictReason
        self.ref = ref
    }
}

/// After `Infrastructure.History.read` hits: the session's raw jsonl lines.
package struct EndingReasonRaw: Sendable, Equatable {
    package let final: AgentResult
    package let verdictReason: String?
    package let raw: SessionRaw

    package init(final: AgentResult, verdictReason: String?, raw: SessionRaw) {
        self.final = final
        self.verdictReason = verdictReason
        self.raw = raw
    }
}

/// The chain's landing value at `endingReasonSettlePipe()`: every miss along
/// the way — and the one always-diverting stage's own hit — arrives here.
/// `apiReason == nil` covers both "a lookup upstream missed" and "the jsonl
/// simply recorded no API error" — the settle tail treats them identically
/// (keep `final.status` untouched).
package struct EndingReasonOutcome: Sendable, Equatable {
    package let final: AgentResult
    package let verdictReason: String?
    package let apiReason: String?

    package init(final: AgentResult, verdictReason: String?, apiReason: String?) {
        self.final = final
        self.verdictReason = verdictReason
        self.apiReason = apiReason
    }
}
