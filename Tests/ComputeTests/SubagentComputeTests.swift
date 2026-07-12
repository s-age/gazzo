import Foundation
import Testing
import Contract
import Compute

// MARK: - Fixtures
//
// `subagent-meta.json` — a captured `agent-<id>.meta.json` shape (Claude Code
// v2.1.201, 2026-07-05): `{agentType, description, toolUseId, spawnDepth}`.

private func metaData() throws -> Data {
    let url = try #require(
        Bundle.module.url(forResource: "subagent-meta", withExtension: "json", subdirectory: "Fixtures"),
        "missing fixture subagent-meta.json"
    )
    return try Data(contentsOf: url)
}

private let statDate = Date(timeIntervalSince1970: 1_750_000_000)

private func ref(_ agentID: String, modifiedAt: Date = statDate) -> SubagentFileRef {
    SubagentFileRef(agentID: agentID, metaPath: "/tmp/project/session/subagents/agent-\(agentID).meta.json", modifiedAt: modifiedAt)
}

private func meta(_ agentID: String, parentSessionID: SessionID = "parent-session") -> SubagentMeta {
    SubagentMeta(
        agentID: agentID,
        parentSessionID: parentSessionID,
        agentType: "general-purpose",
        description: "d",
        toolUseID: "toolu_\(agentID)",
        spawnDepth: 0,
        transcriptPath: "/tmp/project/session/subagents/agent-\(agentID).jsonl"
    )
}

// MARK: - decodeMeta

@Test func decodeMetaParsesEveryFieldFromTheFixture() throws {
    let decoded = SubagentCompute().decodeMeta(DecodeSubagentMetaPayload(
        ref: ref("agent-1"), data: try metaData(), parentSessionID: "parent-session"
    ))
    let meta = try #require(decoded)
    #expect(meta.agentID == "agent-1")
    #expect(meta.parentSessionID == "parent-session")
    #expect(meta.agentType == "general-purpose")
    #expect(meta.description == "Investigate the flaky test")
    #expect(meta.toolUseID == "toolu_01ABCDEF0123456789")
    #expect(meta.spawnDepth == 0)
}

@Test func decodeMetaDerivesTheTranscriptPathFromTheMetaPathNeverTheJSONContent() throws {
    let decoded = try #require(SubagentCompute().decodeMeta(DecodeSubagentMetaPayload(
        ref: ref("abc123"), data: try metaData(), parentSessionID: "parent-session"
    )))
    #expect(decoded.transcriptPath == "/tmp/project/session/subagents/agent-abc123.jsonl")
}

@Test func decodeMetaDefaultsSpawnDepthToZeroWhenAbsent() {
    let data = Data(#"{"agentType":"general-purpose","description":"d","toolUseId":"t"}"#.utf8)
    let decoded = SubagentCompute().decodeMeta(DecodeSubagentMetaPayload(
        ref: ref("agent-1"), data: data, parentSessionID: "parent-session"
    ))
    #expect(decoded?.spawnDepth == 0)
}

@Test func decodeMetaOfMalformedJSONReturnsNilRatherThanThrowing() {
    let data = Data("not json".utf8)
    let decoded = SubagentCompute().decodeMeta(DecodeSubagentMetaPayload(
        ref: ref("agent-1"), data: data, parentSessionID: "parent-session"
    ))
    #expect(decoded == nil)
}

@Test func decodeMetaOfJSONMissingARequiredFieldReturnsNil() {
    let data = Data(#"{"agentType":"general-purpose","spawnDepth":1}"#.utf8) // no description/toolUseId
    let decoded = SubagentCompute().decodeMeta(DecodeSubagentMetaPayload(
        ref: ref("agent-1"), data: data, parentSessionID: "parent-session"
    ))
    #expect(decoded == nil)
}

// MARK: - diffSubagents

@Test func diffSubagentsExcludesEntriesAlreadyKnownByAgentID() {
    let known = [meta("a")]
    let entries = [ref("a"), ref("b")]
    let diffed = SubagentCompute().diffSubagents(DiffSubagentsPayload(known: known, entries: entries))
    #expect(diffed.map(\.agentID) == ["b"])
}

@Test func diffSubagentsWithNoKnownEntriesReturnsEverythingListed() {
    let entries = [ref("a"), ref("b")]
    let diffed = SubagentCompute().diffSubagents(DiffSubagentsPayload(known: [], entries: entries))
    #expect(Set(diffed.map(\.agentID)) == Set(["a", "b"]))
}

@Test func diffSubagentsSortsByModifiedAtAscendingThenAgentIDOnTies() {
    let older = ref("z", modifiedAt: statDate)
    let newer = ref("a", modifiedAt: statDate.addingTimeInterval(10))
    let tieA = ref("b", modifiedAt: statDate.addingTimeInterval(5))
    let tieB = ref("a-tie", modifiedAt: statDate.addingTimeInterval(5))
    let diffed = SubagentCompute().diffSubagents(DiffSubagentsPayload(
        known: [], entries: [newer, tieA, older, tieB]
    ))
    // statDate (z) first, then the two 5s-tiebreak entries alphabetically, then the +10s entry last.
    #expect(diffed.map(\.agentID) == ["z", "a-tie", "b", "a"])
}

@Test func diffSubagentsWithNothingNewReturnsEmpty() {
    let known = [meta("a"), meta("b")]
    let entries = [ref("a"), ref("b")]
    let diffed = SubagentCompute().diffSubagents(DiffSubagentsPayload(known: known, entries: entries))
    #expect(diffed.isEmpty)
}

// MARK: - detectCompletions (subagent 2/3's live-tail optimization)
//
// `meta(_:)` builds `toolUseID: "toolu_\(agentID)"` (see the fixture helper
// above) — the task-notification lines below reuse that convention directly.

private func taskNotificationLine(toolUseID: String) -> String {
    #"{"type":"user","message":{"content":"<task-notification>\n<tool-use-id>\#(toolUseID)</tool-use-id>\n</task-notification>"},"origin":{"kind":"task-notification"}}"#
}

@Test func detectCompletionsMatchesATaskNotificationsToolUseIDAgainstAKnownSubagent() {
    let matched = SubagentCompute().detectCompletions(DetectSubagentCompletionsPayload(
        lines: [taskNotificationLine(toolUseID: "toolu_a")],
        subagents: [meta("a")]
    ))
    #expect(matched == ["a"])
}

@Test func detectCompletionsIgnoresATaskNotificationForAnUnknownToolUseID() {
    let matched = SubagentCompute().detectCompletions(DetectSubagentCompletionsPayload(
        lines: [taskNotificationLine(toolUseID: "toolu_other")],
        subagents: [meta("a")]
    ))
    #expect(matched.isEmpty)
}

@Test func detectCompletionsIgnoresAToolResultLineEvenWithAMatchingToolUseID() {
    // tool_result echoes are a block-array `message.content`, not the
    // task-notification's plain string — never a match.
    let line = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_a","content":"ok"}]}}"#
    let matched = SubagentCompute().detectCompletions(DetectSubagentCompletionsPayload(
        lines: [line], subagents: [meta("a")]
    ))
    #expect(matched.isEmpty)
}

@Test func detectCompletionsIgnoresALineMissingTheTaskNotificationOrigin() {
    let line = #"{"type":"user","message":{"content":"<task-notification>\n<tool-use-id>toolu_a</tool-use-id>\n</task-notification>"}}"#
    let matched = SubagentCompute().detectCompletions(DetectSubagentCompletionsPayload(
        lines: [line], subagents: [meta("a")]
    ))
    #expect(matched.isEmpty)
}

@Test func detectCompletionsToleratesMalformedLinesNeverThrowing() {
    let matched = SubagentCompute().detectCompletions(DetectSubagentCompletionsPayload(
        lines: ["not json at all {"], subagents: [meta("a")]
    ))
    #expect(matched.isEmpty)
}

@Test func detectCompletionsWithNoKnownSubagentsReturnsEmpty() {
    let matched = SubagentCompute().detectCompletions(DetectSubagentCompletionsPayload(
        lines: [taskNotificationLine(toolUseID: "toolu_a")], subagents: []
    ))
    #expect(matched.isEmpty)
}

@Test func detectCompletionsMatchesSeveralLinesAgainstDifferentSubagents() {
    let matched = SubagentCompute().detectCompletions(DetectSubagentCompletionsPayload(
        lines: [taskNotificationLine(toolUseID: "toolu_a"), taskNotificationLine(toolUseID: "toolu_b")],
        subagents: [meta("a"), meta("b")]
    ))
    #expect(Set(matched) == Set(["a", "b"]))
}
