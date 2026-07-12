import Foundation
import Testing
import Contract
import Compute

// MARK: - Fixture
//
// `stream-start.jsonl` — shaped after real `claude -p "…" --output-format
// stream-json --verbose --model haiku` stdout, one line per event, in
// stream order:
//
//   0  system/init            (session_id + resolved model)
//   1  rate_limit_event       (noise → .unknown)
//   2  assistant thinking     (→ .assistant, thinking-only turn)
//   3  assistant text         ("Hi there! …")
//   4  assistant tool_use     (Bash: echo hello)
//   5  user tool_result echo  (→ .toolResults, non-terminal)
//   6  assistant text         (final reply)
//   7  result success         (usage + total_cost_usd)
//   8  junk non-JSON line     (→ .unknown)
//
// When the CLI's stream format drifts, updating this fixture IS the
// regression test.

private func fixtureLines() throws -> [String] {
    let url = try #require(
        Bundle.module.url(forResource: "stream-start", withExtension: "jsonl", subdirectory: "Fixtures"),
        "missing fixture stream-start.jsonl"
    )
    return try String(contentsOf: url, encoding: .utf8)
        .split(separator: "\n", omittingEmptySubsequences: true)
        .map(String.init)
}

private func fixtureEvents() throws -> [StreamEvent] {
    try fixtureLines().map { StreamCompute().parseEvent($0) }
}

// MARK: - system/init

@Test func initLineDecodesToInitializedCarryingTheClaudeSessionID() throws {
    guard case .initialized(let handshake) = try fixtureEvents()[0] else {
        Issue.record("expected .initialized for the system/init line")
        return
    }
    #expect(handshake.claudeSessionID == "9f4e2d81-7a3b-4c56-8e91-2b6f8a3d5c74")
    #expect(handshake.model == "claude-haiku-4-5-20251001")
}

@Test func initLineCarriesTheMCPServerStatuses() throws {
    // The fixture's real init event reports one connected MCP server — the
    // CLI's own acceptance evidence for an `--mcp-config` server. This is
    // what proves (or disproves) that a spawn's permission server actually
    // came up, instead of the dialog just never appearing.
    guard case .initialized(let handshake) = try fixtureEvents()[0] else {
        Issue.record("expected .initialized for the system/init line")
        return
    }
    #expect(handshake.mcpServers == [MCPServerStatus(name: "example-tools", status: "connected")])
    #expect(handshake.mcpServers.first?.isConnected == true)
}

@Test func aFailedMCPServerDecodesWithItsStatus() {
    let line = #"{"type":"system","subtype":"init","session_id":"abc","model":"haiku","mcp_servers":[{"name":"gazzo","status":"failed"}]}"#
    guard case .initialized(let handshake) = StreamCompute().parseEvent(line) else {
        Issue.record("expected .initialized")
        return
    }
    #expect(handshake.mcpServers == [MCPServerStatus(name: "gazzo", status: "failed")])
    #expect(handshake.mcpServers.first?.isConnected == false)
}

@Test func aMissingOrMalformedMCPServersFieldDecodesToEmptyNeverThrows() {
    let noField = StreamCompute().parseEvent(#"{"type":"system","subtype":"init","session_id":"abc"}"#)
    guard case .initialized(let bare) = noField else {
        Issue.record("expected .initialized")
        return
    }
    #expect(bare.mcpServers.isEmpty)

    // Drift tolerance: a malformed entry is skipped, not a decode failure.
    let drifted = StreamCompute().parseEvent(
        #"{"type":"system","subtype":"init","session_id":"abc","mcp_servers":[{"name":"gazzo"},{"name":"ok","status":"connected"}]}"#
    )
    guard case .initialized(let partial) = drifted else {
        Issue.record("expected .initialized")
        return
    }
    #expect(partial.mcpServers == [MCPServerStatus(name: "ok", status: "connected")])
}

// MARK: - assistant

@Test func assistantTextLineDecodesToARenderableTurn() throws {
    guard case .assistant(let turn) = try fixtureEvents()[3] else {
        Issue.record("expected .assistant for the text line")
        return
    }
    #expect(turn.role == .assistant)
    #expect(turn.text == "Hi there! Let me run that command for you.")
    #expect(turn.toolUses.isEmpty)
    // The event's own message uuid rides along — the rewind (fork) anchor
    // `--resume-session-at` addresses.
    #expect(turn.sourceUUID == "13c21074-3f08-4c3a-9a92-b27e9b36ec79")
}

@Test func anAssistantLineWithoutAUUIDStillDecodesJustWithoutAnAnchor() {
    // Drift tolerance: a uuid-less assistant event is still a turn — it just
    // can't serve as a rewind anchor.
    let event = StreamCompute().parseEvent(
        #"{"type":"assistant","message":{"content":[{"type":"text","text":"hi"}]}}"#
    )
    guard case .assistant(let turn) = event else {
        Issue.record("expected .assistant")
        return
    }
    #expect(turn.sourceUUID == nil)
}

@Test func assistantToolUseLineDecodesTheToolNameAndDetail() throws {
    guard case .assistant(let turn) = try fixtureEvents()[4] else {
        Issue.record("expected .assistant for the tool_use line")
        return
    }
    #expect(turn.text.isEmpty)
    #expect(turn.toolUses.count == 1)
    #expect(turn.toolUses.first?.name == "Bash")
    // detail preference: "description" wins over "command" when both exist.
    #expect(turn.toolUses.first?.detail == "Print hello to stdout")
    // The block's own id rides along — the tool_result join key…
    #expect(turn.toolUses.first?.toolUseID == "toolu_01XKEmcidghjfEe8Vkjz44HB")
    // …and a non-Edit/Write tool expands to its pretty-printed input.
    guard case .generic(let inputJSON) = try #require(turn.toolUses.first?.body) else {
        Issue.record("expected a .generic body for a Bash tool_use")
        return
    }
    #expect(inputJSON.contains("\"command\" : \"echo hello\""))
    // The result is not on this event — it arrives with line 5's echo.
    #expect(turn.toolUses.first?.result == nil)
}

@Test func anAssistantLineCarriesItsOwnCallsUsageNotTheRunsCumulativeTotal() throws {
    // Line 6 is the run's second (and final) API call. Its own `message.usage`
    // must land on the turn as-is — NOT the line 7 `result` event's usage,
    // which sums every call the invocation made (18+7411+41454 == this
    // call's 8+159+24353 plus the first call's 10+7252+17101) and would
    // inflate the context gauge several-fold if used as a per-turn reading.
    guard case .assistant(let turn) = try fixtureEvents()[6] else {
        Issue.record("expected .assistant for the final text line")
        return
    }
    #expect(turn.usage == TurnUsage(
        inputTokens: 8,
        outputTokens: 1,
        cacheReadTokens: 24353,
        cacheCreationTokens: 159,
        model: "claude-haiku-4-5-20251001"
    ))
    #expect(turn.usage?.contextTokens == 8 + 24353 + 159)
    guard case .result(let result) = try fixtureEvents()[7] else {
        Issue.record("expected .result for the result line")
        return
    }
    #expect(turn.usage?.contextTokens != result.usage?.contextTokens)
}

// MARK: - tool_use accordion bodies (Edit / Write → unified diff)

@Test func anEditToolUseCarriesAUnifiedDiffOfOldAndNewStrings() {
    let line = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_e","name":"Edit","input":{"file_path":"/tmp/a.swift","old_string":"let x = 1\nreturn x","new_string":"let x = 2\nreturn x"}}]}}"#
    guard case .assistant(let turn) = StreamCompute().parseEvent(line),
          case .diff(let path, let lines) = turn.toolUses.first?.body else {
        Issue.record("expected a .diff body for an Edit tool_use")
        return
    }
    #expect(path == "/tmp/a.swift")
    #expect(lines == [
        DiffLine(kind: .removed, text: "let x = 1"),
        DiffLine(kind: .added, text: "let x = 2"),
        DiffLine(kind: .context, text: "return x"),
    ])
}

@Test func aReplaceAllEditIsAnnotatedInItsDiff() {
    let line = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_e","name":"Edit","input":{"file_path":"/tmp/a.swift","old_string":"a","new_string":"b","replace_all":true}}]}}"#
    guard case .assistant(let turn) = StreamCompute().parseEvent(line),
          case .diff(_, let lines) = turn.toolUses.first?.body else {
        Issue.record("expected a .diff body")
        return
    }
    #expect(lines.first == DiffLine(kind: .context, text: "(replace_all — every occurrence replaced)"))
}

@Test func aWriteToolUseRendersItsContentAsAllAddedLines() {
    // The pre-image is not in the record, so Write's diff is all-added.
    let line = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_w","name":"Write","input":{"file_path":"/tmp/b.txt","content":"line one\nline two"}}]}}"#
    guard case .assistant(let turn) = StreamCompute().parseEvent(line),
          case .diff(let path, let lines) = turn.toolUses.first?.body else {
        Issue.record("expected a .diff body for a Write tool_use")
        return
    }
    #expect(path == "/tmp/b.txt")
    #expect(lines == [
        DiffLine(kind: .added, text: "line one"),
        DiffLine(kind: .added, text: "line two"),
    ])
}

@Test func anEditMissingItsStringsFallsBackToAGenericBody() {
    // Drift tolerance: an Edit without old/new strings still expands — as
    // pretty-printed input, never a crash or an empty accordion.
    let line = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_e","name":"Edit","input":{"file_path":"/tmp/a.swift"}}]}}"#
    guard case .assistant(let turn) = StreamCompute().parseEvent(line) else {
        Issue.record("expected .assistant")
        return
    }
    guard case .generic = turn.toolUses.first?.body else {
        Issue.record("expected a .generic fallback body")
        return
    }
}

// MARK: - user tool_result

@Test func aToolResultEchoDecodesToToolResultsAddressedAtItsToolUse() throws {
    // Line 5 answers line 4's Bash call: same toolu_… id, stdout as text.
    guard case .toolResults(let updates) = try fixtureEvents()[5] else {
        Issue.record("expected .toolResults for the tool_result echo line")
        return
    }
    #expect(updates == [ToolResultUpdate(
        toolUseID: "toolu_01XKEmcidghjfEe8Vkjz44HB",
        result: ToolResultSummary(text: "hello", isError: false)
    )])
}

@Test func aToolResultWithBlockArrayContentJoinsItsTextBlocks() {
    let line = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_x","content":[{"type":"text","text":"first"},{"type":"text","text":"second"}],"is_error":true}]}}"#
    guard case .toolResults(let updates) = StreamCompute().parseEvent(line) else {
        Issue.record("expected .toolResults")
        return
    }
    #expect(updates == [ToolResultUpdate(
        toolUseID: "toolu_x",
        result: ToolResultSummary(text: "first\nsecond", isError: true)
    )])
}

@Test func aUserLineWithoutToolResultsStaysUnknown() {
    // A plain user echo (no tool_result blocks) is still noise to the loop.
    #expect(StreamCompute().parseEvent(
        #"{"type":"user","message":{"content":[{"type":"text","text":"hi"}]}}"#
    ) == .unknown)
    // Drift: a tool_result without its join key renders nothing to attach.
    #expect(StreamCompute().parseEvent(
        #"{"type":"user","message":{"content":[{"type":"tool_result","content":"orphan"}]}}"#
    ) == .unknown)
}

// MARK: - task-notification (live-tail optimization)

@Test func aTaskNotificationLineDecodesToTaskNotificationCarryingItsToolUseID() {
    let line = #"{"type":"user","message":{"content":"<task-notification>\n<tool-use-id>toolu_abc</tool-use-id>\n</task-notification>"},"origin":{"kind":"task-notification"}}"#
    #expect(StreamCompute().parseEvent(line) == .taskNotification(toolUseID: "toolu_abc"))
}

@Test func aUserLineWithStringContentButNoTaskNotificationOriginStaysUnknown() {
    let line = #"{"type":"user","message":{"content":"<task-notification>\n<tool-use-id>toolu_abc</tool-use-id>\n</task-notification>"}}"#
    #expect(StreamCompute().parseEvent(line) == .unknown)
}

@Test func aTaskNotificationOriginWithoutTheTagStaysUnknown() {
    let line = #"{"type":"user","message":{"content":"no tag here"},"origin":{"kind":"task-notification"}}"#
    #expect(StreamCompute().parseEvent(line) == .unknown)
}

@Test func thinkingOnlyAssistantLineDecodesToAThinkingTurn() throws {
    // Line 2's only content block is `thinking` — no text, no tool chips,
    // but the thought itself is captured (signature dropped) so the Hide
    // Thoughts toggle has something to reveal.
    guard case .assistant(let turn) = try fixtureEvents()[2] else {
        Issue.record("expected .assistant for the thinking line")
        return
    }
    #expect(turn.text.isEmpty)
    #expect(turn.toolUses.isEmpty)
    #expect(turn.thinking.count == 1)
    #expect(turn.thinking.first?.hasPrefix("The user is asking me to:") == true)
}

@Test func anAssistantLineWithNoRenderableBlockAtAllStaysUnknown() {
    // Drift tolerance: an assistant event whose blocks all decode to nothing
    // (unknown block types, empty thinking) still renders no turn.
    #expect(StreamCompute().parseEvent(
        #"{"type":"assistant","message":{"content":[{"type":"image"},{"type":"thinking","thinking":""}]}}"#
    ) == .unknown)
}

// MARK: - result

@Test func resultLineCarriesOutcomeUsageAndCost() throws {
    guard case .result(let result) = try fixtureEvents()[7] else {
        Issue.record("expected .result for the result line")
        return
    }
    #expect(result.isError == false)
    #expect(result.text == "The command printed: **hello**")
    #expect(result.usage == TurnUsage(
        inputTokens: 18,
        outputTokens: 178,
        cacheReadTokens: 41454,
        cacheCreationTokens: 7411,
        // The result line has no top-level model — recovered from modelUsage.
        model: "claude-haiku-4-5-20251001"
    ))
    // The gauge's number: fresh input + cache read + cache creation.
    #expect(result.usage?.contextTokens == 18 + 41454 + 7411)
    #expect(result.totalCostUSD == 0.0204894)
}

@Test func errorResultsAreFlaggedEvenWithoutIsError() {
    // Defensive: `is_error` missing but a non-success subtype still means failure.
    let event = StreamCompute().parseEvent(#"{"type":"result","subtype":"error_during_execution","result":"boom"}"#)
    guard case .result(let result) = event else {
        Issue.record("expected .result")
        return
    }
    #expect(result.isError)
}

// MARK: - tolerated noise

@Test func noiseAndJunkLinesDecodeToUnknownNeverThrow() throws {
    let events = try fixtureEvents()
    #expect(events[1] == .unknown) // rate_limit_event
    #expect(events[8] == .unknown) // non-JSON junk
    #expect(StreamCompute().parseEvent("") == .unknown)
    #expect(StreamCompute().parseEvent(#"{"no_type_field":true}"#) == .unknown)
    #expect(StreamCompute().parseEvent(#"{"type":"system","subtype":"thinking_tokens"}"#) == .unknown)
}

// MARK: - Permission tool round (stream-permission-round.jsonl)
//
// `stream-permission-round.jsonl` — shaped after real stdout from
// `claude -p "touch …" --output-format stream-json --verbose --model haiku
// --session-id … --mcp-config <gazzo-only server> --permission-prompt-tool
// mcp__gazzo__ask_permission --strict-mcp-config`, with the Bash call
// **approved through the response file** (the GUI dialog's write). In stream
// order: 0 system/init (mcp_servers = the gazzo server only — the
// `--strict-mcp-config` acceptance evidence), 1–6 thinking_tokens noise,
// 7 assistant thinking (→ thinking-only turn), 8 assistant tool_use (the
// permissioned Bash call), 9 rate_limit_event, 10 user tool_result echo
// (→ .toolResults), 11–14 more noise + a thinking turn, 15 assistant text,
// 16 result success. Guards the shape
// that matters after a permission round: the tool-result interleaving stays
// non-terminal and the run still ends with exactly one terminal `result`
// event — the stream loop's abort signal ("streaming never ends" regression
// fixture).

private func permissionRoundEvents() throws -> [StreamEvent] {
    let url = try #require(
        Bundle.module.url(
            forResource: "stream-permission-round", withExtension: "jsonl", subdirectory: "Fixtures"
        ),
        "missing fixture stream-permission-round.jsonl"
    )
    return try String(contentsOf: url, encoding: .utf8)
        .split(separator: "\n", omittingEmptySubsequences: true)
        .map { StreamCompute().parseEvent(String($0)) }
}

@Test func aPermissionRoundStreamEndsWithExactlyOneTerminalResultEvent() throws {
    let events = try permissionRoundEvents()
    let resultIndexes = events.indices.filter {
        if case .result = events[$0] { return true } else { return false }
    }
    // One terminal event, and it is the last line — everything the tool
    // round interleaves before it must keep the loop reading, not end it.
    #expect(resultIndexes == [events.count - 1])
    guard case .result(let result) = try #require(events.last) else {
        Issue.record("expected the final line to decode to .result")
        return
    }
    #expect(result.isError == false)
    #expect(result.text == "done")
    #expect(result.usage != nil)
}

@Test func theApprovedToolRoundDecodesAsToolUseTurnAndNonTerminalEcho() throws {
    let events = try permissionRoundEvents()
    // The strict-config init: the CLI reports only gazzo's own server.
    guard case .initialized(let handshake) = events[0] else {
        Issue.record("expected .initialized for the init line")
        return
    }
    #expect(handshake.mcpServers == [MCPServerStatus(name: "gazzo", status: "connected")])
    // The permissioned call renders as an assistant turn with a tool chip…
    guard case .assistant(let turn) = events[8] else {
        Issue.record("expected .assistant for the tool_use line")
        return
    }
    #expect(turn.toolUses.map(\.name) == ["Bash"])
    // …and its `user` tool_result echo decodes to the attachable results —
    // addressed at the call's own id, never a turn and never terminal.
    guard case .toolResults(let updates) = events[10] else {
        Issue.record("expected .toolResults for the tool_result echo")
        return
    }
    #expect(updates.count == 1)
    #expect(updates.first?.toolUseID == turn.toolUses.first?.toolUseID)
}
