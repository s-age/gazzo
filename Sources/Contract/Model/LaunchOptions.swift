import Foundation

// MARK: - Launch options
//
// The optional `claude -p` start-time flags the new-session setup card
// collects (allowed tools / system prompt / permission mode / effort /
// budget / extra directories). One DTO rather than loose payload fields
// because these are *per-invocation* flags with session-lifetime intent:
// start persists them on the managed record (`SessionMeta.launchOptions`)
// and resume/rewind re-apply them on every subsequent spawn — without the
// re-apply, a session's behavior would silently change after its first run.

/// The `claude --effort` levels, raw values verbatim per the CLI's help
/// (`claude 2.1.199`). `nil` in `LaunchOptions` omits the flag (CLI default).
package enum EffortLevel: String, Sendable, Equatable, Codable, CaseIterable {
    case low
    case medium
    case high
    case xhigh
    case max
}

/// The optional start-time flags for one session, persisted with the managed
/// record and re-applied on resume/rewind. Every field defaults to "omit the
/// flag" — an all-default value (`isEmpty`) is persisted as `nil`.
package struct LaunchOptions: Sendable, Equatable, Codable {
    /// `--allowed-tools` — tool names/patterns (e.g. `Bash(git *)`), joined
    /// by comma into one argument at spawn.
    package var allowedTools: [String]
    /// `--disallowed-tools` — same shape as `allowedTools`.
    package var disallowedTools: [String]
    /// The system-prompt text; `nil` omits both flags. Which flag it becomes
    /// is `replaceSystemPrompt`'s call.
    package var systemPrompt: String?
    /// `false` (default) appends (`--append-system-prompt` — the default
    /// system prompt, CLAUDE.md discovery etc. stay intact); `true` replaces
    /// wholesale (`--system-prompt`). Replacement is destructive enough that
    /// the setup card gates it behind an explicit toggle.
    package var replaceSystemPrompt: Bool
    /// `--add-dir` — additional directories the agent may touch, one flag
    /// per directory at spawn.
    package var addDirs: [String]
    /// `--permission-mode`; `nil` omits the flag (CLI default). Lives here —
    /// not as a standalone payload field — so resume re-applies it like
    /// every other launch option (the standalone `SpawnSpec.permissionMode`
    /// it replaced was passed as `nil` by resume/rewind, silently dropping
    /// the mode after the first run).
    package var permissionMode: PermissionMode?
    /// `--effort`; `nil` omits the flag (CLI default).
    package var effort: EffortLevel?
    /// `--max-budget-usd` (a `-p`-only flag); `nil` omits it.
    package var maxBudgetUSD: Double?

    package init(
        allowedTools: [String] = [],
        disallowedTools: [String] = [],
        systemPrompt: String? = nil,
        replaceSystemPrompt: Bool = false,
        addDirs: [String] = [],
        permissionMode: PermissionMode? = nil,
        effort: EffortLevel? = nil,
        maxBudgetUSD: Double? = nil
    ) {
        self.allowedTools = allowedTools
        self.disallowedTools = disallowedTools
        self.systemPrompt = systemPrompt
        self.replaceSystemPrompt = replaceSystemPrompt
        self.addDirs = addDirs
        self.permissionMode = permissionMode
        self.effort = effort
        self.maxBudgetUSD = maxBudgetUSD
    }

    /// Whether every field is at its "omit the flag" default — the persist
    /// step stores `nil` instead of an empty value so old and new records
    /// read the same. `replaceSystemPrompt` is deliberately not consulted:
    /// with no `systemPrompt` text it changes nothing.
    package var isEmpty: Bool {
        allowedTools.isEmpty && disallowedTools.isEmpty
            && systemPrompt == nil && addDirs.isEmpty
            && permissionMode == nil && effort == nil && maxBudgetUSD == nil
    }
}

/// The built-in tool names the setup card's allowed/disallowed-tools fields
/// offer as completion candidates. A plain list, injected into
/// `ComposerViewModel` as `toolCatalog:` with this as the default — the
/// settings tools tab replaces the injection (with `effective(userTools:)`
/// over `SettingsState`), not this constant, so nothing else may read
/// `builtin` directly. Free-form entries (patterns like `Bash(git *)`, MCP
/// tool ids) are always allowed on top.
package enum ToolCatalog {
    package static let builtin: [String] = [
        "Bash", "Edit", "Write", "Read", "Glob", "Grep",
        "NotebookEdit", "WebFetch", "WebSearch", "Task", "TodoWrite",
    ]

    /// The catalog the token fields actually offer: the builtins, then the
    /// settings tools tab's user additions (`GazzoSettings.userTools`) in
    /// their stored order, first occurrence winning on duplicates — adding a
    /// builtin's name again must not double its completion row. Pure
    /// derivation, `ModelCatalog.effective(_:)`'s tools twin.
    package static func effective(userTools: [String]) -> [String] {
        var seen = Set(builtin)
        var catalog = builtin
        for tool in userTools where seen.insert(tool).inserted {
            catalog.append(tool)
        }
        return catalog
    }
}
