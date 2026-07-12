import Foundation
import Testing
import Contract
import Infrastructure
import MCP
@testable import GazzoMCP

// MARK: - Helpers
//
// The tool's success result is JSON *text*; assertions parse it back rather
// than string-compare, so key order / whitespace never matter.

private func parse(_ json: String) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
    return try #require(object as? [String: Any])
}

// MARK: - Argument decode (the tools/call → ChoiceRequest edge)

@Test func aCallDecodesTheQuestionAndItsChoices() throws {
    let call = try AskChoiceCall(arguments: [
        "question": .string("Which approach?"),
        "choices": .array([.string("rewrite"), .string("patch"), .string("skip")]),
    ])

    #expect(call.question == "Which approach?")
    #expect(call.choices == ["rewrite", "patch", "skip"])
}

@Test func aMissingOrBlankQuestionThrows() {
    #expect(throws: AskChoiceArgumentError.self) {
        _ = try AskChoiceCall(arguments: ["choices": .array([.string("a"), .string("b")])])
    }
    #expect(throws: AskChoiceArgumentError.self) {
        _ = try AskChoiceCall(arguments: [
            "question": .string("   "),
            "choices": .array([.string("a"), .string("b")]),
        ])
    }
}

@Test func missingOrTooFewChoicesThrow() {
    // choices is required, with at least 2 entries — matching the reference
    // implementation's askChoiceParams contract.
    #expect(throws: AskChoiceArgumentError.self) {
        _ = try AskChoiceCall(arguments: ["question": .string("q")])
    }
    #expect(throws: AskChoiceArgumentError.self) {
        _ = try AskChoiceCall(arguments: [
            "question": .string("q"),
            "choices": .array([]),
        ])
    }
    #expect(throws: AskChoiceArgumentError.self) {
        _ = try AskChoiceCall(arguments: [
            "question": .string("q"),
            "choices": .array([.string("only one")]),
        ])
    }
}

@Test func anEmptyOrNonStringChoiceThrows() {
    #expect(throws: AskChoiceArgumentError.self) {
        _ = try AskChoiceCall(arguments: [
            "question": .string("q"),
            "choices": .array([.string("a"), .string("")]),
        ])
    }
    #expect(throws: AskChoiceArgumentError.self) {
        _ = try AskChoiceCall(arguments: [
            "question": .string("q"),
            "choices": .array([.string("a"), .int(2)]),
        ])
    }
}

// MARK: - Result composition (the reference implementation's compatible contract)

@Test func aValidSelectionComposesTheChoiceResultJSON() throws {
    let result = askChoiceResult(
        outcome: .responded(ChoiceResponse(index: 1)),
        choices: ["rewrite", "patch", "skip"]
    )

    #expect(!result.isError)
    let parsed = try parse(result.text)
    #expect(parsed["type"] as? String == "choice")
    #expect(parsed["selected"] as? String == "patch")
    #expect(parsed["index"] as? Int == 1)
}

@Test func anOutOfRangeIndexIsAnErrorNeverAClampedSelection() {
    for index in [-1, 3] {
        let result = askChoiceResult(
            outcome: .responded(ChoiceResponse(index: index)),
            choices: ["a", "b", "c"]
        )
        #expect(result.isError)
        #expect(result.text.contains("no selection"))
    }
}

@Test func aTimeoutIsAnErrorTextSayingNoSelectionWasMade() {
    // A question has no deny — the fail shape is an isError diagnosis, not a
    // synthesized answer.
    let result = askChoiceResult(outcome: .timedOut, choices: ["a", "b"])
    #expect(result.isError)
    #expect(result.text.contains("timed out"))
    #expect(result.text.contains("no selection"))
}

@Test func aMalformedResponseIsAnErrorText() {
    let result = askChoiceResult(outcome: .malformed, choices: ["a", "b"])
    #expect(result.isError)
    #expect(result.text.contains("no selection"))
}

// MARK: - Definition invariants

@Test func theAdvertisedToolMatchesTheQualifiedToolId() {
    // `mcp__gazzo__ask_choice` = `mcp__<server>__<tool>`: the tool half is
    // this name; the server half is the mcp-config key (asserted against the
    // agent's config in InfrastructureTests).
    #expect(askChoiceToolName == "ask_choice")
    #expect(askChoiceQualifiedToolName == "mcp__gazzo__ask_choice")
    let definition = askChoiceToolDefinition()
    #expect(definition.name == "ask_choice")
    // The description must promise "one of the given choices" — the model
    // plans around no free-text answers existing.
    #expect(definition.description?.contains("one of the provided choices") == true)
}

@Test func theChoiceAwaitWindowStaysInsideTheSweepWindow() {
    // A sweep must never eat a request a live ask_choice call still waits on.
    #expect(askChoiceTimeout < 600)
}

// MARK: - The permission-round exemption (the double-prompt fix)

@Test func askPermissionAutoAllowsOnlyGazzosOwnAskChoice() {
    // Claude Code routes a non-allowlisted MCP tool call through the
    // --permission-prompt-tool like any other tool; without this exemption
    // every question would cost two prompts (permission → question).
    #expect(askPermissionAutoAllows(toolName: "mcp__gazzo__ask_choice"))
    // Exact match only — no prefix blanket for future gazzo tools …
    #expect(!askPermissionAutoAllows(toolName: "mcp__gazzo__generate_image"))
    #expect(!askPermissionAutoAllows(toolName: "mcp__gazzo__ask_permission"))
    // … and certainly nothing outside gazzo.
    #expect(!askPermissionAutoAllows(toolName: "Bash"))
    #expect(!askPermissionAutoAllows(toolName: "mcp__othertool__ask_choice"))
}

@Test func theAutoAllowedRoundStillComposesAWellFormedAllowResult() throws {
    // The exemption reuses the ordinary allow composition — Claude Code sees
    // a regular {"behavior":"allow","updatedInput":…} either way.
    let inputJSON = #"{"choices":["a","b"],"question":"q"}"#
    let json = askPermissionResultJSON(
        outcome: .responded(PermissionResponse(behavior: .allow)),
        inputJSON: inputJSON
    )
    let parsed = try parse(json)
    #expect(parsed["behavior"] as? String == "allow")
    let updated = try #require(parsed["updatedInput"] as? [String: Any])
    #expect(updated["question"] as? String == "q")
}

// MARK: - End-to-end over the real file queue (temp root)
//
// The closest smoke test to a live round that needs no claude child and no
// stdio transport: the MCP side (requester) and the app side (store) run as
// two instances over one temp directory — production's two-process topology
// — and the observed outcome feeds the same pure composition `main.swift`
// relays.

@Test func aSubmittedQuestionAnsweredByTheStoreComposesTheSelection() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-ask-choice-e2e-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let requester = makeChoicesRequester(root: root)
    let store = makeChoicesStore(root: root)
    // Whole-second epoch — `.iso8601` has no fractional seconds, so a
    // sub-second `Date` would fail the round-trip equality below.
    let request = ChoiceRequest(
        id: "q-1", sessionID: "s-1", question: "Which?",
        choices: ["left", "right"], requestedAt: Date(timeIntervalSince1970: 1_750_000_000)
    )

    try await requester.submit(request)
    // The GUI's respond path (what Circuit.Choices.respond drives) answers
    // while the MCP side is awaiting — exactly the production interleaving.
    let listed = try await store.listRequests()
    #expect(listed == [request])
    try await store.respond(RespondChoicePayload(id: "q-1", index: 1))
    let outcome = await requester.awaitResponse(id: "q-1", timeout: 2, pollInterval: 0.02)

    let result = askChoiceResult(outcome: outcome, choices: request.choices)
    #expect(!result.isError)
    let parsed = try parse(result.text)
    #expect(parsed["selected"] as? String == "right")
    #expect(parsed["index"] as? Int == 1)
    // The answered request left the queue — the card never re-asks it.
    #expect(try await store.listRequests().isEmpty)
}

@Test func anUnansweredQuestionTimesOutIntoTheErrorTextAndWithdraws() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-ask-choice-timeout-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let requester = makeChoicesRequester(root: root)
    let store = makeChoicesStore(root: root)
    let request = ChoiceRequest(
        id: "q-void", sessionID: nil, question: "Anyone there?",
        choices: ["yes", "no"], requestedAt: Date()
    )

    try await requester.submit(request)
    let outcome = await requester.awaitResponse(id: "q-void", timeout: 0.1, pollInterval: 0.02)
    // main.swift withdraws on timeout so the GUI card drops the request.
    await requester.withdraw(id: "q-void")

    #expect(outcome == .timedOut)
    #expect(askChoiceResult(outcome: outcome, choices: request.choices).isError)
    #expect(try await store.listRequests().isEmpty)
}
