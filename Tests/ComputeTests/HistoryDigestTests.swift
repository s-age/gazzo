import Foundation
import Testing
import Contract
import Compute

// MARK: - Windowed digest (perf: windowed session loading)
//
// `digest` must be the SAME parse as `parseConversation` — one pass over
// every line (roles, tool_result joins, usage aggregation are
// session-accurate) — that merely *windows* what it returns: the tail turns
// with payloads ref'd by byte range, a slice index for the older ones, and
// the whole-file aggregate. These tests hold digest/parseTurnSlices/
// decodeToolDetail against the full parse so the two paths can never drift.

private let statDate = Date(timeIntervalSince1970: 1_750_000_000)

/// Byte-accurate index of synthetic lines, exactly as the store's `index`
/// would produce for a `\n`-joined file.
private func indexedRaw(_ lines: [String], id: String = "synthetic") -> SessionRawIndexed {
    var ranges: [ByteRange] = []
    var offset: Int64 = 0
    for line in lines {
        ranges.append(ByteRange(offset: offset, length: line.utf8.count))
        offset += Int64(line.utf8.count) + 1
    }
    return SessionRawIndexed(
        ref: SessionFileRef(id: id, path: "/dev/null", modifiedAt: statDate),
        stamp: IndexStamp(size: offset, modifiedAt: statDate),
        lines: lines,
        ranges: ranges
    )
}

/// Simulated `Infrastructure.History.readSlices` over the same joined bytes —
/// what proves the byte ranges round-trip without touching a real file.
private func slicesRead(_ lines: [String], ranges: [ByteRange]) -> [String] {
    let data = Data((lines.joined(separator: "\n") + "\n").utf8)
    return ranges.map { range in
        let start = data.startIndex + Int(range.offset)
        return String(decoding: data[start..<(start + range.length)], as: UTF8.self)
    }
}

private func fixtureLines(_ name: String) throws -> [String] {
    let url = try #require(
        Bundle.module.url(forResource: name, withExtension: "jsonl", subdirectory: "Fixtures"),
        "missing fixture \(name).jsonl"
    )
    return try String(contentsOf: url, encoding: .utf8)
        .split(separator: "\n", omittingEmptySubsequences: true)
        .map(String.init)
}

private func fixtureRaw(_ name: String, lines: [String]) -> SessionRaw {
    SessionRaw(
        ref: SessionFileRef(id: name, path: "/dev/null", modifiedAt: statDate),
        lines: lines
    )
}

/// The tool-use fixture: 5 turns (user, thinking-only assistant, assistant×2
/// with Glob tool_uses + answered results, user) — see HistoryComputeTests.
private let toolUseFixture = "4d9c7b21-8e56-4f13-a294-6b7d1f0c9e82"

/// Field-wise turn comparison (Turn.id is minted per parse, so `==` across
/// two parses of the same lines never holds).
private func expectSameConversation(_ lhs: [Turn], _ rhs: [Turn]) {
    #expect(lhs.map(\.role) == rhs.map(\.role))
    #expect(lhs.map(\.text) == rhs.map(\.text))
    #expect(lhs.map(\.thinking) == rhs.map(\.thinking))
    #expect(lhs.map(\.sourceUUID) == rhs.map(\.sourceUUID))
    #expect(lhs.map(\.messageID) == rhs.map(\.messageID))
    #expect(lhs.map(\.timestamp) == rhs.map(\.timestamp))
    #expect(lhs.map { $0.toolUses.map(\.name) } == rhs.map { $0.toolUses.map(\.name) })
    #expect(lhs.map { $0.toolUses.map(\.detail) } == rhs.map { $0.toolUses.map(\.detail) })
    #expect(lhs.map { $0.toolUses.map(\.toolUseID) } == rhs.map { $0.toolUses.map(\.toolUseID) })
}

// MARK: - digest: window boundary

@Test func digestWindowsTheTailAndIndexesTheRest() throws {
    let lines = try fixtureLines(toolUseFixture)
    let full = HistoryCompute().parseConversation(fixtureRaw(toolUseFixture, lines: lines))
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexedRaw(lines), window: 2))
    #expect(full.count == 5)
    #expect(digest.window.count == 2)
    #expect(digest.older.count == 3)
    expectSameConversation(digest.window, Array(full.suffix(2)))
    #expect(digest.stamp == indexedRaw(lines).stamp)
}

@Test func digestOfAWindowLargerThanTheConversationKeepsEverything() throws {
    let lines = try fixtureLines(toolUseFixture)
    let full = HistoryCompute().parseConversation(fixtureRaw(toolUseFixture, lines: lines))
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexedRaw(lines), window: 100))
    #expect(digest.older.isEmpty)
    expectSameConversation(digest.window, full)
}

@Test func digestOfAnEmptySessionIsEmptyNotAFailure() {
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexedRaw([]), window: 50))
    #expect(digest.window.isEmpty)
    #expect(digest.older.isEmpty)
    #expect(digest.aggregate == ConversationAggregate())
}

// MARK: - digest: includeSidechain

@Test func digestDefaultsToSkippingAnAllSidechainTranscript() {
    // A subagent's own transcript is entirely isSidechain: true lines — the
    // default (unchanged for every existing caller) must still skip them.
    let lines = [
        #"{"type":"user","isSidechain":true,"message":{"content":"do the subagent task"}}"#,
    ]
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexedRaw(lines), window: 50))
    #expect(digest.window.isEmpty)
}

@Test func digestWithIncludeSidechainTrueDecodesASubagentsOwnTranscript() {
    let lines = [
        #"{"type":"user","isSidechain":true,"message":{"content":"do the subagent task"}}"#,
        #"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"working on it"}]}}"#,
    ]
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexedRaw(lines), window: 50, includeSidechain: true))
    #expect(digest.window.map(\.text) == ["do the subagent task", "working on it"])
}

@Test func parseTurnSlicesWithIncludeSidechainTrueRoundTripsASubagentsOlderPage() {
    let lines = [
        #"{"type":"user","isSidechain":true,"message":{"content":"line one"}}"#,
        #"{"type":"assistant","isSidechain":true,"message":{"content":[{"type":"text","text":"line two"}]}}"#,
    ]
    let indexed = indexedRaw(lines)
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexed, window: 1, includeSidechain: true))
    #expect(digest.older.count == 1)
    let pageLines = slicesRead(lines, ranges: digest.older.flatMap(\.lines))
    let paged = HistoryCompute().parseTurnSlices(
        ParseTurnSlicesPayload(sessionID: "agent-x", slices: digest.older, lines: pageLines, includeSidechain: true)
    )
    #expect(paged.sessionID == "agent-x")
    #expect(paged.turns.map(\.text) == ["line one"])
}

@Test func parseTurnSlicesDefaultsToSkippingSidechainLinesLikeDigestDoes() {
    let lines = [
        #"{"type":"user","isSidechain":true,"message":{"content":"line one"}}"#,
    ]
    let indexed = indexedRaw(lines)
    // A window of 0 forces the one line into `older` regardless of content.
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexed, window: 50, includeSidechain: true))
    #expect(digest.window.count == 1) // sanity: it WAS decoded with the flag on
    // Re-parsing the same slice without the flag (a caller mistake, or a
    // managed session's own older-page path never setting it) skips it.
    let paged = HistoryCompute().parseTurnSlices(
        ParseTurnSlicesPayload(sessionID: "s", slices: [TurnSlice(lines: indexed.ranges)], lines: lines)
    )
    #expect(paged.turns.isEmpty)
}

// MARK: - digest: payloads are ref'd, never materialized

@Test func windowedToolUsesCarryRefsInsteadOfPayloads() throws {
    let lines = try fixtureLines(toolUseFixture)
    let full = HistoryCompute().parseConversation(fixtureRaw(toolUseFixture, lines: lines))
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexedRaw(lines), window: 100))
    let fullUses = full.flatMap(\.toolUses).filter { $0.name == "Glob" }
    let windowUses = digest.window.flatMap(\.toolUses).filter { $0.name == "Glob" }
    // The full parse materializes body + result; the window strips both and
    // points a ref at each side that existed.
    #expect(fullUses.allSatisfy { $0.body != nil && $0.result != nil })
    #expect(windowUses.count == fullUses.count)
    #expect(windowUses.allSatisfy { $0.body == nil && $0.result == nil })
    #expect(windowUses.allSatisfy { $0.payloadRef?.bodyLine != nil && $0.payloadRef?.resultLine != nil })
}

@Test func aPayloadlessChipStaysAPlainChipNotAnEmptyAccordion() {
    // A tool_use whose input is empty has no body and never got a result —
    // the windowed summary must carry NO payloadRef, so the row stays a chip.
    let lines = [
        #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_x","name":"NoInput","input":{}}]}}"#,
    ]
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexedRaw(lines), window: 50))
    let tool = digest.window.first?.toolUses.first
    #expect(tool?.name == "NoInput")
    #expect(tool?.payloadRef == nil)
}

// MARK: - digest: aggregate parity with the full parse

@Test func digestAggregateMatchesAbsorbingTheFullParse() throws {
    let lines = try fixtureLines(toolUseFixture)
    let full = HistoryCompute().parseConversation(fixtureRaw(toolUseFixture, lines: lines))
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexedRaw(lines), window: 1))
    var expected = ConversationAggregate()
    for turn in full { expected.absorb(turn) }
    #expect(digest.aggregate == expected)
    // And the semantics the gauge relies on: message.id-deduped API calls
    // (the fixture's two assistant records share one → ONE call), every
    // tool_use counted per record, the newest usage as the context reading.
    #expect(digest.aggregate.apiCallCount == 1)
    #expect(digest.aggregate.toolUseCount == 2)
    #expect(digest.aggregate.latestUsage != nil)
}

// MARK: - older slices: byte-range round trip

@Test func olderSlicesRoundTripThroughReadSlicesAndParseTurnSlices() throws {
    let lines = try fixtureLines(toolUseFixture)
    let full = HistoryCompute().parseConversation(fixtureRaw(toolUseFixture, lines: lines))
    let indexed = indexedRaw(lines)
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexed, window: 2))
    // Simulate Circuit's page-in: readSlices the flattened ranges, regroup.
    let pageLines = slicesRead(lines, ranges: digest.older.flatMap(\.lines))
    let paged = HistoryCompute().parseTurnSlices(
        ParseTurnSlicesPayload(sessionID: toolUseFixture, slices: digest.older, lines: pageLines)
    )
    // The carrier Return keys the page to its session and reports the WHOLE
    // requested page as consumed (applyOlderPage shrinks `older` by request,
    // not by what survived a drift skip).
    #expect(paged.sessionID == toolUseFixture)
    #expect(paged.consumedSlices == digest.older.count)
    expectSameConversation(paged.turns, Array(full.prefix(3)))
}

@Test func aSliceIsSelfContainedAcrossTheToolResultJoin() {
    // The tool_use turn and the tool_result line that answers it land in ONE
    // slice (2 lines) — paging it back in re-joins the result without any
    // neighbor: payloadRef carries both sides, and decodeToolDetail rebuilds
    // exactly what the full parse materialized.
    let lines = [
        #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_e","name":"Edit","input":{"file_path":"/tmp/a.swift","old_string":"old line","new_string":"new line"}}]}}"#,
        #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_e","content":"ok","is_error":false}]}}"#,
        #"{"type":"user","message":{"content":"a later prompt"}}"#,
    ]
    let full = HistoryCompute().parseConversation(
        SessionRaw(ref: SessionFileRef(id: "s", path: "/dev/null", modifiedAt: statDate), lines: lines)
    )
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexedRaw(lines), window: 1))
    #expect(digest.older.count == 1)
    #expect(digest.older[0].lines.count == 2) // record line + its tool_result line

    let pageLines = slicesRead(lines, ranges: digest.older[0].lines)
    let paged = HistoryCompute().parseTurnSlices(
        ParseTurnSlicesPayload(sessionID: "s", slices: digest.older, lines: pageLines)
    ).turns
    #expect(paged.count == 1)
    let tool = paged[0].toolUses.first
    #expect(tool?.body == nil && tool?.result == nil)
    let ref = tool?.payloadRef
    #expect(ref?.bodyLine != nil && ref?.resultLine != nil)

    // The accordion's lazy load: read the ref's ranges (body side first,
    // then the result side — the pairing decodeToolDetail resolves itself),
    // decode, compare with what the full parse had materialized.
    let detailLines = slicesRead(lines, ranges: ref!.ranges)
    let detail = HistoryCompute().decodeToolDetail(DecodeToolDetailPayload(
        sessionID: "s",
        toolUseID: "toolu_e",
        ref: ref!,
        lines: detailLines
    ))
    #expect(detail.sessionID == "s")
    #expect(detail.update.body == full[0].toolUses[0].body)
    #expect(detail.update.result == full[0].toolUses[0].result)
}

@Test func decodeToolDetailPairsAResultOnlyRefOntoTheResultSide() {
    // A ref with no body side must NOT consume the first line as a body —
    // the pairing is by which sides the ref has, not by position alone.
    let line = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_r","content":"answer","is_error":false}]}}"#
    let detail = HistoryCompute().decodeToolDetail(DecodeToolDetailPayload(
        sessionID: "s",
        toolUseID: "toolu_r",
        ref: ToolPayloadRef(resultLine: ByteRange(offset: 0, length: line.utf8.count)),
        lines: [line]
    ))
    #expect(detail.update.body == nil)
    #expect(detail.update.result == ToolResultSummary(text: "answer", isError: false))
}

@Test func decodeToolDetailDegradesToNilOnDriftNeverThrows() {
    let bothSides = ToolPayloadRef(
        bodyLine: ByteRange(offset: 0, length: 1),
        resultLine: ByteRange(offset: 2, length: 1)
    )
    let detail = HistoryCompute().decodeToolDetail(DecodeToolDetailPayload(
        sessionID: "s",
        toolUseID: "toolu_missing",
        ref: bothSides,
        lines: [
            "not json at all {",
            #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_other","content":"x"}]}}"#,
        ]
    ))
    #expect(detail.update.body == nil)
    #expect(detail.update.result == nil)
}

@Test func decodeToolDetailToleratesFewerLinesThanTheRefHasSides() {
    // A short read (drift) leaves the missing side nil, never traps.
    let bothSides = ToolPayloadRef(
        bodyLine: ByteRange(offset: 0, length: 1),
        resultLine: ByteRange(offset: 2, length: 1)
    )
    let detail = HistoryCompute().decodeToolDetail(DecodeToolDetailPayload(
        sessionID: "s", toolUseID: "toolu_x", ref: bothSides, lines: []
    ))
    #expect(detail.update.body == nil)
    #expect(detail.update.result == nil)
}
