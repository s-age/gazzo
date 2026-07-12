import Foundation
import Testing
import Contract
import Compute

// MARK: - Fixtures
//
// Synthetic `~/.claude/projects`-shaped session files under `Fixtures/`
// (data resources, never compiled):
// - `e2f8a914-…` — a 7-line session: one user prompt (string content), one
//   assistant text reply, plus non-conversation lines (queue-operation,
//   attachment, last-prompt).
// - `4d9c7b21-…` — a session with a thinking-only assistant
//   record, tool_use blocks (Glob), tool_result user lines, and token usage.
// When Claude Code's format drifts, updating these fixtures IS the regression test.

private let plainFixture = "e2f8a914-6b3c-4a71-9d05-1c8e4f2b7a30"
private let toolUseFixture = "4d9c7b21-8e56-4f13-a294-6b7d1f0c9e82"

/// A fixed stat date: `summarize` must take `modifiedAt` from the ref (stat),
/// never from the lines.
private let statDate = Date(timeIntervalSince1970: 1_750_000_000)

private func fixtureRaw(_ name: String) throws -> SessionRaw {
    let url = try #require(
        Bundle.module.url(forResource: name, withExtension: "jsonl", subdirectory: "Fixtures"),
        "missing fixture \(name).jsonl"
    )
    let lines = try String(contentsOf: url, encoding: .utf8)
        .split(separator: "\n", omittingEmptySubsequences: true)
        .map(String.init)
    return SessionRaw(ref: SessionFileRef(id: name, path: url.path, modifiedAt: statDate), lines: lines)
}

private func syntheticRaw(_ lines: [String]) -> SessionRaw {
    SessionRaw(
        ref: SessionFileRef(id: "synthetic", path: "/dev/null", modifiedAt: statDate),
        lines: lines
    )
}

// MARK: - summarize

@Test func summarizeTakesIdentityFromTheRefAndContentFromTheLines() throws {
    let summary = HistoryCompute().summarize(try fixtureRaw(plainFixture))
    #expect(summary.id == plainFixture)
    #expect(summary.modifiedAt == statDate)
    #expect(summary.cwd == "/Users/s-age/gitrepos/demo-app")
    #expect(summary.turnCount == 2)
    #expect(summary.firstPrompt?.hasPrefix("Promote all entries in /Users/s-age/gitrepos/demo-app/knowledge") == true)
}

@Test func summarizeCountsTurnsInAToolUseHeavySession() throws {
    let summary = HistoryCompute().summarize(try fixtureRaw(toolUseFixture))
    #expect(summary.cwd == "/Users/s-age/gitrepos/sample-project")
    #expect(summary.turnCount == 5) // incl. the thinking-only assistant record
    #expect(summary.firstPrompt?.hasPrefix("Promote all entries in /Users/s-age/gitrepos/sample-project/knowledge") == true)
}

@Test func summarizeOfAnEmptySessionIsEmptyNotAFailure() {
    let summary = HistoryCompute().summarize(syntheticRaw([]))
    #expect(summary.turnCount == 0)
    #expect(summary.firstPrompt == nil)
    #expect(summary.cwd.isEmpty)
}

// MARK: - parseConversation

@Test func parseConversationYieldsUserAndAssistantTextTurnsWithTimestamps() throws {
    let turns = HistoryCompute().parseConversation(try fixtureRaw(plainFixture))
    #expect(turns.map(\.role) == [.user, .assistant])
    #expect(turns[0].text.hasPrefix("Promote all entries"))
    #expect(!turns[1].text.isEmpty)
    #expect(turns.allSatisfy { $0.timestamp != nil })
}

@Test func parseConversationCarriesEachRecordsMessageUUID() throws {
    // The jsonl record's `uuid` is the rewind (fork) anchor — every parsed
    // turn must carry its own, and they are the records', not minted ones.
    let turns = HistoryCompute().parseConversation(try fixtureRaw(plainFixture))
    #expect(turns.map(\.sourceUUID) == [
        "f71ea791-518a-4133-9977-492c7210b3b9",
        "7095dd32-3db8-4887-8839-ab7af99c8b1d",
    ])
}

@Test func parseConversationSummarizesToolUsesAndUsage() throws {
    let turns = HistoryCompute().parseConversation(try fixtureRaw(toolUseFixture))
    #expect(turns.map(\.role) == [.user, .assistant, .assistant, .assistant, .user])
    let toolNames = turns.flatMap(\.toolUses).map(\.name)
    #expect(toolNames.contains("Glob"))
    #expect(turns.contains { ($0.usage?.outputTokens ?? 0) > 0 })
    // Cache tokens ride along — the composer gauge's context reading is the
    // cached prompt, not the tiny fresh `input_tokens`.
    #expect(turns.contains { ($0.usage?.cacheReadTokens ?? 0) > 0 })
    #expect(turns.contains { ($0.usage?.contextTokens ?? 0) > ($0.usage?.inputTokens ?? 0) })
    // The serving model rides on the usage — it picks the gauge's
    // context-window denominator (200k vs 1M).
    #expect(turns.contains { $0.usage?.model == "claude-sonnet-4-6" })
    // One API call fans out into one record per content block (thinking,
    // tool_use, tool_use), all sharing the API message id — what the gauge
    // dedupes API-call counts by.
    let assistantIDs = turns.filter { $0.role == .assistant }.map(\.messageID)
    #expect(assistantIDs == Array(repeating: "msg_01BwkGAsP1CvvTXJWbR4abHM", count: 3))
    // tool_result blocks are the *input* side of the next assistant turn — the
    // preview never renders them as text.
    #expect(!turns.contains { $0.text.contains("tool_use_id") })
}

@Test func parseConversationCapturesThinkingBlocksAsTheirOwnTurn() throws {
    // The fixture's first assistant record is thinking-only: it must parse
    // to a turn carrying the thought (signature dropped) — hidden by default
    // in the UI, revealed by the Hide Thoughts toggle.
    let turns = HistoryCompute().parseConversation(try fixtureRaw(toolUseFixture))
    let thinkingTurn = try #require(turns.first { !$0.thinking.isEmpty })
    #expect(thinkingTurn.role == .assistant)
    #expect(thinkingTurn.text.isEmpty)
    #expect(thinkingTurn.toolUses.isEmpty)
    #expect(thinkingTurn.thinking.first?.hasPrefix("Let me start by reading") == true)
}

@Test func parseConversationAttachesToolResultsOntoTheirToolUses() throws {
    // The fixture's two Glob calls (one record each) are answered by two
    // later tool_result user lines — matched back by tool_use_id, so the
    // accordion can show what each call returned. The result-only user lines
    // themselves still render no turn.
    let turns = HistoryCompute().parseConversation(try fixtureRaw(toolUseFixture))
    let uses = turns.flatMap(\.toolUses).filter { $0.name == "Glob" }
    #expect(uses.count == 2)
    #expect(uses.allSatisfy { $0.toolUseID?.hasPrefix("toolu_") == true })
    #expect(uses.allSatisfy { $0.result != nil })
    #expect(uses.contains { $0.result?.text.contains("knowledge/draft/draft-example-pattern-one.md") == true })
    #expect(uses.allSatisfy { $0.result?.isError == false })
    // And the input side is expandable too — Glob is a generic-body tool.
    #expect(uses.allSatisfy {
        if case .generic = $0.body { return true } else { return false }
    })
}

@Test func parseConversationBuildsDiffBodiesForEditAndWrite() {
    let turns = HistoryCompute().parseConversation(syntheticRaw([
        #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_e","name":"Edit","input":{"file_path":"/tmp/a.swift","old_string":"old line","new_string":"new line"}}]}}"#,
        #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_e","content":"ok","is_error":false}]}}"#,
        #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_w","name":"Write","input":{"file_path":"/tmp/b.txt","content":"written"}}]}}"#,
    ]))
    #expect(turns.count == 2) // the result-only user line renders no turn
    guard case .diff(let editPath, let editLines) = turns[0].toolUses.first?.body else {
        Issue.record("expected a .diff body for Edit")
        return
    }
    #expect(editPath == "/tmp/a.swift")
    #expect(editLines == [
        DiffLine(kind: .removed, text: "old line"),
        DiffLine(kind: .added, text: "new line"),
    ])
    #expect(turns[0].toolUses.first?.result == ToolResultSummary(text: "ok", isError: false))
    guard case .diff(_, let writeLines) = turns[1].toolUses.first?.body else {
        Issue.record("expected a .diff body for Write")
        return
    }
    #expect(writeLines == [DiffLine(kind: .added, text: "written")])
    #expect(turns[1].toolUses.first?.result == nil) // never answered — stays pending
}

// MARK: - format-drift tolerance

@Test func unknownAndMalformedLinesAreSkippedNeverThrown() {
    let turns = HistoryCompute().parseConversation(syntheticRaw([
        "not json at all {",
        "[1, 2, 3]",
        #"{"type": "some-future-event", "payload": {"x": 1}}"#,
        #"{"type": "user", "message": {"content": 42}}"#,
        #"{"type": "user", "isSidechain": true, "message": {"content": "subagent chatter"}}"#,
        #"{"type": "user", "message": {"content": "the one real prompt"}, "timestamp": "2026-07-02T00:00:00.000Z"}"#,
    ]))
    #expect(turns.count == 1)
    #expect(turns[0].role == .user)
    #expect(turns[0].text == "the one real prompt")
    #expect(turns[0].timestamp != nil)
}

@Test func firstPromptSkipsTagShapedMetaWhenARealPromptExists() {
    let summary = HistoryCompute().summarize(syntheticRaw([
        #"{"type": "user", "message": {"content": "<command-name>/clear</command-name>"}}"#,
        #"{"type": "user", "message": {"content": "the real ask"}}"#,
    ]))
    #expect(summary.firstPrompt == "the real ask")
    #expect(summary.turnCount == 2)
}

// MARK: - match
//
// Semantics: case-insensitive substring over each turn's text (documented on
// `HistoryComputing.match` / `HistoryCompute.match`) — the simplest rule that
// answers "find where I said/saw this" without a tokenizer. An empty or
// whitespace-only query never matches.

@Test func matchFindsASubstringHitInTheRealFixture() throws {
    let hit = HistoryCompute().match(MatchComputePayload(raw: try fixtureRaw(plainFixture), query: "knowledge"))
    #expect(hit?.id == plainFixture)
    #expect(hit?.cwd == "/Users/s-age/gitrepos/demo-app")
    #expect((hit?.matchCount ?? 0) > 0)
    #expect(hit?.snippet.localizedCaseInsensitiveContains("knowledge") == true)
}

@Test func matchIsCaseInsensitive() throws {
    let raw = try fixtureRaw(plainFixture)
    let lower = HistoryCompute().match(MatchComputePayload(raw: raw, query: "knowledge"))
    let upper = HistoryCompute().match(MatchComputePayload(raw: raw, query: "KNOWLEDGE"))
    let mixed = HistoryCompute().match(MatchComputePayload(raw: raw, query: "KnOwLeDgE"))
    #expect(lower?.matchCount == upper?.matchCount)
    #expect(lower?.matchCount == mixed?.matchCount)
}

@Test func matchReturnsNilWhenNoTurnContainsTheQuery() throws {
    let hit = HistoryCompute().match(MatchComputePayload(
        raw: try fixtureRaw(plainFixture), query: "this string appears nowhere in the fixture"
    ))
    #expect(hit == nil)
}

@Test func matchReturnsNilForAnEmptyOrWhitespaceOnlyQuery() throws {
    let raw = try fixtureRaw(plainFixture)
    #expect(HistoryCompute().match(MatchComputePayload(raw: raw, query: "")) == nil)
    #expect(HistoryCompute().match(MatchComputePayload(raw: raw, query: "   ")) == nil)
}

@Test func matchCountsEveryMatchingTurnNotJustTheFirst() throws {
    let raw = syntheticRaw([
        #"{"type": "user", "message": {"content": "please refactor the widget"}}"#,
        #"{"type": "assistant", "message": {"content": [{"type": "text", "text": "sure, refactoring the widget now"}]}}"#,
        #"{"type": "user", "message": {"content": "unrelated follow-up"}}"#,
    ])
    let hit = HistoryCompute().match(MatchComputePayload(raw: raw, query: "widget"))
    #expect(hit?.matchCount == 2)
}

@Test func matchToleratesUnknownAndMalformedLinesLikeParseDoes() {
    let raw = syntheticRaw([
        "not json at all {",
        #"{"type": "some-future-event", "payload": {"x": 1}}"#,
        #"{"type": "user", "message": {"content": "the one real prompt about gazzo"}}"#,
    ])
    let hit = HistoryCompute().match(MatchComputePayload(raw: raw, query: "gazzo"))
    #expect(hit?.matchCount == 1)
}

// MARK: - importedMeta
//
// The import-path SessionMeta composition (identity/cwd from the summary,
// name trimmed with blank → nil, never-prompted defaults) — the pure sibling
// of AgentCompute's startMeta/resumedMeta/forkMeta.

private let importedSummary = SessionSummary(
    id: "imported-id",
    cwd: "/tmp/imported-proj",
    modifiedAt: statDate,
    turnCount: 3,
    firstPrompt: "hello"
)

@Test func importedMetaProjectsIdentityFromTheSummaryAndTrimsTheName() {
    let meta = HistoryCompute().importedMeta(
        ImportedMetaComputePayload(summary: importedSummary, name: "  My Session \n")
    )
    #expect(meta.id == "imported-id")
    #expect(meta.cwd == "/tmp/imported-proj")
    #expect(meta.name == "My Session")
}

@Test func importedMetaLeavesABlankOrNilNameUnset() {
    // The ImportSessionPayload.name convention: empty, whitespace-only and
    // nil all mean "unnamed" — SessionMeta.name stays nil.
    for name in [nil, "", "   ", " \n\t "] {
        let meta = HistoryCompute().importedMeta(
            ImportedMetaComputePayload(summary: importedSummary, name: name)
        )
        #expect(meta.name == nil, "name \(String(reflecting: name)) must compose to nil")
    }
}

@Test func importedMetaStartsWithNoLabelsOrModelButStampsActivityToNow() {
    // An import has no run behind it: fresh labels, no model — but
    // lastResumedAt IS stamped to the import moment, so byRecentActivity
    // floats a just-imported session to the top rather than filing it into
    // the never-prompted tail.
    let before = Date()
    let meta = HistoryCompute().importedMeta(
        ImportedMetaComputePayload(summary: importedSummary, name: "named")
    )
    let after = Date()
    #expect(meta.labels.isEmpty)
    #expect(meta.model == nil)
    #expect(meta.lastResumedAt != nil)
    if let stamped = meta.lastResumedAt {
        #expect(stamped >= before && stamped <= after)
    }
    #expect(meta.launchOptions == nil)
}

// MARK: - lastModel / lastPermissionMode (imported sessions inherit the model)
//
// `parseTracked` captures both fields main-chain-only, last-one-wins, right
// after the sidechain skip — before the guards that would otherwise drop a
// `permission-mode` record (no `Turn.Role`) or a content-less `assistant`
// record (no turn) and lose the capture with them.

@Test func summarizeCapturesTheLastRealModelWhenTheSessionSwitchesModelsMidRun() {
    let summary = HistoryCompute().summarize(syntheticRaw([
        #"{"type": "user", "message": {"content": "start"}}"#,
        #"{"type": "assistant", "message": {"model": "claude-sonnet-4-6", "content": [{"type": "text", "text": "on it"}]}}"#,
        #"{"type": "user", "message": {"content": "switch model please"}}"#,
        #"{"type": "assistant", "message": {"model": "claude-opus-4-1", "content": [{"type": "text", "text": "done"}]}}"#,
    ]))
    #expect(summary.lastModel == "claude-opus-4-1")
}

@Test func aSyntheticTailRecordNeverShadowsThePriorRealModel() {
    // Placement assertion: if the capture ran only inside the turn-shaping
    // guard, a synthetic tail (Claude Code's own rate-limit/system record)
    // would still overwrite `lastModel` with nothing useful lost silently —
    // here it must simply be skipped, leaving the last REAL model in place.
    let summary = HistoryCompute().summarize(syntheticRaw([
        #"{"type": "assistant", "message": {"model": "claude-opus-4-1", "content": [{"type": "text", "text": "real reply"}]}}"#,
        #"{"type": "assistant", "message": {"model": "<synthetic>", "content": [{"type": "text", "text": "session limit hit"}]}}"#,
    ]))
    #expect(summary.lastModel == "claude-opus-4-1")
}

@Test func summarizeOfARealSessionWhoseOnlyAssistantRecordIsSyntheticYieldsNilLastModel() throws {
    // `plainFixture`'s single assistant record is Claude Code's own
    // synthetic rate-limit message (`"model":"<synthetic>"`) — captured live,
    // not constructed — so `lastModel` must stay nil, not fall back to it.
    let summary = HistoryCompute().summarize(try fixtureRaw(plainFixture))
    #expect(summary.lastModel == nil)
}

@Test func summarizeCapturesTheServingModelFromARealToolUseFixture() throws {
    let summary = HistoryCompute().summarize(try fixtureRaw(toolUseFixture))
    #expect(summary.lastModel == "claude-sonnet-4-6")
}

@Test func sidechainAssistantRecordsNeverOverrideTheMainChainsLastModel() {
    let summary = HistoryCompute().summarize(syntheticRaw([
        #"{"type": "assistant", "message": {"model": "claude-sonnet-4-6", "content": [{"type": "text", "text": "main chain reply"}]}}"#,
        #"{"type": "assistant", "isSidechain": true, "message": {"model": "claude-haiku-4-5", "content": [{"type": "text", "text": "subagent reply"}]}}"#,
    ]))
    #expect(summary.lastModel == "claude-sonnet-4-6")
}

@Test func aSessionWithNoAssistantRecordsAtAllYieldsNilLastModel() {
    let summary = HistoryCompute().summarize(syntheticRaw([
        #"{"type": "user", "message": {"content": "nobody answered"}}"#,
    ]))
    #expect(summary.lastModel == nil)
}

@Test func summarizeCapturesTheLastPermissionModeRecordWhenSeveralAppear() {
    let summary = HistoryCompute().summarize(syntheticRaw([
        #"{"type": "permission-mode", "permissionMode": "acceptEdits"}"#,
        #"{"type": "permission-mode", "permissionMode": "auto"}"#,
    ]))
    #expect(summary.lastPermissionMode == "auto")
}

@Test func lastPermissionModeFallsBackToAUserRecordsSameNamedFieldWithNoDedicatedRecord() {
    // No `permission-mode`-typed record in this fixture — only a `user`
    // record carrying the same-named field, which must still be picked up.
    let summary = HistoryCompute().summarize(syntheticRaw([
        #"{"type": "user", "permissionMode": "acceptEdits", "message": {"content": "go ahead"}}"#,
    ]))
    #expect(summary.lastPermissionMode == "acceptEdits")
}

@Test func importedMetaCarriesOverTheSummarysLastModel() {
    let summary = SessionSummary(
        id: "imported-id", cwd: "/tmp/imported-proj", modifiedAt: statDate, lastModel: "claude-opus-4-1"
    )
    let meta = HistoryCompute().importedMeta(ImportedMetaComputePayload(summary: summary, name: nil))
    #expect(meta.model == "claude-opus-4-1")
}

@Test func importedMetaResolvesAKnownNonDefaultPermissionModeIntoLaunchOptions() {
    let summary = SessionSummary(
        id: "imported-id", cwd: "/tmp/imported-proj", modifiedAt: statDate, lastPermissionMode: "acceptEdits"
    )
    let meta = HistoryCompute().importedMeta(ImportedMetaComputePayload(summary: summary, name: nil))
    #expect(meta.launchOptions?.permissionMode == .acceptEdits)
}

@Test func importedMetaOmitsLaunchOptionsForAPermissionModeValueOutsideTheEnum() {
    // `"auto"` is observed in the wild but has no `PermissionMode` case —
    // unresolvable means "omit the flag", same as never having recorded one.
    let summary = SessionSummary(
        id: "imported-id", cwd: "/tmp/imported-proj", modifiedAt: statDate, lastPermissionMode: "auto"
    )
    let meta = HistoryCompute().importedMeta(ImportedMetaComputePayload(summary: summary, name: nil))
    #expect(meta.launchOptions == nil)
}

@Test func importedMetaOmitsLaunchOptionsForTheDefaultPermissionMode() {
    // `default` is equivalent to omitting `--permission-mode` entirely — the
    // `LaunchOptions.isEmpty` → `nil` convention must hold for it too.
    let summary = SessionSummary(
        id: "imported-id", cwd: "/tmp/imported-proj", modifiedAt: statDate, lastPermissionMode: "default"
    )
    let meta = HistoryCompute().importedMeta(ImportedMetaComputePayload(summary: summary, name: nil))
    #expect(meta.launchOptions == nil)
}

// MARK: - apiErrorReason

// `api-error-tail.jsonl` — shaped after a real Claude Code 2.1.199 capture:
// the tail of a run that died on an API 400 without a stream result event —
// a deferred-tools attachment line (must be skipped) plus the synthetic
// assistant record with `isApiErrorMessage: true`, whose `errorDetails`
// embeds the API's own message.
private let apiErrorFixture = "api-error-tail"

@Test func apiErrorReasonPrefersTheAPIMessageInsideErrorDetails() throws {
    let reason = HistoryCompute().apiErrorReason(try fixtureRaw(apiErrorFixture))
    #expect(reason == "prompt is too long: 211860 tokens > 200000 maximum")
}

@Test func apiErrorReasonFallsBackToTheRecordsContentTextWithoutParsableDetails() throws {
    // Same record shape, `errorDetails` stripped: the content text ("Prompt
    // is too long") is the next-best reason.
    var lines = try fixtureRaw(apiErrorFixture).lines
    let errorLine = try #require(lines.last)
    let stripped = errorLine.replacingOccurrences(of: "\"errorDetails\"", with: "\"_errorDetails\"")
    lines[lines.count - 1] = stripped
    let reason = HistoryCompute().apiErrorReason(syntheticRaw(lines))
    #expect(reason == "Prompt is too long")
}

@Test func aSessionWithoutAPIErrorRecordsYieldsNil() throws {
    // (`plainFixture` is deliberately NOT used here: that captured session
    // contains a real mid-run recovered API error after its instruction —
    // it documents that recovered errors within the current run DO surface.)
    #expect(HistoryCompute().apiErrorReason(try fixtureRaw(toolUseFixture)) == nil)
    #expect(HistoryCompute().apiErrorReason(syntheticRaw([])) == nil)
    #expect(HistoryCompute().apiErrorReason(syntheticRaw(["not json at all"])) == nil)
}

@Test func anErrorFromBeforeTheLastTypedInstructionIsNeverThisRunsReason() throws {
    // A resumed session's file holds every previous run. Reorder the fixture
    // so the API error precedes a typed user instruction (string content):
    // the scan must stop at the instruction boundary and report nothing.
    let apiTail = try fixtureRaw(apiErrorFixture).lines
    let errorLine = try #require(apiTail.last)
    let instruction = try fixtureRaw(plainFixture).lines.first {
        $0.contains("\"content\":\"Promote all entries") && $0.contains("\"type\":\"user\"")
    }
    let lines = [errorLine, try #require(instruction)]
    #expect(HistoryCompute().apiErrorReason(syntheticRaw(lines)) == nil)
}
