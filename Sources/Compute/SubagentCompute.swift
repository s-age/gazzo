import Foundation
import Contract

// MARK: - SubagentCompute — meta.json decoding + the known-vs-listed diff
//
// Format knowledge for `agent-<agentId>.meta.json` lives HERE. The shape this
// decoder understands (captured live, Claude Code v2.1.201, 2026-07-05):
//
//   { "agentType": "...", "description": "...", "toolUseId": "...", "spawnDepth": 0 }
//
// `spawnDepth` degrades to `0` on drift/absence (grandchildren carry `>= 2`,
// but a missing field on an otherwise-decodable file should not sink the
// whole entry). Any other decode failure (unreadable JSON, missing
// `agentType`/`description`/`toolUseId`) returns `nil` — skipped by the
// caller, never thrown, mirroring `HistoryCompute`'s tolerance of format
// drift.
//
// MARK: - task-notification lines
//
// The shape a completed subagent's `Agent`/`Task` tool_use answers with, in
// the PARENT's own jsonl (captured live, Claude Code v2.1.183+, 2026-07):
//
//   { "type": "user", "message": { "content": "<task-notification>\n<tool-use-id>toolu_…</tool-use-id>\n…</task-notification>" },
//     "origin": { "kind": "task-notification" }, … }
//
// `message.content` is a plain STRING here (unlike the tool_result array
// shape `HistoryCompute`'s own tracked parse reacts to) — the `tool-use-id`
// is an XML-ish tag inside it, not a JSON field, so it is pulled out with a
// tag scan rather than another `JSONSerialization` walk.

extension SubagentCompute {
    package func decodeMeta(_ payload: DecodeSubagentMetaPayload) -> SubagentMeta? {
        guard let json = (try? JSONSerialization.jsonObject(with: payload.data)) as? [String: Any],
              let agentType = json["agentType"] as? String,
              let description = json["description"] as? String,
              let toolUseID = json["toolUseId"] as? String
        else { return nil }
        let spawnDepth = json["spawnDepth"] as? Int ?? 0
        return SubagentMeta(
            agentID: payload.ref.agentID,
            parentSessionID: payload.parentSessionID,
            agentType: agentType,
            description: description,
            toolUseID: toolUseID,
            spawnDepth: spawnDepth,
            transcriptPath: Self.transcriptPath(forMetaPath: payload.ref.metaPath)
        )
    }

    /// Known-vs-listed diff: entries whose `agentID` isn't already in
    /// `payload.known`, sorted `modifiedAt` ascending with `agentID` as the
    /// tiebreak — the ONE place this ordering is guaranteed (the
    /// enumeration-order sort key), so a single debounced event surfacing
    /// several new files at once still publishes deterministically
    /// regardless of `FileManager`'s own enumeration order.
    package func diffSubagents(_ payload: DiffSubagentsPayload) -> [SubagentFileRef] {
        let knownIDs = Set(payload.known.map(\.agentID))
        return payload.entries
            .filter { !knownIDs.contains($0.agentID) }
            .sorted { lhs, rhs in
                lhs.modifiedAt == rhs.modifiedAt ? lhs.agentID < rhs.agentID : lhs.modifiedAt < rhs.modifiedAt
            }
    }

    /// The task-notification scan: `payload.lines` shaped as a
    /// task-notification (see the file header) are matched against
    /// `payload.subagents` by `toolUseID`, returning the matched agentIDs.
    /// Pure translation-friendly data (`[String]`, not a `Verb`) — Circuit
    /// only writes `SubagentsState.runStatus[agentID] = .done` for each.
    package func detectCompletions(_ payload: DetectSubagentCompletionsPayload) -> [String] {
        guard !payload.subagents.isEmpty else { return [] }
        let agentIDByToolUseID = Dictionary(
            payload.subagents.map { ($0.toolUseID, $0.agentID) },
            uniquingKeysWith: { first, _ in first }
        )
        var matched: [String] = []
        for line in payload.lines {
            guard let toolUseID = Self.taskNotificationToolUseID(inLine: line),
                  let agentID = agentIDByToolUseID[toolUseID]
            else { continue }
            matched.append(agentID)
        }
        return matched
    }

    // MARK: - Private

    /// `agent-<id>.meta.json` → `agent-<id>.jsonl` (the sibling transcript,
    /// same directory). Falls back to the meta path itself on an
    /// unexpectedly-shaped input (defensive; every real ref this is called
    /// with came from `ClaudeHistoryStore`'s own strict-suffix listing).
    private static func transcriptPath(forMetaPath metaPath: String) -> String {
        guard metaPath.hasSuffix(".meta.json") else { return metaPath }
        return String(metaPath.dropLast(".meta.json".count)) + ".jsonl"
    }

    /// One line's `tool-use-id`, only for a genuine task-notification line —
    /// `nil` on any decode failure or shape mismatch (unparsable JSON, not a
    /// `user`/task-notification line, no `content` string, no matching tag
    /// pair), mirroring every other decoder here's tolerance of drift.
    private static func taskNotificationToolUseID(inLine line: String) -> String? {
        guard let data = line.data(using: .utf8),
              let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              event["type"] as? String == "user",
              (event["origin"] as? [String: Any])?["kind"] as? String == "task-notification",
              let message = event["message"] as? [String: Any],
              let content = message["content"] as? String
        else { return nil }
        return Self.tag("tool-use-id", in: content)
    }

    /// Pulls `<tag>…</tag>`'s inner text out of `text` — `nil` if either
    /// delimiter is missing or the tags are out of order.
    private static func tag(_ name: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(name)>"), let close = text.range(of: "</\(name)>"),
              open.upperBound <= close.lowerBound
        else { return nil }
        return String(text[open.upperBound..<close.lowerBound])
    }
}
