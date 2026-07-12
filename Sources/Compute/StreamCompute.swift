import Foundation
import Contract

// MARK: - StreamCompute — `claude -p` stream-json decoding
//
// Format knowledge for `claude -p --output-format stream-json --verbose` lives
// HERE and nowhere else. One line = one JSON event; the shapes this decoder
// reacts to (captured 2026-07, `Tests/ComputeTests/Fixtures/stream-start.jsonl`):
//
//   { "type": "system", "subtype": "init", "session_id": …, "model": …, "cwd": …,
//     "mcp_servers": [{"name": …, "status": "connected"|"failed"}], … }
//   { "type": "assistant", "message": { "content": [block], "usage": {…} }, "session_id": …, … }
//   blocks: { "type": "text", "text": … } | { "type": "tool_use", "id": …, "name": …, "input": {…} }
//         | { "type": "thinking", "thinking": …, "signature": … }  (text kept, signature dropped)
//   { "type": "user", "message": { "content": [{ "type": "tool_result", "tool_use_id": …, … }] }, … }
//   { "type": "result", "subtype": "success"|…, "is_error": …, "result": …, "usage": {…}, "total_cost_usd": … }
//
// (The tool_use / tool_result *block* schema is shared with the jsonl format —
// decoded by `ToolUseDecoding`, not here.) Everything else — `system` subtypes
// like `thinking_tokens`, `rate_limit_event`, unparsable lines, future drift —
// decodes to `.unknown`: the stream loop must tolerate drift, never throw over it.

// MARK: - The stream loop's decisions
//
// Pure leaves behind `Callable.Compute.Stream.*` — the loop's verdict stage
// calls `loopVerdict` once per line, its effect stage calls the warning /
// reason composers, and Circuit only translates the returned data into flow
// ("Compute decides, Circuit translates" — arch-circuit.md).

extension StreamCompute {
    /// The name gazzo's per-session `--mcp-config` registers its permission
    /// server under (the `mcp__gazzo__ask_permission` tool id hangs off it) —
    /// what the init handshake's `mcp_servers` report calls it back.
    private static let gazzoMCPServerName = "gazzo"

    package func loopVerdict(_ update: StreamLoopUpdate) -> AgentResult? {
        switch update.signal {
        case .event(.result(let result)):
            return AgentResult(
                sessionID: update.cursor.sessionID,
                status: result.isError ? .failed(reason: result.text) : .done(result.usage)
            )
        case .ended(let exitCode, let stderr):
            // Reached only when the stream ends *without* a result event
            // (crash, kill, spawn-time CLI error) — a result verdict aborts
            // before EOF is ever read.
            let status: RunStatus
            if exitCode == 0, update.cursor.sawEvent {
                status = .done(nil)
            } else if exitCode == 0 {
                status = .failed(reason: Self.endedReason("claude exited before streaming any event", stderr: stderr))
            } else {
                status = .failed(reason: Self.endedReason("claude exited with code \(exitCode)", stderr: stderr))
            }
            return AgentResult(sessionID: update.cursor.sessionID, status: status)
        case .event:
            return nil
        }
    }

    package func mcpServerFailureWarning(_ payload: MCPServerWarningComputePayload) -> String? {
        guard let server = payload.handshake.mcpServers.first(where: { $0.name == Self.gazzoMCPServerName }),
              server.status == "failed"
        else { return nil }
        return "The permission-prompt server (GazzoMCP) failed to connect (status: \(server.status)) — "
            + "session \(payload.sessionID) will run without permission prompts (requests are auto-denied)."
    }

    package func enrichedFailureReason(_ payload: EnrichedReasonComputePayload) -> String {
        guard let verdictReason = payload.verdictReason else { return payload.apiReason }
        return "\(payload.apiReason) — \(verdictReason)"
    }

    /// A failure reason for an end-of-stream verdict: the headline, plus the
    /// raw stderr tail when the child left one (the actual diagnosis — the
    /// headline alone is just "it died").
    private static func endedReason(_ headline: String, stderr: String?) -> String {
        guard let stderr, !stderr.isEmpty else { return headline }
        return "\(headline): \(stderr)"
    }
}

extension StreamCompute {
    package func parseEvent(_ line: String) -> StreamEvent {
        guard let data = line.data(using: .utf8),
              let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = event["type"] as? String
        else { return .unknown } // unparsable line — tolerated, never thrown
        switch type {
        case "system":
            guard event["subtype"] as? String == "init",
                  let sessionID = event["session_id"] as? String
            else { return .unknown } // thinking_tokens & friends — noise
            return .initialized(StreamInit(
                claudeSessionID: sessionID,
                model: event["model"] as? String,
                mcpServers: Self.mcpServers(of: event)
            ))
        case "assistant":
            guard let message = event["message"] as? [String: Any],
                  let blocks = message["content"] as? [[String: Any]]
            else { return .unknown }
            let (text, toolUses, thinking) = Self.renderableContent(of: blocks)
            // A message with no renderable block at all is not a turn. A
            // thinking-only message IS one — hidden by default, but the
            // thought must exist for the Thoughts toggle to reveal.
            guard !text.isEmpty || !toolUses.isEmpty || !thinking.isEmpty else { return .unknown }
            // No timestamp on stream lines — mint arrival time (the sanctioned
            // Date()-at-creation exception). `message.usage` is this one API
            // call's own reading (prompt-side counts are stable mid-stream;
            // only `output_tokens` lags) — NOT the `result` event's usage,
            // which sums every call the invocation made and would inflate the
            // context gauge several-fold on a multi-turn run.
            // The event's own `uuid` rides along as the rewind (fork) anchor
            // — same provenance as the jsonl record's (Claude Code writes the
            // identical uuid to both); absent on drift: tolerated.
            return .assistant(Turn(
                role: .assistant,
                text: text,
                timestamp: Date(),
                toolUses: toolUses,
                thinking: thinking,
                usage: Self.usage(of: message, model: message["model"] as? String),
                sourceUUID: event["uuid"] as? String,
                // One stream event per content block — blocks of one API call
                // share this id (see Turn.messageID).
                messageID: message["id"] as? String
            ))
        case "user":
            // Two `user` shapes the loop reacts to: tool_result echoes
            // (`message.content` is a block array), and a subagent's
            // task-notification (`message.content` is a plain string tagged
            // `origin.kind == "task-notification"`, a live-tail
            // optimization). Anything else user-shaped is noise.
            guard let message = event["message"] as? [String: Any] else { return .unknown }
            if let content = message["content"] as? String {
                guard let toolUseID = Self.taskNotificationToolUseID(content: content, origin: event["origin"] as? [String: Any])
                else { return .unknown }
                return .taskNotification(toolUseID: toolUseID)
            }
            guard let blocks = message["content"] as? [[String: Any]] else { return .unknown }
            let updates = ToolUseDecoding.resultUpdates(of: blocks)
            guard !updates.isEmpty else { return .unknown }
            return .toolResults(updates)
        case "result":
            // The result line has no top-level model; its `modelUsage` dict is
            // keyed by the model id(s) that served the run — sorted first key
            // for determinism (a fallback run can list two).
            let model = (event["modelUsage"] as? [String: Any])?.keys.sorted().first
            return .result(StreamResult(
                isError: event["is_error"] as? Bool ?? (event["subtype"] as? String != "success"),
                text: event["result"] as? String,
                usage: Self.usage(of: event, model: model),
                totalCostUSD: event["total_cost_usd"] as? Double
            ))
        default:
            return .unknown // rate_limit_event, system noise, drift
        }
    }

    // MARK: - Private decoding

    /// The renderable part of an assistant message's block array: text blocks
    /// joined, tool_use blocks summarized, thinking blocks kept as raw text
    /// (signature dropped), other blocks skipped.
    private static func renderableContent(
        of blocks: [[String: Any]]
    ) -> (text: String, toolUses: [ToolUseSummary], thinking: [String]) {
        var parts: [String] = []
        var toolUses: [ToolUseSummary] = []
        var thinking: [String] = []
        for block in blocks {
            switch block["type"] as? String {
            case "text":
                if let text = block["text"] as? String, !text.isEmpty { parts.append(text) }
            case "tool_use":
                toolUses.append(ToolUseDecoding.summary(ofToolUseBlock: block))
            case "thinking":
                if let thought = block["thinking"] as? String, !thought.isEmpty { thinking.append(thought) }
            default:
                break // images — not rendered
            }
        }
        return (parts.joined(separator: "\n"), toolUses, thinking)
    }

    /// The init event's `mcp_servers` array (`[{"name": …, "status": …}]`) —
    /// the CLI's own report of which `--mcp-config` servers connected. Empty
    /// when absent or malformed (old CLI, no config passed) — never a decode
    /// failure; entries without both fields are skipped as drift.
    private static func mcpServers(of event: [String: Any]) -> [MCPServerStatus] {
        guard let servers = event["mcp_servers"] as? [[String: Any]] else { return [] }
        return servers.compactMap { server in
            guard let name = server["name"] as? String,
                  let status = server["status"] as? String
            else { return nil }
            return MCPServerStatus(name: name, status: status)
        }
    }

    /// A `user` line's `tool-use-id`, only for a genuine task-notification
    /// (`origin.kind == "task-notification"`) — `nil` on any shape mismatch,
    /// same tolerance-of-drift rule as every other case here. Duplicated
    /// (rather than shared) with `SubagentCompute`'s own tag scan: this
    /// decodes a `claude -p` stream-json line, that a native jsonl line — two
    /// different data sources that happen to echo the same tag shape, the
    /// same "two implementations, cross-referenced" precedent arch-circuit.md
    /// documents for name-matching vs content-matching.
    private static func taskNotificationToolUseID(content: String, origin: [String: Any]?) -> String? {
        guard origin?["kind"] as? String == "task-notification",
              let open = content.range(of: "<tool-use-id>"),
              let close = content.range(of: "</tool-use-id>"),
              open.upperBound <= close.lowerBound
        else { return nil }
        return String(content[open.upperBound..<close.lowerBound])
    }

    /// Reads one event's `usage` object, given the model id that already
    /// resolved for that event (an assistant message carries its own
    /// top-level `model`; a `result` event does not — see the call site).
    private static func usage(of event: [String: Any], model: String?) -> TurnUsage? {
        guard let usage = event["usage"] as? [String: Any] else { return nil }
        let input = usage["input_tokens"] as? Int ?? 0
        let output = usage["output_tokens"] as? Int ?? 0
        let cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
        let cacheCreation = usage["cache_creation_input_tokens"] as? Int ?? 0
        guard input > 0 || output > 0 || cacheRead > 0 || cacheCreation > 0 else { return nil }
        return TurnUsage(
            inputTokens: input,
            outputTokens: output,
            cacheReadTokens: cacheRead,
            cacheCreationTokens: cacheCreation,
            model: model
        )
    }
}
