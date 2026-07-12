import Foundation
import Testing
import Contract
import Infrastructure
import MCP
@testable import GazzoMCP

// MARK: - Helpers
//
// The tool's result is JSON *text*; assertions parse it back rather than
// string-compare, so key order / whitespace never matter.

private func parse(_ json: String) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
    return try #require(object as? [String: Any])
}

// MARK: - Argument decode (the tools/call → PermissionRequest edge)

@Test func aCallDecodesToolNameAndReserializesTheInputObject() throws {
    let call = try AskPermissionCall(arguments: [
        "tool_name": .string("Bash"),
        "input": .object(["command": .string("ls -la"), "timeout": .int(5)]),
        "tool_use_id": .string("toolu_123"),  // accepted, unused
    ])

    #expect(call.toolName == "Bash")
    let input = try parse(call.inputJSON)
    #expect(input["command"] as? String == "ls -la")
    #expect(input["timeout"] as? Int == 5)
}

@Test func aMissingOrEmptyToolNameThrows() {
    #expect(throws: AskPermissionArgumentError.self) {
        _ = try AskPermissionCall(arguments: ["input": .object([:])])
    }
    #expect(throws: AskPermissionArgumentError.self) {
        _ = try AskPermissionCall(arguments: ["tool_name": .string("")])
    }
}

@Test func aMissingInputDecodesAsAnEmptyObjectRatherThanFailing() throws {
    let call = try AskPermissionCall(arguments: ["tool_name": .string("Bash")])
    #expect(try parse(call.inputJSON).isEmpty)
}

// MARK: - Result JSON (Claude Code's --permission-prompt-tool contract)

@Test func anAllowEchoesTheOriginalInputAsUpdatedInput() throws {
    let json = askPermissionResultJSON(
        outcome: .responded(PermissionResponse(behavior: .allow)),
        inputJSON: #"{"command":"ls","description":"list"}"#
    )

    let result = try parse(json)
    #expect(result["behavior"] as? String == "allow")
    let updated = try #require(result["updatedInput"] as? [String: Any])
    #expect(updated["command"] as? String == "ls")
    #expect(updated["description"] as? String == "list")
    #expect(result["message"] == nil)
}

@Test func anAllowWithUnparseableInputFallsBackToAnEmptyUpdatedInput() throws {
    let json = askPermissionResultJSON(
        outcome: .responded(PermissionResponse(behavior: .allow)),
        inputJSON: "not json"
    )

    let result = try parse(json)
    #expect(result["behavior"] as? String == "allow")
    #expect((result["updatedInput"] as? [String: Any])?.isEmpty == true)
}

@Test func aDenyCarriesTheResponsesMessage() throws {
    let json = askPermissionResultJSON(
        outcome: .responded(PermissionResponse(behavior: .deny, message: "User denied permission in gazzo.")),
        inputJSON: "{}"
    )

    let result = try parse(json)
    #expect(result["behavior"] as? String == "deny")
    #expect(result["message"] as? String == "User denied permission in gazzo.")
    #expect(result["updatedInput"] == nil)
}

@Test func aDenyWithNoMessageGetsTheDefaultWording() throws {
    let json = askPermissionResultJSON(
        outcome: .responded(PermissionResponse(behavior: .deny, message: nil)),
        inputJSON: "{}"
    )

    let result = try parse(json)
    #expect(result["behavior"] as? String == "deny")
    #expect((result["message"] as? String)?.isEmpty == false)
}

// MARK: - Fail-closed: everything that isn't an explicit allow is a deny

@Test func aTimeoutDeniesWithADiagnosis() throws {
    let result = try parse(askPermissionResultJSON(outcome: .timedOut, inputJSON: "{}"))
    #expect(result["behavior"] as? String == "deny")
    #expect((result["message"] as? String)?.contains("timed out") == true)
}

@Test func aMalformedResponseDenies() throws {
    let result = try parse(askPermissionResultJSON(outcome: .malformed, inputJSON: "{}"))
    #expect(result["behavior"] as? String == "deny")
    #expect((result["message"] as? String)?.isEmpty == false)
}

// MARK: - Definition invariants

@Test func theAdvertisedToolMatchesThePermissionPromptToolId() {
    // `--permission-prompt-tool mcp__gazzo__ask_permission` = `mcp__<server>__<tool>`:
    // the tool half is this name; the server half is the mcp-config key
    // (asserted against the agent's config in InfrastructureTests).
    #expect(askPermissionToolName == "ask_permission")
    let definition = askPermissionToolDefinition()
    #expect(definition.name == "ask_permission")
}

@Test func theAwaitWindowStaysInsideTheSweepWindow() {
    // A sweep must never eat a request a live ask_permission call still
    // waits on (the queue-side constant is asserted from its own tests too,
    // but the *relationship* is the load-bearing part).
    #expect(askPermissionTimeout < 600)
}
