import Foundation
import Contract
import Infrastructure
import MCP

// The ask_choice tool, factored around a stdio-free core exactly like
// `AskPermissionTool`: `main.swift` owns the transport and the queue I/O;
// everything here — the advertised schema, the argument decode, and the
// selection → result composition — is pure and unit-tested
// (`Tests/GazzoMCPTests`) without a server.
//
// Unlike `ask_permission` (which Claude Code calls automatically as the
// `--permission-prompt-tool`), this one is called *by the model* whenever it
// wants to ask the user a multiple-choice question mid-run. The interface:
// `{question, choices}` in, `{"type":"choice","selected":…,
// "index":…}` out. There is no TTY auto-launch or `chat_needed` path here
// (the gazzo GUI is always the answerer), and free-text
// (`{type:"other"}`) is out of scope — one of the given choices always comes
// back, or an `isError` text on timeout/invalid arguments.

/// The tool's stable name. With the server registered as `gazzo` in the
/// mcp-config, the model addresses it as `mcp__gazzo__ask_choice`.
package let askChoiceToolName = "ask_choice"

/// The full `mcp__<server>__<tool>` id under which Claude Code's permission
/// machinery sees an `ask_choice` call — what arrives as `ask_permission`'s
/// `tool_name` when the CLI routes the (non-allowlisted) MCP tool call
/// through the `--permission-prompt-tool`. See `askPermissionAutoAllows`.
package let askChoiceQualifiedToolName = "mcp__gazzo__ask_choice"

/// Whether an `ask_permission` round should be auto-allowed without asking
/// the user: `true` exactly for gazzo's own `ask_choice`. Claude Code treats
/// a non-allowlisted MCP tool like any other tool in headless mode — its call
/// goes through the `--permission-prompt-tool` first — which would otherwise
/// stack a "may I ask a question?" confirmation in front of the question
/// itself (a pointless double prompt: the choice card *is* the user
/// interaction, and the tool is read-only — it can only ever return one of
/// the model's own strings). Deliberately an exact match, not a
/// `mcp__gazzo__` prefix: any future gazzo tool with side effects must earn
/// its own explicit exemption.
package func askPermissionAutoAllows(toolName: String) -> Bool {
    toolName == askChoiceQualifiedToolName
}

/// How long one `ask_choice` call waits for the user's selection before
/// giving up. Deliberately the same window as `ask_permission` (5 min): the
/// blocking topology is identical — a headless child parked on a GUI the
/// user may not be watching. Must stay under `ChoicesQueueStore.staleAfter`
/// so the sweep can never eat a request a live call still waits on.
package let askChoiceTimeout: TimeInterval = askPermissionTimeout

/// The response-poll cadence — same as `ask_permission`'s.
package let askChoicePollInterval: TimeInterval = askPermissionPollInterval

/// The tool definition advertised in `tools/list`. Schema: `question: string`,
/// `choices: string[]` with at least 2 entries. The description promises
/// that the result is always one of the
/// given choices — free-text answers are out of scope, so the model never
/// needs to handle an out-of-band reply.
package func askChoiceToolDefinition() -> Tool {
    Tool(
        name: askChoiceToolName,
        description: "Ask the gazzo user to pick one of several options. "
            + "Presents the question with the choices in the gazzo GUI and waits for the selection. "
            + "Returns {\"type\":\"choice\",\"selected\":<the chosen string>,\"index\":<0-based index>} — "
            + "the selection is always one of the provided choices; there is no free-text answer. "
            + "Use it whenever you need the user to decide between concrete alternatives mid-run.",
        inputSchema: [
            "type": "object",
            "properties": .object([
                "question": .object([
                    "type": "string",
                    "description": "The question to present to the user.",
                ]),
                "choices": .object([
                    "type": "array",
                    "items": .object(["type": "string"]),
                    "minItems": 2,
                    "description": "The available choices (minimum 2, non-empty strings).",
                ]),
            ]),
            "required": .array([.string("question"), .string("choices")]),
        ]
    )
}

/// A malformed `tools/call` — surfaced to the model as an `isError` text
/// result (never a protocol failure), so the model can fix its arguments and
/// retry instead of the whole run tripping over a transport error.
package struct AskChoiceArgumentError: Error, CustomStringConvertible {
    package let description: String

    package init(_ description: String) {
        self.description = description
    }
}

/// One decoded `ask_choice` call: the question plus its choices, validated
/// (non-empty question, at least 2 choices, every choice a non-empty
/// string) — nothing under-specified ever reaches the queue.
package struct AskChoiceCall: Sendable, Equatable {
    package let question: String
    package let choices: [String]

    package init(arguments: [String: Value]) throws {
        guard let question = arguments["question"]?.stringValue,
              !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw AskChoiceArgumentError("ask_choice requires a non-empty string question argument")
        }
        guard let rawChoices = arguments["choices"]?.arrayValue else {
            throw AskChoiceArgumentError("ask_choice requires a choices array argument")
        }
        let choices = rawChoices.map { $0.stringValue }
        guard choices.allSatisfy({ ($0?.isEmpty == false) }) else {
            throw AskChoiceArgumentError("ask_choice requires every choice to be a non-empty string")
        }
        let unwrapped = choices.compactMap { $0 }
        guard unwrapped.count >= 2 else {
            throw AskChoiceArgumentError(
                "ask_choice requires at least 2 choices (got \(unwrapped.count))"
            )
        }
        self.question = question
        self.choices = unwrapped
    }
}

/// One composed tool result: the text content plus whether it travels as an
/// `isError` result. A struct (not a bare String) because — unlike
/// `ask_permission`, where every outcome is a well-formed deny/allow JSON —
/// a choice has no fail-closed verdict: timeouts and garbage become error
/// *texts*, and the flag is part of the contract under test.
package struct AskChoiceToolResult: Sendable, Equatable {
    package let text: String
    package let isError: Bool

    package init(text: String, isError: Bool) {
        self.text = text
        self.isError = isError
    }
}

/// The decision core: compose the tool result from what the queue observed.
/// Shapes:
/// - a selection with a valid index →
///   `{"type":"choice","selected":<choices[index]>,"index":<index>}` text
///   (not an error);
/// - a selection whose index is out of the call's bounds → treated exactly
///   like `.malformed` (never clamped — a garbage index must not silently
///   become a real answer);
/// - `.malformed` / `.timedOut` → a diagnostic `isError` text. There is no
///   deny in a question — "no selection" is the honest failure shape.
package func askChoiceResult(
    outcome: ChoiceResponseOutcome, choices: [String]
) -> AskChoiceToolResult {
    switch outcome {
    case .responded(let response):
        guard choices.indices.contains(response.index) else {
            return AskChoiceToolResult(
                text: "Malformed choice response from gazzo (index \(response.index) is out of "
                    + "range for \(choices.count) choices) — no selection was made.",
                isError: true
            )
        }
        let object: [String: Any] = [
            "type": "choice",
            "selected": choices[response.index],
            "index": response.index,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8)
        else {
            // Unreachable for the shapes above; fail as an error all the same.
            return AskChoiceToolResult(
                text: "gazzo could not serialize the choice result — no selection was made.",
                isError: true
            )
        }
        return AskChoiceToolResult(text: text, isError: false)
    case .malformed:
        return AskChoiceToolResult(
            text: "Malformed choice response from gazzo — no selection was made.",
            isError: true
        )
    case .timedOut:
        return AskChoiceToolResult(
            text: "ask_choice timed out — no selection was made in the gazzo app within "
                + "\(Int(askChoiceTimeout)) seconds.",
            isError: true
        )
    }
}
