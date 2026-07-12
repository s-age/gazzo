import Foundation
import Testing
import Kernel
import Contract
import Circuit

// MARK: - Circuit Switch parts — pure verb translation, kernel-free
//
// Every `<Decision>+Switch.swift` part is a pure function ("riding on the
// cursor" — arch-circuit-switch.md): the decision data arrives as flat
// arguments (a bare value, a named struct, or a tuple) fetched by the
// preceding stage (often a direct `kernel.buffer.read`), and the Switch only
// translates it onto verbs. That makes them testable with NO kernel at all —
// construct the arguments, match the verb. What is asserted here is exactly
// the translation (which verb, carrying what); the decisions themselves are
// Compute's and are tested in Tests/ComputeTests.

private let statDate = Date(timeIntervalSince1970: 1_750_000_000)

private func fileRef(_ id: SessionID = "s") -> SessionFileRef {
    SessionFileRef(id: id, path: "/dev/null", modifiedAt: statDate)
}

private func indexedRef(_ id: SessionID = "s") -> IndexedHistoryRef {
    IndexedHistoryRef(ref: fileRef(id), stamp: IndexStamp(size: 1, modifiedAt: statDate))
}

// MARK: - SpySessionResolution+Switch (select/import shared)

@Test func spySessionResolutionFlowsAResolvedRefOn() throws {
    let verb = spySessionResolutionSwitch(id: "s", ref: fileRef("s"))
    guard case .next(let ref) = verb else {
        Issue.record("expected .next, got \(verb)")
        return
    }
    #expect(ref.id == "s")
}

@Test func spySessionResolutionFailsAGoneSessionWithItsID() throws {
    let verb = spySessionResolutionSwitch(id: "gone", ref: nil)
    guard case .fail(let error) = verb else {
        Issue.record("expected .fail, got \(verb)")
        return
    }
    #expect(error as? SessionNotFoundError == SessionNotFoundError(id: "gone"))
}

// MARK: - HydrationPreflight+Switch

@Test func hydrationPreflightFlowsAFoundRefOn() throws {
    let verb = hydrationPreflightSwitch(fileRef("s"))
    guard case .next(let ref) = verb else {
        Issue.record("expected .next, got \(verb)")
        return
    }
    #expect(ref.id == "s")
}

@Test func hydrationPreflightAbortsSilentlyWhenTheFileIsGone() throws {
    // A browse gesture: gone file → skipped digest, never a .fail/banner.
    let verb = hydrationPreflightSwitch(nil)
    guard case .abort(let result) = verb else {
        Issue.record("expected .abort, got \(verb)")
        return
    }
    #expect(result as? ConversationDigest == ConversationDigest.skipped())
}

// MARK: - StreamingOwnership+Switch

@Test func streamingOwnershipAbortsWhileTheLiveLoopOwnsTheKey() throws {
    let verb = streamingOwnershipSwitch(id: "s", status: .streaming)
    guard case .abort(let result) = verb else {
        Issue.record("expected .abort, got \(verb)")
        return
    }
    #expect(result as? ConversationDigest == ConversationDigest.skipped())
}

@Test func streamingOwnershipFlowsSettledAndUnknownSessionsOnAsARef() throws {
    for status in [RunStatus.done(nil), nil] {
        let verb = streamingOwnershipSwitch(id: "s", status: status)
        guard case .next(let ref) = verb else {
            Issue.record("expected .next, got \(verb)")
            return
        }
        #expect(ref == .id("s"))
    }
}

// MARK: - HydrationVerdict+Switch

@Test func hydrationVerdictTrueFlowsTheRefOn() throws {
    let verb = hydrationVerdictSwitch(ref: fileRef("s"), verdict: true)
    guard case .next(let ref) = verb else {
        Issue.record("expected .next, got \(verb)")
        return
    }
    #expect(ref.id == "s")
}

@Test func hydrationVerdictFalseAbortsWithASkippedDigest() throws {
    let verb = hydrationVerdictSwitch(ref: fileRef("s"), verdict: false)
    guard case .abort(let result) = verb else {
        Issue.record("expected .abort, got \(verb)")
        return
    }
    #expect(result as? ConversationDigest == ConversationDigest.skipped())
}

// MARK: - OlderPage+Switch

@Test func olderPageFlowsAResolvedPageOn() throws {
    let page = OlderTurnsPage(sessionID: "s", indexed: indexedRef("s"), slices: [TurnSlice(lines: [])])
    let verb = olderPageSwitch(id: "s", page: page)
    guard case .next(let flowed) = verb else {
        Issue.record("expected .next, got \(verb)")
        return
    }
    #expect(flowed == page)
}

@Test func olderPageNilAbortsWithAnEmptySessionKeyedParse() throws {
    let verb = olderPageSwitch(id: "s", page: nil)
    guard case .abort(let result) = verb else {
        Issue.record("expected .abort, got \(verb)")
        return
    }
    #expect(result as? OlderTurnsParsed == OlderTurnsParsed(sessionID: "s", consumedSlices: 0, turns: []))
}

// MARK: - ToolDetailRequest+Switch

@Test func toolDetailRequestFlowsAResolvedRequestOn() throws {
    let request = ToolDetailRequest(
        sessionID: "s", toolUseID: "toolu_x", indexed: indexedRef("s"),
        ref: ToolPayloadRef(bodyLine: ByteRange(offset: 0, length: 1))
    )
    let payload = LoadToolDetailPayload(id: "s", toolUseID: "toolu_x")
    let verb = toolDetailRequestSwitch(payload, request)
    guard case .next(let flowed) = verb else {
        Issue.record("expected .next, got \(verb)")
        return
    }
    #expect(flowed == request)
}

@Test func toolDetailRequestNilAbortsWithAnEmptyDecodeKeyedToTheRequest() throws {
    let payload = LoadToolDetailPayload(id: "s", toolUseID: "toolu_x")
    let verb = toolDetailRequestSwitch(payload, nil)
    guard case .abort(let result) = verb else {
        Issue.record("expected .abort, got \(verb)")
        return
    }
    #expect(result as? ToolDetailDecoded == ToolDetailDecoded(
        sessionID: "s", update: ToolDetailUpdate(toolUseID: "toolu_x")
    ))
}

// MARK: - DeleteVerdict+Switch

@Test func deleteVerdictTrueFlowsTheIDOn() throws {
    let verb = deleteVerdictSwitch(id: "s", verdict: true)
    guard case .next(let id) = verb else {
        Issue.record("expected .next, got \(verb)")
        return
    }
    #expect(id == "s")
}

@Test func deleteVerdictFalseFailsWithTheStreamingError() throws {
    let verb = deleteVerdictSwitch(id: "s", verdict: false)
    guard case .fail(let error) = verb else {
        Issue.record("expected .fail, got \(verb)")
        return
    }
    #expect(error as? SessionStreamingCannotDeleteError == SessionStreamingCannotDeleteError(id: "s"))
}

// MARK: - ActiveRunGate+Switch

@Test func activeRunGateFlowsTheHandleAndIDOnAsAStreamCursor() throws {
    let handle = StreamHandle()
    let verb = activeRunGateSwitch(id: "s", handle: handle)
    guard case .next(let cursor) = verb else {
        Issue.record("expected .next, got \(verb)")
        return
    }
    #expect(cursor == StreamCursor(handle: handle, sessionID: "s"))
}

@Test func activeRunGateAbortsAStaleStopSilentlyWithTheID() throws {
    let verb = activeRunGateSwitch(id: "s", handle: nil)
    guard case .abort(let result) = verb else {
        Issue.record("expected .abort, got \(verb)")
        return
    }
    #expect(result as? SessionID == "s")
}

// MARK: - StreamVerdict+Switch (flat (update, final) — the fork(keep-update, loopVerdict) join)

private func loopUpdate(_ id: SessionID) -> StreamLoopUpdate {
    StreamLoopUpdate(
        cursor: StreamCursor(handle: StreamHandle(), sessionID: id),
        signal: .ended(exitCode: 0, stderr: nil)
    )
}

@Test func streamVerdictAbortsWithTheFinalDecisionVerbatim() throws {
    let final = AgentResult(sessionID: "s", status: .done(nil))
    let verb = streamVerdictSwitch(update: loopUpdate("s"), final: final)
    guard case .abort(let result) = verb else {
        Issue.record("expected .abort, got \(verb)")
        return
    }
    #expect(result as? AgentResult == final)
}

@Test func streamVerdictRearmsTheLoopOnANilDecision() throws {
    let verb = streamVerdictSwitch(update: loopUpdate("s"), final: nil)
    guard case .divert = verb else {
        Issue.record("expected .divert (the self-divert re-arm), got \(verb)")
        return
    }
}

// MARK: - EndingReasonRoute+Switch (the jsonl-enrichment detour)

@Test func endingReasonRouteDetoursAnEndedFailureIntoTheLookupChain() throws {
    let update = loopUpdate("s")
    let final = AgentResult(sessionID: "s", status: .failed(reason: "exited with code 1"))
    let verb = endingReasonRouteSwitch(update: update, final: final)
    guard case .divert = verb else {
        Issue.record("expected .divert (the jsonl-enrichment detour), got \(verb)")
        return
    }
}

@Test func endingReasonRouteFlowsEveryOtherPairOnVerbatim() throws {
    let cursor = StreamCursor(handle: StreamHandle(), sessionID: "s")
    let doneUpdate = StreamLoopUpdate(cursor: cursor, signal: .ended(exitCode: 0, stderr: nil))
    let cases: [(StreamLoopUpdate, AgentResult?)] = [
        // .ended, but the decision succeeded — not a failure to enrich.
        (doneUpdate, AgentResult(sessionID: "s", status: .done(nil))),
        // .ended and .failed, but no decision yet (still mid-loop).
        (doneUpdate, nil),
        // A non-ended signal, even with a (hypothetical) failed final.
        (
            StreamLoopUpdate(cursor: cursor, signal: .event(.unknown)),
            AgentResult(sessionID: "s", status: .failed(reason: "x"))
        ),
    ]
    for (update, final) in cases {
        let verb = endingReasonRouteSwitch(update: update, final: final)
        guard case .next(let flowed) = verb else {
            Issue.record("expected .next, got \(verb)")
            return
        }
        #expect(flowed.0 == update)
        #expect(flowed.1 == final)
    }
}

// MARK: - StreamInitRoute+Switch (the init-handshake detour)

@Test func streamInitRouteDetoursTheInitHandshakeIntoThePipe() throws {
    let update = StreamLoopUpdate(
        cursor: StreamCursor(handle: StreamHandle(), sessionID: "minted"),
        signal: .event(.initialized(StreamInit(claudeSessionID: "minted")))
    )
    let verb = streamInitRouteSwitch(update)
    guard case .divert = verb else {
        Issue.record("expected .divert (the handshake detour), got \(verb)")
        return
    }
}

@Test func streamInitRouteFlowsEveryOtherSignalOnVerbatim() throws {
    let cursor = StreamCursor(handle: StreamHandle(), sessionID: "s")
    for signal in [
        StreamLoopSignal.event(.unknown),
        StreamLoopSignal.ended(exitCode: 0, stderr: nil),
    ] {
        let update = StreamLoopUpdate(cursor: cursor, signal: signal)
        let verb = streamInitRouteSwitch(update)
        guard case .next(let flowed) = verb else {
            Issue.record("expected .next, got \(verb)")
            return
        }
        #expect(flowed == update)
    }
}

// MARK: - HandshakeDrift+Switch

@Test func handshakeDriftSendsThePinnedPathStraightBackToTheLoop() throws {
    // reported == minted: the normal path — no listManaged read, no reconcile.
    let shake = StreamHandshake(
        cursor: StreamCursor(handle: StreamHandle(), sessionID: "minted"),
        handshake: StreamInit(claudeSessionID: "minted")
    )
    let verb = handshakeDriftSwitch(shake)
    guard case .divert = verb else {
        Issue.record("expected .divert (back to the loop), got \(verb)")
        return
    }
}

@Test func handshakeDriftFlowsADriftedHandshakeOnToTheReconcileStages() throws {
    let shake = StreamHandshake(
        cursor: StreamCursor(handle: StreamHandle(), sessionID: "minted"),
        handshake: StreamInit(claudeSessionID: "real")
    )
    let verb = handshakeDriftSwitch(shake)
    guard case .next(let flowed) = verb else {
        Issue.record("expected .next, got \(verb)")
        return
    }
    #expect(flowed == shake)
}

// MARK: - HandshakeReconciliation+Switch

private func driftedGather(reconciled: SessionMeta?) -> HandshakeReconcileGather {
    let shake = StreamHandshake(
        cursor: StreamCursor(handle: StreamHandle(), sessionID: "minted"),
        handshake: StreamInit(claudeSessionID: "real")
    )
    return HandshakeReconcileGather(shake: shake, reconciled: reconciled)
}

@Test func handshakeReconciliationFlowsTheCursorAndRebuiltRecordOn() throws {
    let rebuilt = SessionMeta(id: "real", cwd: "/tmp")
    let verb = handshakeReconciliationSwitch(driftedGather(reconciled: rebuilt))
    guard case .next(let flowed) = verb else {
        Issue.record("expected .next, got \(verb)")
        return
    }
    #expect(flowed.cursor.sessionID == "minted")
    #expect(flowed.reconciled == rebuilt)
}

@Test func handshakeReconciliationReturnsToTheLoopWhenNoRecordWasRebuilt() throws {
    let verb = handshakeReconciliationSwitch(driftedGather(reconciled: nil))
    guard case .divert = verb else {
        Issue.record("expected .divert (back to the loop, nothing to fix), got \(verb)")
        return
    }
}
