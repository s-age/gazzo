import Contract

/// The Compute module's catalog — the single self-descriptive index of what this
/// computational layer does. Stateless structs (`package init() {}`, no stored
/// dependencies) so `Driver` can default them; pure and deterministic given
/// their payloads. Format knowledge (Claude Code's jsonl schema, the `claude -p`
/// stream-json schema) is confined to this module.
///
/// Each device's operations live in its own file (`HistoryCompute.swift` —
/// jsonl summarize/parseConversation/match; `StreamCompute.swift` — stream-json
/// parseEvent; `AgentCompute.swift` — the agent sagas' cwd/model decisions and
/// `SessionMeta` compositions; `SessionsCompute.swift` — the Sessions
/// pipelines' delete/hydration verdicts, rename composition, and windowed-pair
/// resolves; `SearchCompute.swift` — the cross-catalog search's merge;
/// `FileMentionCompute.swift` — the composer's `@`-mention fuzzy scoring;
/// `SubagentCompute.swift` — subagent meta.json decoding + the known-vs-listed
/// diff).

package struct HistoryCompute: HistoryComputing {
    package init() {}
}

package struct StreamCompute: StreamComputing {
    package init() {}
}

package struct AgentCompute: AgentComputing {
    package init() {}
}

package struct SessionsCompute: SessionsComputing {
    package init() {}
}

package struct SearchCompute: SearchComputing {
    package init() {}
}

package struct FileMentionCompute: FileMentionComputing {
    package init() {}
}

package struct SubagentCompute: SubagentComputing {
    package init() {}
}
