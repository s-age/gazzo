import Foundation

// MARK: - Subagent detection
//
// A parent session's Agent/Task tool launches a subagent, which Claude Code
// records under `~/.claude/projects/<slug>/<sessionId>/subagents/`:
//
//   <sessionId>/
//   ├── subagents/
//   │   ├── agent-<agentId>.jsonl         # the subagent's own transcript
//   │   └── agent-<agentId>.meta.json     # written first (temp+rename), never rewritten
//   └── tool-results/                     # out of scope here
//
// `agent-<agentId>.meta.json` is written via an atomic temp+rename (observed
// live, 2026-07-05) — the final name is only ever seen once fully written, so
// listing it is torn-read-safe PROVIDED the enumeration filter is an exact
// suffix match (`hasSuffix(".meta.json")`, never `hasPrefix`/`contains` —
// those would also catch the `.meta.json.tmp.<random>` intermediate name).
// This is Claude Code's own write strategy, not something gazzo controls —
// `ClaudeHistoryStore`'s subagent listing comments this as the load-bearing,
// externally-owned assumption it is.

/// A lightweight pointer to one `agent-<agentId>.meta.json` file — path + stat
/// only, no contents (the `SessionFileRef` shape, applied to subagent meta
/// files). What `Infrastructure.Subagent.listSubagents` returns.
package struct SubagentFileRef: Sendable, Equatable, Identifiable {
    package var id: String { agentID }
    /// The subagent's own id — recovered from the `agent-<agentId>.meta.json`
    /// filename, never from the file's contents (the content carries no id).
    package let agentID: String
    /// Absolute path of the `.meta.json` file.
    package let metaPath: String
    /// The file's modification date, from stat — the enumeration order's sort
    /// key (`Compute.Subagent.diffSubagents` sorts by this, ascending).
    package let modifiedAt: Date

    package init(agentID: String, metaPath: String, modifiedAt: Date) {
        self.agentID = agentID
        self.metaPath = metaPath
        self.modifiedAt = modifiedAt
    }
}

/// One detected subagent — the decoded contents of its `meta.json` plus the
/// context only the caller (which session's `subagents/` was listed) knows.
/// Immutable once decoded: meta.json is write-once, never rewritten by Claude
/// Code after its initial temp+rename.
package struct SubagentMeta: Sendable, Equatable, Identifiable {
    package var id: String { agentID }
    package let agentID: String
    /// Which parent session's `subagents/` directory this was detected under
    /// — `SubagentsState.bySession`'s key. Not part of meta.json's own
    /// content; supplied by the caller that resolved the directory.
    package let parentSessionID: SessionID
    /// `meta.json`'s `agentType` field (e.g. "general-purpose").
    package let agentType: String
    /// `meta.json`'s `description` field — the tab-name candidate rendered
    /// elsewhere.
    package let description: String
    /// `meta.json`'s `toolUseId` field — the parent jsonl's `Agent`/`Task`
    /// `tool_use.id` this subagent answers (the parent/child join key).
    package let toolUseID: String
    /// `meta.json`'s `spawnDepth` field (`0` for a direct child of the
    /// parent session; `>= 2` grandchildren land flat in the same
    /// `subagents/` directory, per the investigation).
    package let spawnDepth: Int
    /// The subagent's own transcript path (`agent-<agentId>.jsonl`, the
    /// sibling of the `.meta.json` this was decoded from) — derived, not
    /// read from meta.json's content.
    package let transcriptPath: String

    package init(
        agentID: String,
        parentSessionID: SessionID,
        agentType: String,
        description: String,
        toolUseID: String,
        spawnDepth: Int,
        transcriptPath: String
    ) {
        self.agentID = agentID
        self.parentSessionID = parentSessionID
        self.agentType = agentType
        self.description = description
        self.toolUseID = toolUseID
        self.spawnDepth = spawnDepth
        self.transcriptPath = transcriptPath
    }
}

/// Whether a detected subagent is still (presumably) running or has finished
/// — the ONE fact detection alone can classify (completion is only
/// provable from the parent jsonl's `task-notification` tool_result; see
/// `SubagentsState`'s doc). Deliberately minimal: a future extension may add
/// failure-shaped cases when it owns the `.running` → `.done` transition.
package enum SubagentRunStatus: Sendable, Equatable {
    /// Detected while the parent session was `.streaming` — presumed still
    /// running (2/3 owns turning this into `.done` on the matching
    /// task-notification).
    case running
    /// Detected while the parent session was NOT `.streaming` — the parent
    /// can only run a subagent while it is itself alive, so a subagent first
    /// seen under an already-settled parent is provably already finished.
    case done
}
