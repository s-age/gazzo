import Foundation
import Testing
import Contract

// MARK: - SubagentsState.markAllRunningDone / meta(forAgentID:) (subagent 2/3)
//
// Kernel-free — these are the state type's own methods (arch-circuit's
// "multi-step in-place transitions become named mutating methods" precedent,
// `ConversationState.applyToolResult`'s doc).

private func meta(_ agentID: String, parentSessionID: SessionID = "parent") -> SubagentMeta {
    SubagentMeta(
        agentID: agentID,
        parentSessionID: parentSessionID,
        agentType: "general-purpose",
        description: "d",
        toolUseID: "toolu_\(agentID)",
        spawnDepth: 0,
        transcriptPath: "/tmp/project/\(parentSessionID)/subagents/agent-\(agentID).jsonl"
    )
}

// MARK: - meta(forAgentID:)

@Test func metaForAgentIDFindsItAcrossAnyParentsList() {
    var state = SubagentsState()
    state.addDetected([meta("a", parentSessionID: "p1"), meta("b", parentSessionID: "p2")], parentIsStreaming: true)
    #expect(state.meta(forAgentID: "b")?.parentSessionID == "p2")
}

@Test func metaForAgentIDReturnsNilForAnUnknownAgentID() {
    var state = SubagentsState()
    state.addDetected([meta("a")], parentIsStreaming: true)
    #expect(state.meta(forAgentID: "unknown") == nil)
}

// MARK: - markAllRunningDone(forParent:)

@Test func markAllRunningDoneFlipsEveryRunningSubagentOfOneParentToDone() {
    var state = SubagentsState()
    state.addDetected([meta("a", parentSessionID: "p1"), meta("b", parentSessionID: "p1")], parentIsStreaming: true)
    #expect(state.runStatus["a"] == .running)
    #expect(state.runStatus["b"] == .running)
    state.markAllRunningDone(forParent: "p1")
    #expect(state.runStatus["a"] == .done)
    #expect(state.runStatus["b"] == .done)
}

@Test func markAllRunningDoneNeverTouchesAnotherParentsSubagents() {
    var state = SubagentsState()
    state.addDetected([meta("a", parentSessionID: "p1")], parentIsStreaming: true)
    state.addDetected([meta("c", parentSessionID: "p2")], parentIsStreaming: true)
    state.markAllRunningDone(forParent: "p1")
    #expect(state.runStatus["a"] == .done)
    #expect(state.runStatus["c"] == .running) // untouched — a different parent
}

@Test func markAllRunningDoneLeavesAnAlreadyDoneSubagentAlone() {
    var state = SubagentsState()
    state.addDetected([meta("a", parentSessionID: "p1")], parentIsStreaming: false) // .done at detection
    state.markAllRunningDone(forParent: "p1")
    #expect(state.runStatus["a"] == .done)
}

@Test func markAllRunningDoneOfAParentWithNoDetectedSubagentsIsANoOp() {
    var state = SubagentsState()
    state.markAllRunningDone(forParent: "nobody-here")
    #expect(state.bySession.isEmpty)
    #expect(state.runStatus.isEmpty)
}

// MARK: - markDone(matchingToolUseID:forSession:)
//
// The live-tail's task-notification tap (`Agent/StreamLoop.swift`) calls
// this instead of open-coding the toolUseID → agentID lookup as a Circuit
// predicate (review fix 1) — the match-then-place idiom
// `ConversationState.applyToolResults` already establishes.

@Test func markDoneFlipsOnlyTheSubagentWhoseToolUseIDMatches() {
    var state = SubagentsState()
    state.addDetected([meta("a", parentSessionID: "p1"), meta("b", parentSessionID: "p1")], parentIsStreaming: true)
    state.markDone(matchingToolUseID: "toolu_b", forSession: "p1") // meta(_:)'s convention: toolUseID == "toolu_\(agentID)"
    #expect(state.runStatus["a"] == .running) // untouched
    #expect(state.runStatus["b"] == .done)
}

@Test func markDoneWithAnUnknownToolUseIDIsANoOp() {
    var state = SubagentsState()
    state.addDetected([meta("a", parentSessionID: "p1")], parentIsStreaming: true)
    state.markDone(matchingToolUseID: "toolu_unknown", forSession: "p1")
    #expect(state.runStatus["a"] == .running)
}

@Test func markDoneNeverMatchesAnotherParentsSubagentEvenWithTheSameToolUseIDNaming() {
    var state = SubagentsState()
    state.addDetected([meta("a", parentSessionID: "p1")], parentIsStreaming: true)
    state.addDetected([meta("a2", parentSessionID: "p2")], parentIsStreaming: true)
    // Matching against the WRONG parent's session id must not find p1's "a".
    state.markDone(matchingToolUseID: "toolu_a", forSession: "p2")
    #expect(state.runStatus["a"] == .running)
    #expect(state.runStatus["a2"] == .running)
}

@Test func markDoneForAParentWithNoDetectedSubagentsIsANoOp() {
    var state = SubagentsState()
    state.markDone(matchingToolUseID: "toolu_a", forSession: "nobody-here")
    #expect(state.runStatus.isEmpty)
}

// MARK: - runningSubagents(forParent:)
//
// The live-tail scan tap's read (`Sessions/ReloadConversationStages.swift`)
// filters to `.running` before ever calling `Compute.Subagent.detectCompletions`
// (review fix 2) — once every subagent of a session has settled, this must
// come back empty so the tap can skip scanning raw jsonl lines entirely.

@Test func runningSubagentsReturnsOnlyTheStillRunningOnesForThatParent() {
    var state = SubagentsState()
    state.addDetected([meta("a", parentSessionID: "p1"), meta("b", parentSessionID: "p1")], parentIsStreaming: true)
    state.markAllRunningDone(forParent: "p1") // both settle to .done
    state.addDetected([meta("c", parentSessionID: "p1")], parentIsStreaming: true) // a later, still-live one
    #expect(state.runningSubagents(forParent: "p1").map(\.agentID) == ["c"])
}

@Test func runningSubagentsIsEmptyOnceEveryDetectedSubagentOfAParentHasSettled() {
    var state = SubagentsState()
    state.addDetected([meta("a", parentSessionID: "p1"), meta("b", parentSessionID: "p1")], parentIsStreaming: true)
    state.markAllRunningDone(forParent: "p1")
    #expect(state.runningSubagents(forParent: "p1").isEmpty)
}

@Test func runningSubagentsNeverIncludesAnotherParentsSubagents() {
    var state = SubagentsState()
    state.addDetected([meta("a", parentSessionID: "p1")], parentIsStreaming: true)
    state.addDetected([meta("c", parentSessionID: "p2")], parentIsStreaming: true)
    #expect(state.runningSubagents(forParent: "p1").map(\.agentID) == ["a"])
}

@Test func runningSubagentsOfAParentWithNoDetectedSubagentsIsEmpty() {
    let state = SubagentsState()
    #expect(state.runningSubagents(forParent: "nobody-here").isEmpty)
}
