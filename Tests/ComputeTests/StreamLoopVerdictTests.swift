import Foundation
import Testing
import Contract
import Compute

// MARK: - Compute.Stream.loopVerdict — the pure loop-ending decision
//
// Moved from Tests/WiringTests/StreamVerdictTests.swift when the decision
// migrated from Circuit to Compute ("Compute decides, Circuit translates").
// The divert *mechanics* (splice, O(1) iteration) are framework behavior with
// tests in ../swift-kernelee/Tests/KernelTests — not re-tested here. What IS
// gazzo's to guarantee is the verdict rule: which signals end the loop, with
// which final status, and which failure *reason* (error result text / exit
// code + stderr tail).

private let compute = StreamCompute()

private let cursor = StreamCursor(handle: StreamHandle(), sessionID: "session-under-test")

private func update(_ signal: StreamLoopSignal, sawEvent: Bool = false) -> StreamLoopUpdate {
    StreamLoopUpdate(
        cursor: StreamCursor(handle: cursor.handle, sessionID: cursor.sessionID, sawEvent: sawEvent),
        signal: signal
    )
}

@Test func aSuccessResultEndsTheLoopDoneCarryingItsUsage() {
    let usage = TurnUsage(inputTokens: 18, outputTokens: 178)
    let final = compute.loopVerdict(update(.event(.result(StreamResult(isError: false, usage: usage))), sawEvent: true))
    #expect(final == AgentResult(sessionID: "session-under-test", status: .done(usage)))
}

@Test func anErrorResultEndsTheLoopFailedCarryingTheCLIsOwnText() {
    let final = compute.loopVerdict(update(
        .event(.result(StreamResult(isError: true, text: "No conversation found with session ID: x"))),
        sawEvent: true
    ))
    #expect(final?.status == .failed(reason: "No conversation found with session ID: x"))
}

@Test func anErrorResultWithoutTextStillFailsJustWithoutAReason() {
    let final = compute.loopVerdict(update(.event(.result(StreamResult(isError: true))), sawEvent: true))
    #expect(final?.status == .failed(reason: nil))
}

@Test func aCleanEOFAfterEventsEndsTheLoopDoneWithoutUsage() {
    let final = compute.loopVerdict(update(.ended(exitCode: 0, stderr: nil), sawEvent: true))
    #expect(final == AgentResult(sessionID: "session-under-test", status: .done(nil)))
}

@Test func aCleanEOFBeforeAnyEventIsAFailureNotADone() {
    // A spawn that never became a stream (CLI error with exit 0) must not
    // masquerade as .done — the reason carries whatever stderr said.
    let final = compute.loopVerdict(update(.ended(exitCode: 0, stderr: "something went sideways")))
    #expect(final?.status == .failed(
        reason: "claude exited before streaming any event: something went sideways"
    ))
}

@Test func aNonzeroExitEndsTheLoopFailedCarryingTheStderrTail() {
    let final = compute.loopVerdict(update(
        .ended(exitCode: 127, stderr: "env: claude: No such file or directory")
    ))
    #expect(final?.status == .failed(
        reason: "claude exited with code 127: env: claude: No such file or directory"
    ))
}

@Test func aNonzeroExitWithoutStderrStillNamesTheExitCode() {
    let final = compute.loopVerdict(update(.ended(exitCode: 143, stderr: nil), sawEvent: true))
    #expect(final?.status == .failed(reason: "claude exited with code 143"))
}

@Test func ordinaryEventsKeepTheLoopReading() {
    #expect(compute.loopVerdict(update(.event(.initialized(StreamInit(claudeSessionID: "x"))))) == nil)
    #expect(compute.loopVerdict(update(.event(.assistant(Turn(role: .assistant, text: "hi"))))) == nil)
    #expect(compute.loopVerdict(update(.event(.toolResults([
        ToolResultUpdate(toolUseID: "toolu_x", result: ToolResultSummary(text: "ok")),
    ])))) == nil)
    #expect(compute.loopVerdict(update(.event(.unknown))) == nil)
}

// MARK: - enrichedFailureReason — the API-error headline composition

@Test func anAPIErrorHeadlinesAndTheVerdictReasonFollows() {
    #expect(compute.enrichedFailureReason(
        EnrichedReasonComputePayload(apiReason: "prompt is too long", verdictReason: "claude exited with code 1")
    ) == "prompt is too long — claude exited with code 1")
}

@Test func aReasonlessVerdictLeavesTheAPIErrorStandingAlone() {
    #expect(compute.enrichedFailureReason(
        EnrichedReasonComputePayload(apiReason: "prompt is too long", verdictReason: nil)
    ) == "prompt is too long")
}
