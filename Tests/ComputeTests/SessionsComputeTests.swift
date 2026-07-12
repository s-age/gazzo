import Foundation
import Testing
import Contract
import Compute

// MARK: - SessionsCompute — the Sessions pipelines' compositions and resolves
//
// `renamedMeta` (the rename composition), `olderPage` (the infinite scroll's
// page resolve) and `toolDetailRequest` (the accordion's read-request
// resolve) — every one a pure decision the Circuit saga only translates onto
// a verb (`nil` → `.abort`). The verdict halves (`deleteVerdict`/
// `hydrationVerdict`) live in DeleteSessionTests / ConversationHydrationTests.

private let compute = SessionsCompute()

// MARK: - renamedMeta — name overwritten, trimmed, blank → nil

@Test func renamedMetaOverwritesTheNameTrimmed() {
    let meta = SessionMeta(id: "s-1", name: "old", labels: ["l"], model: "opus", cwd: "/x")
    let renamed = compute.renamedMeta(RenamedMetaComputePayload(meta: meta, name: "  new name  "))
    #expect(renamed.name == "new name")
    // Renaming only edits metadata — everything else is untouched.
    #expect(renamed.id == meta.id)
    #expect(renamed.labels == meta.labels)
    #expect(renamed.model == meta.model)
    #expect(renamed.cwd == meta.cwd)
    #expect(renamed.lastResumedAt == meta.lastResumedAt)
}

@Test func renamedMetaClearsTheNameOnABlankInput() {
    // Blank → nil: the row falls back to the first-user-instruction/id title
    // chain, the same convention ImportSessionPayload.name uses.
    let meta = SessionMeta(id: "s-1", name: "old", cwd: "/x")
    #expect(compute.renamedMeta(RenamedMetaComputePayload(meta: meta, name: "   \n ")).name == nil)
    #expect(compute.renamedMeta(RenamedMetaComputePayload(meta: meta, name: "")).name == nil)
}

@Test func renamedMetaAppliesTheSameTrimRuleAsStartMeta() {
    // The ONE record-name rule, shared inside Compute — a record's name must
    // read the same regardless of which path composed it.
    for raw in ["  padded  ", "kept", "  ", ""] {
        let renamed = compute.renamedMeta(
            RenamedMetaComputePayload(meta: SessionMeta(id: "s-1", cwd: "/x"), name: raw)
        )
        let started = AgentCompute().startPlan(StartAgentPayload(
            sessionID: "s-1", prompt: "p", name: raw, model: .haiku, cwd: "/x"
        )).meta
        #expect(renamed.name == started.name, "trim rule diverged for \(String(reflecting: raw))")
    }
}

// MARK: - olderPage — in-flight / empty / never digested skip; page = older's tail

private let statDate = Date(timeIntervalSince1970: 1_750_000_000)

private func indexedRef() -> IndexedHistoryRef {
    IndexedHistoryRef(
        ref: SessionFileRef(id: "s", path: "/tmp/s.jsonl", modifiedAt: statDate),
        stamp: IndexStamp(size: 1_024, modifiedAt: statDate)
    )
}

private func slices(_ count: Int) -> [TurnSlice] {
    (0..<count).map { TurnSlice(lines: [ByteRange(offset: Int64($0), length: 1)]) }
}

@Test func olderPageSkipsWhileAPageIsInFlight() {
    #expect(compute.olderPage(OlderPageComputePayload(
        id: "s", isLoading: true, indexed: indexedRef(), older: slices(3)
    )) == nil)
}

@Test func olderPageSkipsWhenNothingOlderRemains() {
    #expect(compute.olderPage(OlderPageComputePayload(
        id: "s", isLoading: false, indexed: indexedRef(), older: []
    )) == nil)
}

@Test func olderPageSkipsANeverDigestedSession() {
    #expect(compute.olderPage(OlderPageComputePayload(
        id: "s", isLoading: false, indexed: nil, older: slices(3)
    )) == nil)
}

@Test func olderPageIsTheTailWindowOfTheOlderIndex() {
    // More older slices than one window: the page is older's *tail* (the
    // turns adjacent to the loaded window), capped at ConversationWindow.size.
    let older = slices(ConversationWindow.size + 10)
    let page = compute.olderPage(OlderPageComputePayload(
        id: "s", isLoading: false, indexed: indexedRef(), older: older
    ))
    #expect(page?.sessionID == "s")
    #expect(page?.indexed == indexedRef())
    #expect(page?.slices == Array(older.suffix(ConversationWindow.size)))
}

@Test func olderPageSmallerThanOneWindowTakesEverything() {
    let older = slices(3)
    let page = compute.olderPage(OlderPageComputePayload(
        id: "s", isLoading: false, indexed: indexedRef(), older: older
    ))
    #expect(page?.slices == older)
}

// MARK: - toolDetailRequest — already-filled / ref-less skip; newest-first resolve

private func toolTurn(
    toolUseID: String,
    body: ToolUseBody? = nil,
    result: ToolResultSummary? = nil,
    payloadRef: ToolPayloadRef? = nil
) -> Turn {
    var tool = ToolUseSummary(name: "Glob", detail: "*.swift", toolUseID: toolUseID)
    tool.body = body
    tool.result = result
    tool.payloadRef = payloadRef
    return Turn(role: .assistant, text: "", toolUses: [tool])
}

private func ref(offset: Int64) -> ToolPayloadRef {
    ToolPayloadRef(bodyLine: ByteRange(offset: offset, length: 10))
}

@Test func toolDetailRequestResolvesTheRefdTool() {
    let request = compute.toolDetailRequest(ToolDetailRequestComputePayload(
        id: "s", toolUseID: "toolu_1", indexed: indexedRef(), turns: [toolTurn(toolUseID: "toolu_1", payloadRef: ref(offset: 7))]
    ))
    #expect(request?.sessionID == "s")
    #expect(request?.toolUseID == "toolu_1")
    #expect(request?.indexed == indexedRef())
    #expect(request?.ref == ref(offset: 7))
}

@Test func toolDetailRequestSkipsANeverDigestedSession() {
    #expect(compute.toolDetailRequest(ToolDetailRequestComputePayload(
        id: "s", toolUseID: "toolu_1", indexed: nil, turns: [toolTurn(toolUseID: "toolu_1", payloadRef: ref(offset: 7))]
    )) == nil)
}

@Test func toolDetailRequestSkipsAnAlreadyFilledTool() {
    // The buffer doubles as the cache — a filled body (or result) means the
    // accordion re-expanded; no re-read.
    let filled = toolTurn(
        toolUseID: "toolu_1",
        body: .generic(inputJSON: "{}"),
        payloadRef: ref(offset: 7)
    )
    #expect(compute.toolDetailRequest(ToolDetailRequestComputePayload(
        id: "s", toolUseID: "toolu_1", indexed: indexedRef(), turns: [filled]
    )) == nil)
}

@Test func toolDetailRequestSkipsARefLessTool() {
    // Live-streamed turns arrive materialized (payloadRef == nil) — nothing
    // to read back.
    #expect(compute.toolDetailRequest(ToolDetailRequestComputePayload(
        id: "s", toolUseID: "toolu_1", indexed: indexedRef(), turns: [toolTurn(toolUseID: "toolu_1")]
    )) == nil)
}

@Test func toolDetailRequestResolvesNewestFirst() {
    // Duplicate toolUseIDs across turns (drift): the newest turn's summary
    // wins — the applyToolResult convention.
    let older = toolTurn(toolUseID: "toolu_1", payloadRef: ref(offset: 1))
    let newer = toolTurn(toolUseID: "toolu_1", payloadRef: ref(offset: 2))
    let request = compute.toolDetailRequest(ToolDetailRequestComputePayload(
        id: "s", toolUseID: "toolu_1", indexed: indexedRef(), turns: [older, newer]
    ))
    #expect(request?.ref == ref(offset: 2))
}
