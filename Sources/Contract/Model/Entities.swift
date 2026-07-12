import Foundation

// MARK: - Model entities
//
// The shared vocabulary's nouns. Scaffold-minimal: each type carries only the
// fields the current buffer states / ports genuinely need; the spy/start/resume
// cards grow them (and add the `…Payload` / `…Return` DTO files) as their
// pipelines land.

/// The identifier of one Claude Code session — the UUID string Claude Code mints
/// for a `~/.claude/projects/<cwd-slug>/<id>.jsonl` file, reused verbatim as the
/// key of the gazzo-managed `~/.gazzo/sessions/<id>.json` record.
package typealias SessionID = String

/// Which slice of `~/.claude/projects` a history operation covers: one
/// project's sessions (keyed by the cwd its sessions ran in) or every project.
package enum HistoryScope: Sendable, Equatable {
    /// Only the sessions of the project whose working directory is this path
    /// (Infrastructure owns the cwd → project-slug mapping).
    case project(String)
    /// Every project directory under the history root.
    case all
}

/// A lightweight pointer to one native session file — path + stat only, no
/// contents. What `Infrastructure.History.list` returns, so the catalog can be
/// sized and sorted without reading a single line.
package struct SessionFileRef: Sendable, Equatable, Identifiable {
    /// The session id — the `.jsonl` file's basename.
    package let id: SessionID
    /// Absolute path of the session file. Stays on the History device axis
    /// (Circuit hands it back to `read`); Presentation never sees it.
    package let path: String
    /// The file's modification date, from stat.
    package let modifiedAt: Date

    package init(id: SessionID, path: String, modifiedAt: Date) {
        self.id = id
        self.path = path
        self.modifiedAt = modifiedAt
    }
}

extension SessionFileRef {
    /// Newest-first ordering by stat mtime — usable before a single line is
    /// read (mirrors `SessionSummary.byModifiedDesc`, the post-parse sibling).
    package static func byModifiedDesc(_ lhs: SessionFileRef, _ rhs: SessionFileRef) -> Bool {
        lhs.modifiedAt > rhs.modifiedAt
    }
}

/// How many sessions one Spy catalog fetch resolves at a time — the initial
/// fetch's cap AND the infinite-scroll page-in's page size. `~/.claude/projects`
/// spans every project directory ever used; without a cap the initial fetch
/// would `read` + `summarize` (Infrastructure.History.read ▶
/// Compute.History.summarize) every session file that ever existed. A
/// Contract constant, not a setting — trimming is by stat mtime, so it costs
/// nothing beyond the listing `Infrastructure.History.list` already did.
package enum SpyCatalog {
    package static let pageSize = 100
}

/// One session file's raw contents: the jsonl lines, still undecoded, plus the
/// ref they came from. Infrastructure reads it, Compute parses it — format
/// knowledge never travels past Compute.
package struct SessionRaw: Sendable, Equatable {
    package let ref: SessionFileRef
    /// The file's lines — one jsonl event per element.
    package let lines: [String]

    package init(ref: SessionFileRef, lines: [String]) {
        self.ref = ref
        self.lines = lines
    }
}

/// One row of the spy browser's catalog: a session known from Claude Code's
/// native storage, listed without materializing its conversation.
package struct SessionSummary: Sendable, Equatable, Identifiable {
    package let id: SessionID
    /// The working directory the session ran in (recovered from the session's
    /// own records — every jsonl event carries its `cwd`).
    package var cwd: String
    /// Last activity, from the session file's stat — what the catalog sorts by.
    package var modifiedAt: Date
    /// How many conversation turns the session holds (user + assistant).
    package var turnCount: Int
    /// The first user prompt — the catalog row's human-readable identity.
    package var firstPrompt: String?
    /// The full model id from the main-chain's last `assistant` record's
    /// `message.model` (`isSidechain` records excluded, `"<synthetic>"`
    /// values skipped) — what `importedMeta` carries onto `SessionMeta.model`
    /// so an imported session keeps the model it actually ran, instead of
    /// falling back to the resume-time default.
    package var lastModel: String?
    /// The raw string of the last-recorded `permissionMode` — either a
    /// dedicated `{"type":"permission-mode", …}` record or the same-named
    /// field on a `user` record, main-chain only, last one wins. Kept as the
    /// unvalidated wire string (values like `"auto"` exist outside gazzo's
    /// `PermissionMode` enum); `importedMeta` is where it gets resolved.
    package var lastPermissionMode: String?

    package init(
        id: SessionID,
        cwd: String,
        modifiedAt: Date,
        turnCount: Int = 0,
        firstPrompt: String? = nil,
        lastModel: String? = nil,
        lastPermissionMode: String? = nil
    ) {
        self.id = id
        self.cwd = cwd
        self.modifiedAt = modifiedAt
        self.turnCount = turnCount
        self.firstPrompt = firstPrompt
        self.lastModel = lastModel
        self.lastPermissionMode = lastPermissionMode
    }
}

extension SessionSummary {
    /// The spy catalog's ordering: most recently modified first. `modifiedAt`
    /// comes from the file's stat — the only activity signal a native session
    /// carries without reading its lines. One comparator for every
    /// `SpyState.summaries` writer (the `SessionMeta.byRecentActivity`
    /// precedent) — the order must never be re-derived differently per call
    /// site.
    package static func byModifiedDesc(_ lhs: SessionSummary, _ rhs: SessionSummary) -> Bool {
        lhs.modifiedAt > rhs.modifiedAt
    }
}

/// One row of the spy search results: a native session whose conversation text
/// matched the query, without materializing the full preview. What
/// `Compute.History.match` returns (`nil` for no match) and
/// `Circuit.Spy.search` sorts into `SpyState.searchHits`.
package struct SearchHit: Sendable, Equatable, Identifiable {
    package let id: SessionID
    /// The working directory the session ran in (same provenance as
    /// `SessionSummary.cwd` — recovered from the session's own records).
    package var cwd: String
    /// Last activity, from the session file's stat — what the results sort by.
    package var modifiedAt: Date
    /// How many conversation turns matched the query.
    package var matchCount: Int
    /// The first matching turn's text, trimmed to a window around the match —
    /// a hit-count/snippet row (no in-place highlighting).
    package var snippet: String

    package init(
        id: SessionID,
        cwd: String,
        modifiedAt: Date,
        matchCount: Int,
        snippet: String
    ) {
        self.id = id
        self.cwd = cwd
        self.modifiedAt = modifiedAt
        self.matchCount = matchCount
        self.snippet = snippet
    }
}

/// One cross-catalog search hit — the unified result row of
/// `Circuit.Search.catalog`, spanning both gazzo-managed sessions (matched by
/// `SessionMeta.name` and/or jsonl content) and unmanaged native ones
/// (content only). `source` is what the results list badges and what decides
/// the selection route: managed → open as a Sessions tab, native → the Spy
/// preview.
package struct CatalogSearchHit: Sendable, Equatable, Identifiable {
    package enum Source: Sendable, Equatable {
        case managed
        case native
    }

    package let id: SessionID
    package let source: Source
    /// The managed record's display name, when it has one — also what a
    /// name-only hit matched. `nil` for native hits and unnamed managed ones.
    package let name: String?
    package let cwd: String
    package let modifiedAt: Date
    /// Content (turn-text) matches. `0` means the hit matched by name alone.
    package let matchCount: Int
    /// The first matching turn's window — or the name, for a name-only hit.
    package let snippet: String

    package init(
        id: SessionID,
        source: Source,
        name: String? = nil,
        cwd: String,
        modifiedAt: Date,
        matchCount: Int,
        snippet: String
    ) {
        self.id = id
        self.source = source
        self.name = name
        self.cwd = cwd
        self.modifiedAt = modifiedAt
        self.matchCount = matchCount
        self.snippet = snippet
    }
}

extension CatalogSearchHit {
    /// Re-derive `source`/`name` against the *current* managed catalog. The
    /// sweep bakes them in at search time, but the catalog moves under the
    /// results (importing a native hit, deleting or renaming a managed one)
    /// — and a stale `source` is not just a wrong badge: it is the wrong
    /// *routing* (a just-imported session would keep landing in the Spy
    /// preview, where it cannot be resumed). Presentation calls this per
    /// read so the list follows the catalog live, without re-running the
    /// sweep.
    ///
    /// A content hit stays a row either way (the jsonl behind it exists
    /// regardless of management). A name-only hit (`matchCount == 0`) only
    /// existed *because* of its managed record — record gone → `nil` drops
    /// the row; record renamed → the snippet (which is the name) follows.
    package func reclassified(against managedByID: [SessionID: SessionMeta]) -> CatalogSearchHit? {
        if let meta = managedByID[id] {
            return CatalogSearchHit(
                id: id,
                source: .managed,
                name: meta.name,
                cwd: cwd,
                modifiedAt: modifiedAt,
                matchCount: matchCount,
                snippet: matchCount == 0 ? (meta.name ?? snippet) : snippet
            )
        }
        guard matchCount > 0 else { return nil }
        return CatalogSearchHit(
            id: id,
            source: .native,
            name: nil,
            cwd: cwd,
            modifiedAt: modifiedAt,
            matchCount: matchCount,
            snippet: snippet
        )
    }
}

/// gazzo-managed session metadata — the persisted shape of one
/// `~/.gazzo/sessions/<id>.json` record (name / labels / model / cwd /
/// lastResumedAt). `Codable` because Infrastructure serializes it verbatim;
/// the later `GazzoMCP` process shares the same on-disk schema.
package struct SessionMeta: Sendable, Equatable, Codable, Identifiable {
    package let id: SessionID
    package var name: String?
    package var labels: [String]
    package var model: String?
    package var cwd: String
    package var lastResumedAt: Date?
    /// The optional start-time flags the session was created with — `nil`
    /// for records predating the field (optional decode keeps them readable)
    /// and for sessions started with every option at its default. Resume and
    /// rewind re-apply this on each spawn — the flags are per-invocation, so
    /// persistence is what gives them session-lifetime meaning.
    package var launchOptions: LaunchOptions?

    package init(
        id: SessionID,
        name: String? = nil,
        labels: [String] = [],
        model: String? = nil,
        cwd: String,
        lastResumedAt: Date? = nil,
        launchOptions: LaunchOptions? = nil
    ) {
        self.id = id
        self.name = name
        self.labels = labels
        self.model = model
        self.cwd = cwd
        self.lastResumedAt = lastResumedAt
        self.launchOptions = launchOptions
    }
}

extension SessionMeta {
    /// The managed catalog's activity ordering: most recently prompted first.
    /// `lastResumedAt` reads as "the last time a prompt was sent through this
    /// session, or — for an imported one — the moment it was imported" — start
    /// and import stamp it too, not only resume — so sorting by it descending
    /// floats the session the user just talked to (or just imported) to the
    /// top, and survives relaunch (the store persists the field). `nil`
    /// (records from before start/import stamped it) sorts last; ties and the
    /// `nil` group fall back to id ascending so the listing stays
    /// deterministic. One comparator shared by the store's catalog read and
    /// every `SessionsState.sessions` writer — the order must never be
    /// re-derived differently per call site.
    package static func byRecentActivity(_ lhs: SessionMeta, _ rhs: SessionMeta) -> Bool {
        switch (lhs.lastResumedAt, rhs.lastResumedAt) {
        case let (l?, r?): l == r ? lhs.id < rhs.id : l > r
        case (.some, nil): true
        case (nil, .some): false
        case (nil, nil): lhs.id < rhs.id
        }
    }
}

/// One tool invocation: the chip line (tool name plus a short human-readable
/// detail — command, path, pattern, …) and, when the record carried a full
/// `input`, an expandable `body` for the accordion. The `result` arrives
/// later (tool_result lives in a subsequent user record) and is matched back
/// onto this summary via `toolUseID`.
package struct ToolUseSummary: Sendable, Equatable {
    package let name: String
    package let detail: String?
    /// The `tool_use` block's `id` (`toolu_…`) — the tool_result join key.
    /// `nil` on drift / records predating the capture.
    package let toolUseID: String?
    /// What the accordion expands to. `nil` when the record carried no
    /// renderable input — the row then stays a plain chip — or when the turn
    /// came from a windowed hydration, which never materializes payloads:
    /// `payloadRef` then points at the bytes to decode on first expansion.
    package var body: ToolUseBody?
    /// The tool's execution result, once its tool_result was matched back —
    /// or, for a windowed turn, once the accordion's lazy load filled it.
    package var result: ToolResultSummary?
    /// Where the heavy payload lives on disk (windowed hydration only): the
    /// accordion's first expansion reads these ranges back and fills
    /// `body`/`result`, which the buffer then keeps (cache — no eviction).
    /// `nil` for live-streamed turns and full parses, whose payloads are
    /// already materialized.
    package var payloadRef: ToolPayloadRef?

    package init(
        name: String,
        detail: String? = nil,
        toolUseID: String? = nil,
        body: ToolUseBody? = nil,
        result: ToolResultSummary? = nil,
        payloadRef: ToolPayloadRef? = nil
    ) {
        self.name = name
        self.detail = detail
        self.toolUseID = toolUseID
        self.body = body
        self.result = result
        self.payloadRef = payloadRef
    }
}

/// The expandable content of one tool invocation — precomputed by Compute at
/// parse time (Presentation cannot import Compute, so no lazy derivation).
package enum ToolUseBody: Sendable, Equatable {
    /// Any tool: the full `input`, pretty-printed JSON.
    case generic(inputJSON: String)
    /// `Edit` (old_string vs new_string) and `Write` (all lines added — the
    /// pre-image is not in the session record): a unified line diff.
    case diff(path: String?, lines: [DiffLine])
}

/// One line of a unified diff rendering.
package struct DiffLine: Sendable, Equatable {
    package enum Kind: Sendable {
        case context
        case added
        case removed
    }

    package let kind: Kind
    package let text: String

    package init(kind: Kind, text: String) {
        self.kind = kind
        self.text = text
    }
}

/// A tool invocation's outcome, reduced to what the accordion shows —
/// truncated text plus the record's `is_error` flag.
package struct ToolResultSummary: Sendable, Equatable {
    package let text: String
    package let isError: Bool

    package init(text: String, isError: Bool = false) {
        self.text = text
        self.isError = isError
    }
}

/// One decoded tool_result, addressed at the `tool_use` it answers — what the
/// stream loop applies onto `ConversationState` and the jsonl parser applies
/// onto its in-flight turns.
package struct ToolResultUpdate: Sendable, Equatable {
    package let toolUseID: String
    package let result: ToolResultSummary
    /// Images this result carried that are addressable *without* byte-range
    /// context — today only `.file` refs (gazzo image paths detected in the
    /// result text), which is what lets a live-streamed `generate_image`
    /// result render its thumbnail immediately. Base64 image
    /// blocks are deliberately NOT here: their refs need the jsonl line's
    /// byte range, which only the windowed parse paths know — see
    /// `TurnImageRef`.
    package let images: [TurnImageRef]

    package init(toolUseID: String, result: ToolResultSummary, images: [TurnImageRef] = []) {
        self.toolUseID = toolUseID
        self.result = result
        self.images = images
    }
}

extension Array where Element == Turn {
    /// Attaches a tool_result to the turn that invoked it: the newest turn
    /// containing a matching `toolUseID` wins (results answer the most recent
    /// invocation; ids are unique per session in practice). A miss is
    /// silently dropped — a result for a turn this parse never rendered
    /// (sidechain, drift) must not fail the conversation.
    package mutating func applyToolResult(_ update: ToolResultUpdate) {
        for turnIndex in indices.reversed() {
            guard let useIndex = self[turnIndex].toolUses.firstIndex(
                where: { $0.toolUseID == update.toolUseID }
            ) else { continue }
            self[turnIndex].toolUses[useIndex].result = update.result
            // The result's directly-addressable images (`.file` refs) land on
            // the invoking turn — but only when that turn's
            // tool IS generate_image: the update's images are text-scan
            // *candidates* (results carry no tool name), and ungated they
            // attach ghosts from any result that merely mentions a gazzo
            // path (a Read of gazzo's own sources). Deduped by value so a
            // re-applied update (a defensive re-fire) can never stack copies.
            if self[turnIndex].toolUses[useIndex].name == generateImageQualifiedToolName {
                for image in update.images where !self[turnIndex].images.contains(image) {
                    self[turnIndex].images.append(image)
                }
            }
            return
        }
    }
}

/// Token usage attached to an assistant turn, when the record carries it.
package struct TurnUsage: Sendable, Equatable {
    package let inputTokens: Int
    package let outputTokens: Int
    /// Prompt tokens served from the prompt cache (`cache_read_input_tokens`).
    /// The bulk of a Claude Code call's context arrives here, not in
    /// `inputTokens` — a usage gauge built on `inputTokens` alone under-reads
    /// the context by orders of magnitude.
    package let cacheReadTokens: Int
    /// Prompt tokens written to the prompt cache (`cache_creation_input_tokens`).
    package let cacheCreationTokens: Int
    /// The full model id that served this call (`message.model`, e.g.
    /// `claude-opus-4-8`), when the record carries it. The usage gauge needs
    /// it to pick the right context-window denominator — 200k vs 1M is a 5×
    /// difference, and `SessionMeta.model` is only the *next* run's alias,
    /// not what actually produced the history.
    package let model: String?

    /// What this call actually occupied of the context window: fresh input
    /// plus everything replayed from / written to the cache (the newest
    /// assistant record's value *is* the session's current context size).
    package var contextTokens: Int { inputTokens + cacheReadTokens + cacheCreationTokens }

    package init(
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int = 0,
        cacheCreationTokens: Int = 0,
        model: String? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.model = model
    }
}

/// One rendered conversation turn — what `ConversationState` accumulates per
/// session, the spy preview lists, and the conversation view draws.
package struct Turn: Sendable, Equatable, Identifiable {
    package enum Role: String, Sendable {
        case user
        case assistant
    }

    package let id: UUID
    package var role: Role
    package var text: String
    /// When the event was recorded, if the record carries a timestamp.
    package var timestamp: Date?
    /// Tool invocations this turn made (assistant turns; empty otherwise).
    package var toolUses: [ToolUseSummary]
    /// Images attached to this turn: the user's own pasted
    /// attachments (base64 blocks in the user record) and the images its
    /// tool invocations returned (tool_result image blocks / gazzo image
    /// paths — attached here, on the *invoking* turn, the `applyToolResult`
    /// convention). Position references only, never pixel data — see
    /// `TurnImageRef`. Rendered by `TurnImagesRow` regardless of the Hide
    /// Tool Use toggle (a generated image is conversation content, not tool
    /// chatter).
    package var images: [TurnImageRef]
    /// The model's thinking blocks, in block order (assistant turns; empty
    /// when the record carried none). Text only — the block's opaque
    /// `signature` is dropped at parse. Hidden by default in the UI (see
    /// Presentation's `ThoughtDisplay`); a thinking-only turn IS a turn, so
    /// opting in shows the thought where it happened.
    package var thinking: [String]
    /// Token usage, if the record carries it (assistant turns).
    package var usage: TurnUsage?
    /// Claude Code's own message uuid for this turn (the jsonl record's /
    /// stream event's `uuid` field), when the record carries one — what
    /// `claude --resume-session-at` addresses, so it is the rewind (fork)
    /// anchor. `nil` for optimistic user turns (gazzo minted them, Claude
    /// Code hasn't written them yet) and for records predating the field.
    /// Distinct from `id`, which is gazzo's own render identity, minted
    /// fresh on every parse.
    package var sourceUUID: String?
    /// The API message id (`message.id`, `msg_…`) this record belongs to,
    /// when it carries one. Claude Code writes one jsonl record (and one
    /// stream event) *per content block*, so one API call fans out into
    /// several records that share a `message.id` — and each repeats the same
    /// usage. Counting API calls or summing usage must group by this key or
    /// it over-counts several-fold. `nil` for user turns and drift.
    package var messageID: String?

    package init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        timestamp: Date? = nil,
        toolUses: [ToolUseSummary] = [],
        images: [TurnImageRef] = [],
        thinking: [String] = [],
        usage: TurnUsage? = nil,
        sourceUUID: String? = nil,
        messageID: String? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.timestamp = timestamp
        self.toolUses = toolUses
        self.images = images
        self.thinking = thinking
        self.usage = usage
        self.sourceUUID = sourceUUID
        self.messageID = messageID
    }
}

/// Where one session's run currently stands — the divert loop's only completion
/// signal to the UI (nothing is returned by value).
package enum RunStatus: Sendable, Equatable {
    /// The stream loop is consuming the child's stdout.
    case streaming
    /// The run ended normally; carries the final `result` event's usage when
    /// the stream delivered one (`nil` when the child just EOF'd cleanly).
    case done(TurnUsage?)
    /// The run ended abnormally: an error `result`, a nonzero exit, or a
    /// `.fail` inside the loop (spawn error, decode error). `reason` is the
    /// human-readable diagnosis when one exists — the error `result`'s text,
    /// the child's captured stderr tail, or the thrown error's description
    /// (`nil` only when the failure genuinely carried no diagnostics). The
    /// conversation status footer renders it; without it a spawn-time CLI
    /// error (executable not on PATH, auth rejection) is an opaque "Failed".
    case failed(reason: String?)
    /// The user stopped the run (the stop saga, or a teardown Task
    /// cancellation) — distinguished from `.failed` so the UI can render
    /// "stopped" rather than an error. The executors' `catch` distinguishes
    /// `is CancellationError` to land here instead of `.failed`.
    case stopped

    /// Whether this status is a run's final word. `.done`/`.failed`/`.stopped`
    /// are terminal — `ConversationState.settle` refuses to replace one (the
    /// stop saga's `.stopped` must survive the SIGTERM'd child's EOF being
    /// read as `.failed("exited …")` by the loop verdict). `.streaming` is
    /// not: a resume legitimately restarts a settled session, and that
    /// transition goes through `beginStreaming`'s plain write by design.
    package var isTerminal: Bool {
        if case .streaming = self { return false }
        return true
    }
}

/// Which Claude model a run asks for — the value handed to `claude --model`.
/// The three aliases cover the common pickers; `.raw` passes any other model
/// string (a dated snapshot id, a future alias) through verbatim.
package enum ModelID: Sendable, Equatable, Hashable {
    case opus
    case sonnet
    case haiku
    case raw(String)

    /// The string `claude --model` receives (also what `SessionMeta.model`
    /// persists for a started session).
    package var cliValue: String {
        switch self {
        case .opus: "opus"
        case .sonnet: "sonnet"
        case .haiku: "haiku"
        case .raw(let value): value
        }
    }

    /// The inverse of `cliValue` — recovers the picker-shaped case from a
    /// persisted `SessionMeta.model` string (e.g. resume's default model).
    /// Any string that isn't one of the three named aliases round-trips as
    /// `.raw` (a dated snapshot id, a future alias), never lossily coerced.
    package static func from(cliValue: String) -> ModelID {
        switch cliValue {
        case "opus": .opus
        case "sonnet": .sonnet
        case "haiku": .haiku
        default: .raw(cliValue)
        }
    }
}

/// A managed session reference — id or name. `Infrastructure.Sessions.resolve` turns this into a
/// concrete `SessionMeta`, failing fast on an ambiguous name (`SessionMeta.name`
/// is not guaranteed unique — nothing enforces uniqueness on save) or a match
/// for neither.
package enum SessionRef: Sendable, Equatable {
    case id(SessionID)
    case name(String)
}

/// The `claude --permission-mode` values. Raw values are the CLI's own
/// spellings, passed through verbatim; `nil` in a payload means "omit the
/// flag" (the CLI default).
/// `Codable` (raw-value) because `LaunchOptions` persists it inside
/// `SessionMeta`; `CaseIterable` for the session setup picker.
package enum PermissionMode: String, Sendable, Equatable, Codable, CaseIterable {
    case `default`
    case acceptEdits
    case bypassPermissions
    case plan
}

/// One read from a spawned agent's stdout: the next raw line, or end-of-stream
/// with the child's exit code. Raw `String`s only — decoding the stream-json is
/// `Compute.Stream`'s job, never Infrastructure's.
package enum StreamChunk: Sendable, Equatable {
    case line(String)
    /// End-of-stream: the child's exit code plus the tail of its captured
    /// stderr (`nil` when the child wrote none). Raw text straight from the
    /// actor's bounded capture — no parsing in Infrastructure; Circuit's
    /// verdict decides whether it becomes a failure reason. This is how a
    /// spawn-time CLI error (`env: claude: No such file or directory`, an
    /// auth rejection) reaches the UI instead of vanishing with the child.
    case eof(exitCode: Int32, stderr: String?)
}

/// One MCP server's connection outcome as the `system/init` handshake reports
/// it (`mcp_servers: [{"name": …, "status": …}]`) — how a headless run *proves*
/// whether Claude Code accepted an `--mcp-config` server (e.g. gazzo's own
/// `ask_permission` server) instead of leaving it to guesswork.
package struct MCPServerStatus: Sendable, Equatable {
    package let name: String
    /// The CLI's own status string, kept verbatim. Observed live (2026-07):
    /// `"connected"`, `"pending"` (init is emitted before the MCP handshake
    /// settles — a pending stdio server usually connects moments later and
    /// serves tools normally), `"needs-auth"` (remote connectors), and
    /// `"failed"` (a server whose command could not be started). Only
    /// `"failed"` proves the server dead — consumers deciding health must not
    /// treat `"pending"` as failure.
    package let status: String

    package var isConnected: Bool { status == "connected" }

    package init(name: String, status: String) {
        self.name = name
        self.status = status
    }
}

/// The `system/init` handshake — the first stream-json line of a `claude -p`
/// run, carrying the session id Claude Code is actually writing under.
package struct StreamInit: Sendable, Equatable {
    /// Claude Code's own session id for this run. gazzo spawns with
    /// `--session-id <minted>`, so this normally equals
    /// the minted id — the stream loop reconciles defensively if it ever differs.
    package let claudeSessionID: SessionID
    /// The resolved model (a full model id, e.g. `claude-haiku-…`), if reported.
    package let model: String?
    /// The MCP servers this run loaded, with their connection status — empty
    /// when the event carries none (no `--mcp-config` passed, or an old CLI).
    /// The stream loop checks gazzo's own `ask_permission` server here and
    /// surfaces a present-but-failed one instead of letting the dialog just
    /// never appear.
    package let mcpServers: [MCPServerStatus]

    package init(
        claudeSessionID: SessionID,
        model: String? = nil,
        mcpServers: [MCPServerStatus] = []
    ) {
        self.claudeSessionID = claudeSessionID
        self.model = model
        self.mcpServers = mcpServers
    }
}

/// The final `result` stream-json line: how the run ended, plus its usage/cost.
package struct StreamResult: Sendable, Equatable {
    /// `true` when the CLI reports the run as failed (`is_error` / a non-success
    /// subtype).
    package let isError: Bool
    /// The final assistant text, as the CLI summarizes it (duplicates the last
    /// assistant turn — informational, not appended as a turn of its own).
    package let text: String?
    /// Whole-run token usage, when the record carries it.
    package let usage: TurnUsage?
    /// Whole-run cost in USD, when the record carries it.
    package let totalCostUSD: Double?

    package init(isError: Bool, text: String? = nil, usage: TurnUsage? = nil, totalCostUSD: Double? = nil) {
        self.isError = isError
        self.text = text
        self.usage = usage
        self.totalCostUSD = totalCostUSD
    }
}

/// One pending permission prompt from a headless `claude -p` child — the
/// persisted shape of one `~/.gazzo/permissions/requests/<id>.json` file.
/// `Codable` because it *is* the cross-process wire format: the `GazzoMCP`
/// server writes it when Claude Code calls its `ask_permission` tool, the app
/// reads it into `PermissionsState` and renders the approval dialog. Dates are
/// ISO 8601 on disk (same coder settings as `SessionMeta`).
package struct PermissionRequest: Sendable, Equatable, Codable, Identifiable {
    /// The request's own id (a UUID string minted by `GazzoMCP`, one per tool
    /// call) — also the basename of the request and response files, which is
    /// how the two processes rendezvous without any shared state beyond the
    /// directory.
    package let id: String
    /// The gazzo session the asking `claude` child belongs to, when known
    /// (`GAZZO_SESSION_ID` travels into the server via the per-session
    /// mcp-config). `nil` for a child spawned outside gazzo's session flow.
    package let sessionID: SessionID?
    /// The tool Claude Code wants to run (`Bash`, `Write`, …) — verbatim from
    /// the `ask_permission` call's `tool_name`.
    package let toolName: String
    /// The tool call's input, as its raw JSON text (the `input` object
    /// re-serialized). Kept as a string — the dialog pretty-prints it; nobody
    /// in the app interprets it.
    package let inputJSON: String
    /// When the request was written — what the dialog queue orders by and the
    /// sweep judges staleness against.
    package let requestedAt: Date

    package init(
        id: String,
        sessionID: SessionID? = nil,
        toolName: String,
        inputJSON: String,
        requestedAt: Date
    ) {
        self.id = id
        self.sessionID = sessionID
        self.toolName = toolName
        self.inputJSON = inputJSON
        self.requestedAt = requestedAt
    }
}

/// The user's verdict on one `PermissionRequest` — the persisted shape of one
/// `~/.gazzo/permissions/responses/<id>.json` file (written by the app, read
/// once and deleted by `GazzoMCP`). Deliberately *not* Claude Code's
/// `--permission-prompt-tool` result shape: the server composes that JSON
/// (`{"behavior":"allow","updatedInput":…}` needs the original input, which
/// only the server's in-flight call still holds) — the app persists only the
/// decision. Plain allow/deny; edit-then-allow (`updatedInput` rewriting) is
/// out of scope.
package struct PermissionResponse: Sendable, Equatable, Codable {
    package enum Behavior: String, Sendable, Codable {
        case allow
        case deny
    }

    package let behavior: Behavior
    /// The deny reason relayed to the model (`nil` for allow; a denial with
    /// `nil` gets the server's default message).
    package let message: String?

    package init(behavior: Behavior, message: String? = nil) {
        self.behavior = behavior
        self.message = message
    }
}

/// One pending `ask_choice` question from a headless `claude -p` child — the
/// persisted shape of one `~/.gazzo/choices/requests/<id>.json` file.
/// `Codable` because it *is* the cross-process wire format (the exact
/// `PermissionRequest` pattern, on its own queue directory): the `GazzoMCP`
/// server writes it when the model calls its `ask_choice` tool, the app reads
/// it into `ChoicesState` and renders the inline question card. Unlike a
/// permission request this is not fail-closed — there is no "deny"; the only
/// outcomes are a selection or the server's timeout. Dates are ISO 8601 on
/// disk (same coder settings as `SessionMeta`).
package struct ChoiceRequest: Sendable, Equatable, Codable, Identifiable {
    /// The request's own id (a UUID string minted by `GazzoMCP`, one per tool
    /// call) — also the basename of the request and response files, which is
    /// how the two processes rendezvous without any shared state beyond the
    /// directory.
    package let id: String
    /// The gazzo session the asking `claude` child belongs to, when known
    /// (`GAZZO_SESSION_ID` travels into the server via the per-session
    /// mcp-config). `nil` for a child spawned outside gazzo's session flow.
    package let sessionID: SessionID?
    /// The question the model wants answered — verbatim from the `ask_choice`
    /// call's `question`.
    package let question: String
    /// The selectable options, in the model's order (at least 2 — the tool
    /// rejects fewer before a request is ever written). The response's
    /// `index` points into this array.
    package let choices: [String]
    /// When the request was written — what the card queue orders by and the
    /// sweep judges staleness against.
    package let requestedAt: Date

    package init(
        id: String,
        sessionID: SessionID? = nil,
        question: String,
        choices: [String],
        requestedAt: Date
    ) {
        self.id = id
        self.sessionID = sessionID
        self.question = question
        self.choices = choices
        self.requestedAt = requestedAt
    }
}

/// The user's selection for one `ChoiceRequest` — the persisted shape of one
/// `~/.gazzo/choices/responses/<id>.json` file (written by the app, read once
/// and deleted by `GazzoMCP`). Deliberately *not* the tool's result shape:
/// the server composes the `{"type":"choice","selected":…,"index":…}` JSON
/// (the `selected` string needs the original choices, which only the server's
/// in-flight call still holds) — the app persists only the picked index.
package struct ChoiceResponse: Sendable, Equatable, Codable {
    /// The picked option's position in the request's `choices` (0-based). The
    /// server validates the bounds against its in-flight call — an
    /// out-of-range index is treated as a malformed response, never clamped.
    package let index: Int

    package init(index: Int) {
        self.index = index
    }
}

// MARK: - Composer `@`-mention

/// One candidate file/directory under a search cwd — what
/// `Infrastructure.Files.listFiles`/`listDirectory` return and
/// `Compute.FileMention.score` ranks. `relativePath` is forward-slash
/// separated, no leading `./`; a directory carries no trailing separator here
/// — the composer appends one only when it renders/inserts the mention.
///
/// `relativePath`'s root is context-dependent, not always "the session cwd":
/// for the ordinary within-cwd browse/fuzzy-search path it is relative to the
/// search cwd, as always. For a `..`/absolute-navigated match (see
/// `FileMentionNavigation`), `Compute.FileMention.applyDisplayPrefix` has
/// already rewritten it into the FULL display/insertion string — the
/// navigation's `displayPrefix` baked in, e.g.
/// `../other-repo/README.md` — so the composer can still insert it
/// verbatim with no branch of its own.
package struct WorkspaceFile: Sendable, Equatable, Identifiable, Hashable {
    package var id: String { relativePath }
    package let relativePath: String
    package let isDirectory: Bool

    package init(relativePath: String, isDirectory: Bool) {
        self.relativePath = relativePath
        self.isDirectory = isDirectory
    }
}

/// One `@`-mention picker row — `Compute.FileMention.score`'s output,
/// already sorted/truncated to the picker's max (15). `score` is a 0-1
/// normalized fuzzy-match strength (1 = strongest); the empty-query
/// top-level listing (see `FileMentionCompute`) fills it with a stable
/// order-preserving value instead of a real match strength.
package struct FileMentionMatch: Sendable, Equatable, Identifiable {
    package var id: String { file.relativePath }
    package let file: WorkspaceFile
    package let score: Double

    package init(file: WorkspaceFile, score: Double) {
        self.file = file
        self.score = score
    }
}

/// `Compute.FileMention.resolveNavigation`'s decision: does the `@`-query stay
/// on the ordinary within-cwd browse/fuzzy-search path, or has the user typed
/// a `..`/absolute path that steps outside the search cwd entirely (typing
/// `@../other-repo/README` to mention a sibling repo's file)? A
/// Circuit Switch (`FileMentionNavigation+Switch.swift`) translates this into
/// which branch of `fileMentionSearchPipe` runs — decisions leave Compute as
/// data, per `arch-circuit.md`.
package enum FileMentionNavigation: Sendable, Equatable {
    /// Unchanged existing behavior: `query` (the raw `@`-text, verbatim) feeds
    /// `Infrastructure.Files.listFiles(cwd)` + `Compute.FileMention.score`
    /// exactly as before navigation support existed.
    case withinCwd(query: String)
    /// The query named a `..`/absolute path outside the search cwd. `root` is
    /// the resolved directory to list (`Infrastructure.Files.listDirectory`);
    /// `finalSegmentQuery` is the trailing path segment still being typed/fuzzy
    /// -matched (empty = browse `root`'s children, the empty-query special
    /// case `Compute.FileMention.score` already special-cases); `displayPrefix`
    /// is the canonically-reconstructed `..`/absolute prefix (repeated `../`
    /// or a single leading `/`, confirmed segments joined by `/`) that
    /// `Compute.FileMention.applyDisplayPrefix` prepends to every match's
    /// `relativePath` so the composer inserts it verbatim.
    case navigated(root: URL, displayPrefix: String, finalSegmentQuery: String)
}

/// One decoded `claude -p` stream-json line — what `Compute.Stream.parseEvent`
/// returns for the divert loop to act on. Deliberately small: only the shapes
/// the loop reacts to are distinguished; everything else (`rate_limit_event`,
/// system noise, format drift) is `.unknown` — tolerated, never thrown.
package enum StreamEvent: Sendable, Equatable {
    /// The `system/init` handshake.
    case initialized(StreamInit)
    /// One renderable assistant message (text, tool_use and/or thinking
    /// blocks), already reduced to a conversation `Turn`.
    case assistant(Turn)
    /// A `user` line answering earlier tool_use blocks — the results, keyed
    /// by their `tool_use_id`s, for the loop to attach onto the already
    /// published turns. Non-terminal.
    case toolResults([ToolResultUpdate])
    /// A `user` line the harness injects when a subagent's `Agent`/`Task`
    /// tool_use finishes (`origin.kind == "task-notification"`, subagent
    /// 2/3's live-tail optimization — see `SubagentsState.markAllRunningDone`'s
    /// doc for why a miss here never breaks correctness). The tag content's
    /// `tool-use-id` is the parent/child join key
    /// (`SubagentMeta.toolUseID`). Non-terminal.
    case taskNotification(toolUseID: String)
    /// The final `result` line — ends the stream loop.
    case result(StreamResult)
    /// Anything the loop has no reaction to.
    case unknown
}
