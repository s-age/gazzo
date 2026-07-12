import Foundation
import Contract
import Infrastructure
import MCP

// The ask_permission tool, factored around a stdio-free core: `main.swift`
// owns the transport and the queue I/O; everything here — the advertised
// schema, the argument decode, and the verdict → result-JSON composition —
// is pure and unit-tested (`Tests/GazzoMCPTests`) without a server.

/// The tool's stable name. With the server registered as `gazzo` in the
/// mcp-config, Claude Code addresses it as `mcp__gazzo__ask_permission`
/// (`--permission-prompt-tool`'s naming rule).
package let askPermissionToolName = "ask_permission"

/// How long one `ask_permission` call waits for the GUI's verdict before
/// denying. Five minutes: long enough to notice a dialog on another desktop,
/// bounded so an unattended headless run always terminates — a GUI the user
/// may not be watching needs more slack than a typical CLI prompt. Must stay
/// under `PermissionsQueueStore.staleAfter` so the sweep can never eat a
/// request a live call still waits on.
package let askPermissionTimeout: TimeInterval = 300

/// The response-poll cadence: 100ms — a stat every poll, cheap.
package let askPermissionPollInterval: TimeInterval = 0.1

/// The tool definition advertised in `tools/list`. Schema per Claude Code's
/// `--permission-prompt-tool` calling convention: `tool_name` + `input`,
/// plus the optional `tool_use_id` Claude Code also sends (accepted,
/// unused).
package func askPermissionToolDefinition() -> Tool {
    Tool(
        name: askPermissionToolName,
        description: "Ask the gazzo user whether to allow a tool call. "
            + "Called by Claude Code when it needs permission to use a tool in headless (-p) mode; "
            + "the decision is made in the gazzo GUI.",
        inputSchema: [
            "type": "object",
            "properties": .object([
                "tool_name": .object([
                    "type": "string",
                    "description": "The tool Claude Code wants to run.",
                ]),
                "input": .object([
                    "type": "object",
                    "description": "The tool call's input, verbatim.",
                ]),
                "tool_use_id": .object([
                    "type": "string",
                    "description": "The originating tool_use block's id, when known.",
                ]),
            ]),
            "required": .array([.string("tool_name"), .string("input")]),
        ]
    )
}

/// A malformed `tools/call` — surfaced to the model as an `isError` text
/// result (never a protocol failure).
package struct AskPermissionArgumentError: Error, CustomStringConvertible {
    package let description: String

    package init(_ description: String) {
        self.description = description
    }
}

/// One decoded `ask_permission` call: the tool name plus its input
/// re-serialized as stable JSON text (what travels into `PermissionRequest`
/// and, on allow, back out as `updatedInput`).
package struct AskPermissionCall: Sendable, Equatable {
    package let toolName: String
    package let inputJSON: String

    package init(arguments: [String: Value]) throws {
        guard let name = arguments["tool_name"]?.stringValue, !name.isEmpty else {
            throw AskPermissionArgumentError("ask_permission requires a string tool_name argument")
        }
        toolName = name
        // `input` is required by the schema, but a missing/null one decodes
        // as an empty object rather than failing — denying a prompt over a
        // pedantic schema violation would wedge the whole run.
        let input = arguments["input"] ?? .object([:])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        inputJSON = String(data: (try? encoder.encode(input)) ?? Data("{}".utf8), encoding: .utf8) ?? "{}"
    }
}

/// The decision core: compose the JSON text Claude Code's
/// `--permission-prompt-tool` contract expects from what the queue observed.
/// Shapes:
/// - allow  → `{"behavior":"allow","updatedInput":<the original input>}`
///   (plain approval — edit-then-allow is out of scope, so `updatedInput`
///   always echoes the input verbatim);
/// - deny   → `{"behavior":"deny","message":"…"}` with the response's
///   message (falling back to the store's standard wording);
/// - `.malformed` / `.timedOut` → deny with a diagnosis. Fail-closed: every
///   path that isn't an explicit allow is a deny.
package func askPermissionResultJSON(
    outcome: PermissionResponseOutcome, inputJSON: String
) -> String {
    switch outcome {
    case .responded(let response):
        switch response.behavior {
        case .allow:
            let parsed = (try? JSONSerialization.jsonObject(with: Data(inputJSON.utf8)))
                as? [String: Any] ?? [:]
            return serializeResult(["behavior": "allow", "updatedInput": parsed])
        case .deny:
            return askPermissionDenyJSON(
                message: response.message ?? "User denied permission in gazzo."
            )
        }
    case .malformed:
        return askPermissionDenyJSON(message: "Malformed permission response from gazzo — denied.")
    case .timedOut:
        return askPermissionDenyJSON(
            message: "Permission request timed out — no response from the gazzo app "
                + "within \(Int(askPermissionTimeout)) seconds."
        )
    }
}

/// A bare deny result — also the shape for pre-queue failures (a request
/// that could not even be written).
package func askPermissionDenyJSON(message: String) -> String {
    serializeResult(["behavior": "deny", "message": message])
}

private func serializeResult(_ object: [String: Any]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8)
    else {
        // Unreachable for the shapes above; fail closed all the same.
        return #"{"behavior":"deny","message":"gazzo could not serialize the permission result"}"#
    }
    return text
}
