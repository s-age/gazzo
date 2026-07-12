import Foundation

// MARK: - Payload DTOs
//
// The input side of the vocabulary: what Presentation hands to `dispatch`/`call`
// and what flows into the pipelines. Request-shaped; one payload per endpoint.

/// Request to (re)build the spy catalog for a scope. The pipeline replaces
/// `SpyState.summaries` — nothing is returned by value.
package struct FetchSessionsPayload: Sendable, Equatable {
    /// Which slice of the native history to list: one project or all of them.
    package let scope: HistoryScope

    package init(scope: HistoryScope) {
        self.scope = scope
    }
}

/// Request to page in the catalog's next `SpyCatalog.pageSize` sessions from
/// `SpyState.remainingRefs` — the infinite scroll's bottom sentinel. No
/// fields: it always continues whatever scope the last `fetchSessions` built,
/// never re-specifies one.
package struct LoadMoreSpySessionsPayload: Sendable, Equatable {
    package init() {}
}

/// Request to preview one native session: parse its conversation into
/// `SpyState.preview` and mark it `SpyState.selectedID`.
package struct SelectSessionPayload: Sendable, Equatable {
    package let id: SessionID

    package init(id: SessionID) {
        self.id = id
    }
}

/// Request to search the whole catalog — managed sessions (by
/// `SessionMeta.name` and jsonl content) and unmanaged native ones (content)
/// — for `query` (case-insensitive substring). Always whole-root (`.all`):
/// the search is a cross-pane affordance, so it never narrows to the spy's
/// current scope. The pipeline replaces `SearchState.hits` (+ `query`,
/// clearing `isSearching`) — nothing is returned by value.
package struct SearchCatalogPayload: Sendable, Equatable {
    package let query: String

    package init(query: String) {
        self.query = query
    }
}

/// Request to import one native session into gazzo's managed store, optionally
/// naming it. `name` is `nil` (or empty/whitespace-only) when the user leaves
/// the name blank — `SessionMeta.name` is then left unset.
package struct ImportSessionPayload: Sendable, Equatable {
    package let id: SessionID
    package let name: String?

    package init(id: SessionID, name: String? = nil) {
        self.id = id
        self.name = name
    }
}

/// The argument to `Infrastructure.History.resolveRef`: which session id to
/// find, the scope to list first (the fast path — a managed record's stored
/// cwd, or the spy pane's current scope), and whether a miss sweeps the whole
/// root (`.all`) before giving up. `sweepsAll: false` is the scope-locked
/// variant (import — the id must be in the current listing); `true` is the
/// discovery variant (select, hydration, resume/rewind preflight).
package struct ResolveHistoryRefPayload: Sendable, Equatable {
    package let id: SessionID
    package let scope: HistoryScope
    package let sweepsAll: Bool

    package init(id: SessionID, scope: HistoryScope, sweepsAll: Bool) {
        self.id = id
        self.scope = scope
        self.sweepsAll = sweepsAll
    }
}

/// Request to load one managed session's persisted conversation (its native
/// `~/.claude/projects/<cwd-slug>/<id>.jsonl`) into `ConversationState.turns`.
/// Dispatched by the Sessions pane on selection change — the hydrate-on-select
/// path for sessions that have no live stream this launch (app restart,
/// imported sessions). Carries only the id (all Presentation knows); the
/// pipeline resolves the managed record and the file from it.
package struct LoadConversationPayload: Sendable, Equatable {
    package let id: SessionID

    package init(id: SessionID) {
        self.id = id
    }
}

/// Per-prompt directives from the composer, shared by `StartAgentPayload` and
/// `ResumeAgentPayload`: the model picker's override, the Enter / Cmd+Enter
/// working-directory decision, and (resume only) a per-call tools override.
/// Deliberately minimal — the composer card grows the UI around it, not the
/// type.
package struct ComposerDirective: Sendable, Equatable {
    /// Overrides the payload's model for this prompt only. `nil` keeps the
    /// payload's (session-default) model.
    package var modelOverride: ModelID?
    /// Where the agent runs relative to the payload's `cwd`.
    package var cwdPolicy: CwdPolicy
    /// Per-call tools override. `nil` = no override (resumePlan uses the
    /// persisted `meta.launchOptions` as-is — today's behavior). start
    /// always sends `nil` — start bakes its tools directly into
    /// `submission.options`; overriding via the directive is resume-only.
    /// **Unlike `modelOverride`, resumePlan never writes this value back
    /// into `meta.launchOptions`** (it evaporates after the call).
    package var toolsOverride: ToolsOverride?

    package init(modelOverride: ModelID? = nil, cwdPolicy: CwdPolicy = .stay, toolsOverride: ToolsOverride? = nil) {
        self.modelOverride = modelOverride
        self.cwdPolicy = cwdPolicy
        self.toolsOverride = toolsOverride
    }
}

/// A resume-only, per-call tools override. Each field carries its own
/// independent "unspecified" — `nil` means keep the persisted
/// `meta.launchOptions` for that field, matching the Payload convention that
/// nil fields mean "keep existing". Editing only one side therefore never
/// requires the mechanism to backfill the untouched side with a value, so
/// even if the buffer (the `SessionsState` the VM reads) and the on-disk
/// resolved `meta` (what resumePlan actually reads) have diverged, a stale
/// buffer value can never roll it back. Not `Codable` — like the other
/// Payload DTOs (including `ComposerDirective`), which aren't Codable
/// either, to avoid the false signal that this is persisted.
package struct ToolsOverride: Sendable, Equatable {
    package var allowedTools: [String]?
    package var disallowedTools: [String]?

    package init(allowedTools: [String]? = nil, disallowedTools: [String]? = nil) {
        self.allowedTools = allowedTools
        self.disallowedTools = disallowedTools
    }
}

/// The composer's working-directory decision for one prompt.
package enum CwdPolicy: Sendable, Equatable {
    /// Run in the payload's `cwd` as-is (plain Enter).
    case stay
    /// Run in this directory instead (Cmd+Enter's pick-directory-then-send).
    case switchTo(String)
}

/// Request to start a new agent session. Presentation mints `sessionID`
/// (identity before dispatch — it knows "which one to observe" without a
/// return value); everything else is what the composer collected.
package struct StartAgentPayload: Sendable, Equatable {
    /// The minted session id — gazzo passes it to `claude --session-id`, so it
    /// is also the id Claude Code writes the session under.
    package let sessionID: SessionID
    /// The user's prompt, handed to `claude -p` verbatim.
    package let prompt: String
    /// Optional human name for the managed record (`nil` = unnamed).
    package let name: String?
    /// Labels for the managed record.
    package let labels: [String]
    /// The session-default model (the directive's `modelOverride` wins per prompt).
    package let model: ModelID
    /// The working directory the session runs in (the directive's `cwdPolicy`
    /// may redirect it).
    package let cwd: String
    /// The setup card's optional start-time flags (allowed tools, system
    /// prompt, permission mode, effort, budget, extra dirs). Persisted on
    /// the managed record so resume/rewind re-apply them — see `LaunchOptions`.
    package let options: LaunchOptions
    /// The composer's per-prompt directives (model override, cwd policy).
    package let directive: ComposerDirective

    package init(
        sessionID: SessionID,
        prompt: String,
        name: String? = nil,
        labels: [String] = [],
        model: ModelID,
        cwd: String,
        options: LaunchOptions = LaunchOptions(),
        directive: ComposerDirective = ComposerDirective()
    ) {
        self.sessionID = sessionID
        self.prompt = prompt
        self.name = name
        self.labels = labels
        self.model = model
        self.cwd = cwd
        self.options = options
        self.directive = directive
    }
}

/// How `Infrastructure.Agent.spawn` identifies the session to Claude Code —
/// the CLI accepts only one of the two per invocation, never both.
package enum SpawnMode: Sendable, Equatable {
    /// `--session-id <id>` — a brand-new run; pins Claude Code's own session
    /// id to gazzo's minted one (reconciliation by construction).
    case start(sessionID: SessionID)
    /// `--resume <id>` — continue an existing session. Empirically verified
    /// (Claude Code 2.1.198, non-interactive `-p --resume`) that the id is
    /// preserved — the `system/init` handshake reports the same id back; the
    /// stream loop's reconcile effect stays as the defensive fallback if a
    /// future CLI version ever drifts (see the report).
    case resume(sessionID: SessionID)
    /// `--resume <source> [--resume-session-at <uuid>] --fork-session
    /// --session-id <new>` — branch a NEW session off an existing one's
    /// history (a rewind dispatch; flag order deliberately differs —
    /// see `ClaudeCLIAgent.spawn`'s fork case for why it is load-bearing).
    /// `resumeAt` is the source message uuid the inherited history is
    /// truncated at (inclusive); `nil` inherits the whole history. The child
    /// writes under `sessionID` from the first line — the source session is
    /// never touched.
    case fork(sourceSessionID: SessionID, sessionID: SessionID, resumeAt: String?)
}

/// Request to resume a managed session with a follow-up instruction. Carries
/// the `SessionID` directly — Presentation always has it (the composer is
/// resume-scoped to a known row/tab; identity travels as a parameter, so the
/// saga's error boundary can publish failures under `payload.id` without
/// depending on a resolve that may itself have failed). Name-based reference
/// (`SessionRef.name`) remains `Infrastructure.Sessions.resolve` vocabulary
/// for a future non-GUI consumer; it never enters this payload. Everything
/// else layers on top of what `resolve` returns (model, cwd, existing
/// labels) rather than duplicating it here — unlike `StartAgentPayload`,
/// there is no `model`/`cwd` field: `Compute.Agent.resumePlan` derives both
/// from the resolved `SessionMeta` plus `directive`.
package struct ResumeAgentPayload: Sendable, Equatable {
    /// Which managed session to resume. `Infrastructure.Sessions.resolve`
    /// looks the record up; a missing id fails the whole saga.
    package let id: SessionID
    /// The follow-up prompt, handed to `claude -p --resume <id>` verbatim.
    package let instruction: String
    /// The composer's per-prompt directives — same shape `StartAgentPayload`
    /// uses. `directive.modelOverride` is resolved against the session's
    /// stored model (see `AgentCompute.effectiveModel`); `directive.cwdPolicy`
    /// feeds the cwd verification stage (`.stay` requires the session's cwd
    /// to already match gazzo's effective working directory — a mismatch
    /// fails fast; `.switchTo` always uses the chosen path).
    package let directive: ComposerDirective
    /// Labels to append to the managed record (no replace) alongside the
    /// `lastResumedAt` bump. Empty is a no-op label edit.
    package let appendLabels: [String]

    package init(
        id: SessionID,
        instruction: String,
        directive: ComposerDirective = ComposerDirective(),
        appendLabels: [String] = []
    ) {
        self.id = id
        self.instruction = instruction
        self.directive = directive
        self.appendLabels = appendLabels
    }
}

/// Request to branch a new session off a managed one, rewound to just
/// before one of its user instructions — the conversation view's
/// "edit and fork" affordance (a rewind driven from a turn instead
/// of a CLI index). Presentation mints `newSessionID` (identity before
/// dispatch, the `StartAgentPayload` pattern) and names the edited turn by
/// its render id; `Circuit.Agent.rewind` resolves that to the fork anchor —
/// the nearest preceding assistant turn's `Turn.sourceUUID` — so the new
/// session inherits the history *up to* the edited instruction and re-asks
/// it as `instruction`. Model and cwd are the source session's own stored
/// values (a fork continues that conversation — `--resume` is cwd-scoped
/// exactly like resume), so no directive rides along.
package struct RewindAgentPayload: Sendable, Equatable {
    /// Which managed session to branch from — the id directly (identity
    /// travels as a parameter; see `ResumeAgentPayload.id`).
    package let sourceID: SessionID
    /// The minted id of the NEW session the fork writes under.
    package let newSessionID: SessionID
    /// The user turn being edited — `Turn.id` in the source session's
    /// `ConversationState.turns`. The saga rewinds to just before it.
    package let editedTurnID: UUID
    /// The edited instruction, handed to the fork spawn verbatim.
    package let instruction: String

    package init(
        sourceID: SessionID,
        newSessionID: SessionID,
        editedTurnID: UUID,
        instruction: String
    ) {
        self.sourceID = sourceID
        self.newSessionID = newSessionID
        self.editedTurnID = editedTurnID
        self.instruction = instruction
    }
}

/// Everything `Infrastructure.Agent.spawn` needs to launch one `claude -p`
/// child. Already *resolved*: the directive (model override, cwd policy) was
/// applied by the Circuit before this DTO is built.
package struct SpawnSpec: Sendable, Equatable {
    /// Which of `--session-id`/`--resume` to pass, and with what id.
    package let mode: SpawnMode
    package let prompt: String
    package let model: ModelID
    /// The child's working directory. Must exist.
    package let cwd: String
    /// The session's launch options — start passes the payload's, resume and
    /// rewind pass the record's persisted `SessionMeta.launchOptions` so the
    /// flags apply to *every* spawn of the session, not just the first.
    package let options: LaunchOptions
    /// Whether this spawn routes headless permission prompts through the GUI:
    /// `true` (the default — the flags are passed on
    /// every run regardless of permission mode) makes `Infrastructure.Agent`
    /// add `--mcp-config <per-session temp file> --permission-prompt-tool
    /// mcp__gazzo__ask_permission`, provided the agent was built with a
    /// `PermissionPromptLaunchPlan` (App resolves the GazzoMCP binary; a
    /// plan-less agent — hermetic tests, unresolvable binary — never adds the
    /// flags). Under `bypassPermissions` the tool is simply never called;
    /// the flags stay harmless.
    package let permissionPrompt: Bool

    package init(
        mode: SpawnMode,
        prompt: String,
        model: ModelID,
        cwd: String,
        options: LaunchOptions = LaunchOptions(),
        permissionPrompt: Bool = true
    ) {
        self.mode = mode
        self.prompt = prompt
        self.model = model
        self.cwd = cwd
        self.options = options
        self.permissionPrompt = permissionPrompt
    }
}

/// The identifier of one spawned agent process — an id, not a resource: the
/// `Process` and its pipes stay inside the Infrastructure actor; only this
/// crosses the bus.
package struct StreamHandle: Sendable, Hashable {
    package let id: UUID

    package init(id: UUID = UUID()) {
        self.id = id
    }
}

/// The divert loop's payload: which child to read (`handle`) and which
/// `ConversationState` key to publish under (`sessionID`). Plain `Sendable`
/// data — `Diversion` carries it from one loop iteration to the next.
package struct StreamCursor: Sendable, Equatable {
    package let handle: StreamHandle
    package let sessionID: SessionID
    /// Whether the child has produced at least one stdout line this run.
    /// `false` at spawn; the loop's read stage flips it on the first `.line`.
    /// Lets the ending verdict tell "ran and EOF'd cleanly" apart from "died
    /// before emitting a single event" (spawn-time CLI error with exit 0 —
    /// which must not masquerade as `.done`).
    package let sawEvent: Bool

    package init(handle: StreamHandle, sessionID: SessionID, sawEvent: Bool = false) {
        self.handle = handle
        self.sessionID = sessionID
        self.sawEvent = sawEvent
    }

    /// A copy with `sawEvent` set — the read stage advances the cursor with
    /// this when a `.line` arrives (the cursor's fields are immutable).
    package func markingEventSeen() -> StreamCursor {
        StreamCursor(handle: handle, sessionID: sessionID, sawEvent: true)
    }
}

/// Request to permanently remove one managed session's record. Carries only
/// the id — Presentation's context-menu "Delete" affordance already resolved
/// which row (and ran the confirmation). `Circuit.Sessions.delete` refuses
/// (throws `SessionStreamingCannotDeleteError`) while the session is
/// `.streaming`; the caller's Stop affordance is the way past that.
package struct DeleteSessionPayload: Sendable, Equatable {
    package let id: SessionID

    package init(id: SessionID) {
        self.id = id
    }
}

/// Request to rename one managed session's record — what the Sessions row's
/// "Rename" context-menu affordance dispatches. `name` is used verbatim
/// after trimming; a blank result clears `SessionMeta.name` (`nil`), falling
/// back to `SessionsViewModel.title(for:)`'s first-user-instruction/id chain
/// — the same "blank -> nil" convention `ImportSessionPayload.name` uses. No
/// streaming guard: unlike delete, renaming only touches metadata.
package struct RenameSessionPayload: Sendable, Equatable {
    package let id: SessionID
    package let name: String

    package init(id: SessionID, name: String) {
        self.id = id
        self.name = name
    }
}

/// The user's answer to one pending permission request — what the dialog's
/// Allow/Deny buttons dispatch (`Circuit.Permissions.respond`). Carries only
/// the request id and the verdict; the store composes the persisted
/// `PermissionResponse` (deny message included) so the wording lives in one
/// place.
package struct RespondPermissionPayload: Sendable, Equatable {
    /// Which request this answers — `PermissionRequest.id`, the response
    /// file's basename.
    package let id: String
    /// `true` = allow, `false` = deny.
    package let approved: Bool

    package init(id: String, approved: Bool) {
        self.id = id
        self.approved = approved
    }
}

/// The user's answer to one pending choice question — what the inline card's
/// option pick dispatches (`Circuit.Choices.respond`). Carries the request id
/// and the picked index only; the store composes the persisted
/// `ChoiceResponse` so the on-disk shape lives in one place (the
/// `RespondPermissionPayload` pattern).
package struct RespondChoicePayload: Sendable, Equatable {
    /// Which request this answers — `ChoiceRequest.id`, the response file's
    /// basename.
    package let id: String
    /// The picked option's position in the request's `choices` (0-based).
    package let index: Int

    package init(id: String, index: Int) {
        self.id = id
        self.index = index
    }
}

// MARK: - Agent saga compute payloads (Compute.Agent — decisions & compositions)
//
// One plan payload per saga (`startPlan` takes `StartAgentPayload` itself —
// the request already carries everything the composition needs). The plans
// they produce live in `Contract/Model/AgentPlan.swift`.

/// The argument to `Compute.Agent.resumePlan`: the resolved record plus what
/// the composer collected for this prompt. The plan derives cwd (verdict),
/// effective model, the updated record and the ready `SpawnSpec` in one call.
package struct ResumePlanComputePayload: Sendable, Equatable {
    package let meta: SessionMeta
    /// The follow-up prompt — becomes both the spawn prompt and the plan's
    /// optimistic user `Turn`.
    package let instruction: String
    package let directive: ComposerDirective
    /// Labels to append (append-if-absent).
    package let appendLabels: [String]

    package init(meta: SessionMeta, instruction: String, directive: ComposerDirective, appendLabels: [String]) {
        self.meta = meta
        self.instruction = instruction
        self.directive = directive
        self.appendLabels = appendLabels
    }
}

/// The argument to `Compute.Agent.rewindPlan`: the resolved source record,
/// the source session's *buffered* turns (the very array the user clicked in
/// — render ids are minted fresh on every parse, so only it can resolve
/// `editedTurnID`), and the fork request's own fields.
package struct RewindPlanComputePayload: Sendable, Equatable {
    package let source: SessionMeta
    package let turns: [Turn]
    package let newSessionID: SessionID
    package let editedTurnID: UUID
    /// The edited instruction — becomes both the fork's spawn prompt and the
    /// last turn of the plan's seed.
    package let instruction: String

    package init(
        source: SessionMeta,
        turns: [Turn],
        newSessionID: SessionID,
        editedTurnID: UUID,
        instruction: String
    ) {
        self.source = source
        self.turns = turns
        self.newSessionID = newSessionID
        self.editedTurnID = editedTurnID
        self.instruction = instruction
    }
}

/// The argument to `Compute.Agent.reconciledMeta`: the handshake-reported id,
/// the minted id the record was persisted under, and the managed catalog to
/// find it in. Callers check `reportedID != mintedID` *before* building this
/// (flow: the normal, non-drifted path must skip the `listManaged` read
/// entirely).
package struct ReconciledMetaComputePayload: Sendable, Equatable {
    package let reportedID: SessionID
    package let mintedID: SessionID
    package let managed: [SessionMeta]

    package init(reportedID: SessionID, mintedID: SessionID, managed: [SessionMeta]) {
        self.reportedID = reportedID
        self.mintedID = mintedID
        self.managed = managed
    }
}

// MARK: - Sessions saga compute payloads (Compute.Sessions — decisions & compositions)

/// The argument to `Compute.Sessions.hydrationVerdict`: the session's current
/// run status, the stamp its buffer entry was last digested against (`nil` =
/// never digested), and the resolved native file the attempt would read.
package struct HydrationVerdictComputePayload: Sendable, Equatable {
    package let status: RunStatus?
    package let indexed: IndexStamp?
    package let file: SessionFileRef

    package init(status: RunStatus?, indexed: IndexStamp?, file: SessionFileRef) {
        self.status = status
        self.indexed = indexed
        self.file = file
    }
}

/// The argument to `Compute.Sessions.renamedMeta`: the resolved record plus
/// the raw name the rename prompt collected (used verbatim after trimming;
/// blank clears `SessionMeta.name`).
package struct RenamedMetaComputePayload: Sendable, Equatable {
    package let meta: SessionMeta
    package let name: String

    package init(meta: SessionMeta, name: String) {
        self.meta = meta
        self.name = name
    }
}

/// The argument to `Compute.Sessions.olderPage`: one session's page-in
/// preconditions, read off its `ConversationState` entry — whether a page is
/// already in flight, the indexed ref slice reads resolve against (`nil` =
/// never digested), and the remaining older slices (`[]` when nothing older
/// is left OR the session has no entry — both skip).
package struct OlderPageComputePayload: Sendable, Equatable {
    package let id: SessionID
    package let isLoading: Bool
    package let indexed: IndexedHistoryRef?
    package let older: [TurnSlice]

    package init(id: SessionID, isLoading: Bool, indexed: IndexedHistoryRef?, older: [TurnSlice]) {
        self.id = id
        self.isLoading = isLoading
        self.indexed = indexed
        self.older = older
    }
}

/// The argument to `Compute.Sessions.toolDetailRequest`: which tool_use one
/// accordion expansion asks for, the indexed ref its `payloadRef` is valid
/// against (`nil` = never digested), and the session's buffered turns the
/// summary is resolved in (newest first).
package struct ToolDetailRequestComputePayload: Sendable, Equatable {
    package let id: SessionID
    package let toolUseID: String
    package let indexed: IndexedHistoryRef?
    package let turns: [Turn]

    package init(id: SessionID, toolUseID: String, indexed: IndexedHistoryRef?, turns: [Turn]) {
        self.id = id
        self.toolUseID = toolUseID
        self.indexed = indexed
        self.turns = turns
    }
}

/// The argument to `Compute.Stream.mcpServerFailureWarning`: one run's init
/// handshake plus its session id (the warning text names it).
package struct MCPServerWarningComputePayload: Sendable, Equatable {
    package let handshake: StreamInit
    package let sessionID: SessionID

    package init(handshake: StreamInit, sessionID: SessionID) {
        self.handshake = handshake
        self.sessionID = sessionID
    }
}

/// The argument to `Compute.Stream.enrichedFailureReason`: the jsonl-side API
/// error message plus the stream verdict's own exit-code reason.
package struct EnrichedReasonComputePayload: Sendable, Equatable {
    package let apiReason: String
    package let verdictReason: String?

    package init(apiReason: String, verdictReason: String?) {
        self.apiReason = apiReason
        self.verdictReason = verdictReason
    }
}

/// The argument to `Compute.History.match`: one session's raw lines plus the
/// search query, bundled into one DTO because a `@callable` requirement takes
/// at most one payload parameter.
package struct MatchComputePayload: Sendable, Equatable {
    package let raw: SessionRaw
    package let query: String

    package init(raw: SessionRaw, query: String) {
        self.raw = raw
        self.query = query
    }
}

/// The argument to `Compute.History.importedMeta`: the imported session's
/// catalog summary (its id and recovered cwd become the managed record's
/// identity) plus the import dialog's optional name.
package struct ImportedMetaComputePayload: Sendable, Equatable {
    package let summary: SessionSummary
    package let name: String?

    package init(summary: SessionSummary, name: String?) {
        self.summary = summary
        self.name = name
    }
}

/// The argument to `Compute.Search.mergeCatalogHits`: the fork sweep's
/// content hits, the managed catalog they merge against, and the query the
/// sweep ran for (name matching re-checks it against each record's name).
package struct MergeCatalogHitsComputePayload: Sendable, Equatable {
    package let content: [SearchHit]
    package let managed: [SessionMeta]
    package let query: String

    package init(content: [SearchHit], managed: [SessionMeta], query: String) {
        self.content = content
        self.managed = managed
        self.query = query
    }
}

// MARK: - Windowed history payloads

/// The argument to `Infrastructure.History.readSlices`: which file, which
/// stamp the ranges were indexed against (a shrunken file is stale — see
/// `IndexStamp`), and the byte ranges to read back, in request order.
package struct ReadSlicesPayload: Sendable, Equatable {
    package let ref: SessionFileRef
    package let stamp: IndexStamp
    package let ranges: [ByteRange]

    package init(ref: SessionFileRef, stamp: IndexStamp, ranges: [ByteRange]) {
        self.ref = ref
        self.stamp = stamp
        self.ranges = ranges
    }
}

/// The argument to `Compute.History.digest`: the indexed raw file plus the
/// window size (a parameter so tests can digest small fixtures with small
/// windows; production passes `ConversationWindow.size`).
///
/// `includeSidechain` keeps `isSidechain: true` lines instead
/// of skipping them — the default `false` preserves every existing normal-
/// session caller's behavior unchanged; a subagent's own transcript is
/// entirely `isSidechain: true` lines (1/3's own measurement), so its
/// hydrate/watch pipelines are the only callers that pass `true`.
package struct DigestComputePayload: Sendable, Equatable {
    package let raw: SessionRawIndexed
    package let window: Int
    package let includeSidechain: Bool

    package init(raw: SessionRawIndexed, window: Int = ConversationWindow.size, includeSidechain: Bool = false) {
        self.raw = raw
        self.window = window
        self.includeSidechain = includeSidechain
    }
}

/// The argument to `Compute.History.parseTurnSlices`: the slices being paged
/// in plus their lines, flattened in slice order (`lines.count` equals the
/// slices' total line count — the decoder regroups by each slice's count).
/// `sessionID` rides through into the `OlderTurnsParsed` Return — the
/// carrier-Return doctrine (the `DecodeToolDetailPayload` precedent): the
/// buffer-apply effect needs the key, so the Return carries it.
/// `includeSidechain` mirrors `DigestComputePayload`'s field — a subagent's
/// older-page paging must keep the same lines its own digest did.
package struct ParseTurnSlicesPayload: Sendable, Equatable {
    package let sessionID: SessionID
    package let slices: [TurnSlice]
    package let lines: [String]
    package let includeSidechain: Bool

    package init(sessionID: SessionID, slices: [TurnSlice], lines: [String], includeSidechain: Bool = false) {
        self.sessionID = sessionID
        self.slices = slices
        self.lines = lines
        self.includeSidechain = includeSidechain
    }
}

/// The argument to `Compute.History.decodeToolDetail`: the tool_use to decode
/// for, its `ToolPayloadRef` (which sides exist), and the raw lines
/// `readSlices` read back for `ref.ranges` (already read — Compute stays
/// I/O-free). The lines arrive flattened in `ref.ranges` order; the decoder
/// pairs them back onto sides (the body side first when the ref has one,
/// then the result side). `sessionID` rides through into the
/// `ToolDetailDecoded` Return — the carrier-Return doctrine: the buffer-fill
/// effect needs the key, so the Return carries it.
package struct DecodeToolDetailPayload: Sendable, Equatable {
    package let sessionID: SessionID
    package let toolUseID: String
    /// Which sides exist on disk — what the pairing consumes `lines` by.
    package let ref: ToolPayloadRef
    /// The lines read back for `ref.ranges`, in request order.
    package let lines: [String]

    package init(sessionID: SessionID, toolUseID: String, ref: ToolPayloadRef, lines: [String]) {
        self.sessionID = sessionID
        self.toolUseID = toolUseID
        self.ref = ref
        self.lines = lines
    }
}

/// Request to page one older-turn window into a session's conversation —
/// dispatched by the conversation view's top sentinel when it scrolls into
/// view. Carries only the id; the pipeline resolves the page from
/// `ConversationState.older`/`indexedRef`.
package struct LoadOlderTurnsPayload: Sendable, Equatable {
    package let id: SessionID

    package init(id: SessionID) {
        self.id = id
    }
}

/// Request to lazily decode one tool invocation's body/result into the
/// session's buffered turn — dispatched by the tool row's accordion on first
/// expansion (a filled tool never re-dispatches: the buffer is the cache).
package struct LoadToolDetailPayload: Sendable, Equatable {
    package let id: SessionID
    package let toolUseID: String

    package init(id: SessionID, toolUseID: String) {
        self.id = id
        self.toolUseID = toolUseID
    }
}

// MARK: - Composer `@`-mention

/// The argument to `Compute.FileMention.score`: the cwd's already-listed
/// workspace files plus the `@`-query typed so far (untrimmed — the empty
/// string is the top-level-listing special case, see `FileMentionCompute`).
package struct FileMentionQueryPayload: Sendable, Equatable {
    package let files: [WorkspaceFile]
    package let query: String

    package init(files: [WorkspaceFile], query: String) {
        self.files = files
        self.query = query
    }
}

/// The argument to `Compute.FileMention.resolveNavigation`: the search cwd
/// (a `String`, matching `FileMentionSearchPayload.cwd`'s existing
/// convention — Compute stays URL-free at its port boundary the same way
/// Infrastructure's `requireCwd` does) plus the untrimmed `@`-text typed so
/// far. Pure input to a pure decision — see `FileMentionNavigation`.
package struct FileMentionRawQueryPayload: Sendable, Equatable {
    package var cwd: String
    package var rawQuery: String

    package init(cwd: String, rawQuery: String) {
        self.cwd = cwd
        self.rawQuery = rawQuery
    }
}

/// The argument to `Compute.FileMention.applyDisplayPrefix`: one navigated
/// listing's already-scored matches plus the `FileMentionNavigation.navigated`
/// case's `displayPrefix`, prepended to each match's `relativePath` so the
/// composer can insert it verbatim (see `WorkspaceFile`'s doc comment).
package struct FileMentionPrefixPayload: Sendable, Equatable {
    package var matches: [FileMentionMatch]
    package var prefix: String

    package init(matches: [FileMentionMatch], prefix: String) {
        self.matches = matches
        self.prefix = prefix
    }
}

/// The identity `ComposerViewModel` mints once at construction (mirrors
/// `StreamHandle`'s "id, not resource" shape — Presentation mints identity
/// before calling, per arch-presentation) so `FileMentionState` can be keyed
/// per composer instance instead of a single global slot. That single-slot
/// design is the bug this type fixes: one shared slot could not tell "whose
/// query is this," letting a background tab's search results bleed into a
/// foreground tab's picker. One `ComposerViewModel` instance mints exactly
/// one id and reuses it for every search it ever issues; start and resume
/// composers need no distinguishing tag beyond that.
package struct ComposerMentionOwnerID: Sendable, Hashable {
    package let id: UUID

    package init(id: UUID = UUID()) {
        self.id = id
    }
}

/// Request to build the composer's `@`-mention candidates — `dispatch`ed by
/// the composer's debounced `@`-tracking on every surviving keystroke.
/// The handler is arm-and-launch: it
/// fire-and-forgets the search so one cwd's `git ls-files` listing never
/// parks the serial `CommandBus`; results land in `FileMentionState`,
/// staleness guarded by `generation`. `cwd` is the composer's *effective* working directory (not
/// necessarily the process cwd — a resume composer searches its session's
/// own cwd). `ownerID` is the calling `ComposerViewModel`'s own
/// `ComposerMentionOwnerID` — it tells `Circuit.FileMention.search` which
/// `FileMentionState.resultsByOwner` key to publish the scored candidates
/// under, so results can never bleed between composer instances.
package struct FileMentionSearchPayload: Sendable, Equatable {
    package let cwd: String
    package let query: String
    package let ownerID: ComposerMentionOwnerID
    /// The stale-write guard: the caller's
    /// `FileMentionState.generation[ownerID]` value at the moment THIS search
    /// was dispatched — minted by the caller, never re-derived by the
    /// executor. `search`'s own publish effects only write when this still
    /// equals the buffer's current generation for `ownerID`; a newer dispatch
    /// bumps it first, so an older, still-in-flight search recognizes itself
    /// as superseded instead of clobbering a fresher result — `dispatch` has
    /// no cancellation handle, so this is what guards against an in-flight
    /// search overwriting a fresher one.
    package let generation: Int

    package init(cwd: String, query: String, ownerID: ComposerMentionOwnerID, generation: Int) {
        self.cwd = cwd
        self.query = query
        self.ownerID = ownerID
        self.generation = generation
    }
}

// MARK: - Watch vocabulary

/// Request to end one session's file watch — what `SessionsViewModel` builds
/// from the handle it reads out of `WatchHandlesState` at tab-close time
/// (ABA-safe: the handle travels as read at that moment, never re-read at
/// dispatch time — the same discipline `RewindAgentPayload`'s "identity
/// travels as a parameter" precedent establishes).
package struct UnwatchSessionPayload: Sendable, Equatable {
    package let id: SessionID
    package let handle: WatchHandle

    package init(id: SessionID, handle: WatchHandle) {
        self.id = id
        self.handle = handle
    }
}

// MARK: - Subagent detection

/// The argument to `Compute.Subagent.decodeMeta`: the file ref the bytes were
/// read from (its `agentID`/`metaPath` — `transcriptPath` derives from the
/// latter), the raw `meta.json` bytes `Infrastructure.Subagent.readSubagentMeta`
/// supplied, and the parent session id the caller resolved this
/// `subagents/` directory for (meta.json's own content carries no parent
/// reference).
package struct DecodeSubagentMetaPayload: Sendable, Equatable {
    package let ref: SubagentFileRef
    package let data: Data
    package let parentSessionID: SessionID

    package init(ref: SubagentFileRef, data: Data, parentSessionID: SessionID) {
        self.ref = ref
        self.data = data
        self.parentSessionID = parentSessionID
    }
}

/// The argument to `Compute.Subagent.diffSubagents`: the subagents already
/// known (`SubagentsState.bySession[id]`) plus the freshly re-listed
/// `subagents/` entries. Bundled into one DTO because a `@callable`
/// requirement takes at most one payload parameter (the `MatchComputePayload`
/// convention).
package struct DiffSubagentsPayload: Sendable, Equatable {
    package let known: [SubagentMeta]
    package let entries: [SubagentFileRef]

    package init(known: [SubagentMeta], entries: [SubagentFileRef]) {
        self.known = known
        self.entries = entries
    }
}

// MARK: - Subagent completion detection

/// The argument to `Compute.Subagent.detectCompletions`: raw jsonl lines from
/// the PARENT session (a reload's full lines, or a single tapped line) plus
/// the parent's currently-known subagents — matched by `task-notification`
/// lines' `tool-use-id` tag against each subagent's `toolUseID`. An
/// optimization ahead of `SubagentsState.markAllRunningDone`'s settle-time
/// sweep (see that method's doc): a miss here only costs immediacy, never
/// correctness.
package struct DetectSubagentCompletionsPayload: Sendable, Equatable {
    package let lines: [String]
    package let subagents: [SubagentMeta]

    package init(lines: [String], subagents: [SubagentMeta]) {
        self.lines = lines
        self.subagents = subagents
    }
}

/// Request to drop one owner's slot from `FileMentionState.resultsByOwner` —
/// dispatched by `SessionsViewModel.pruneMentionState(forClosing:)` at the two
/// places a resume composer is permanently discarded (the vanished-session
/// sweep, `deleteSession`). Nothing else ever removes a `resultsByOwner` entry
/// once `Circuit.FileMention.search` writes it (only `.loading`/`.success`/
/// `.failed` overwrite the SAME key), so without this the map would grow
/// unbounded over a long session that resumes/closes many tabs. Fire-and-forget
/// via `kernel.dispatch` — Presentation mints no new identity here, it just
/// names the owner whose lifecycle it alone knows has ended.
package struct FileMentionReleasePayload: Sendable, Equatable {
    package let ownerID: ComposerMentionOwnerID

    package init(ownerID: ComposerMentionOwnerID) {
        self.ownerID = ownerID
    }
}

/// Request to copy one artifact's PNG to a user-chosen destination — the
/// Artifact pane's per-item download/delete gesture. The
/// `NSSavePanel` lives in Presentation (the same "confirmation dialog lives
/// in the view" split `DeleteArtifact` already established for the delete
/// confirmation); `destination` is the panel's confirmed URL, filename
/// included, so `Infrastructure.Artifact.export` only copies — it never
/// derives a name.
package struct ExportArtifactPayload: Sendable, Equatable {
    package let id: ArtifactID
    package let destination: URL

    package init(id: ArtifactID, destination: URL) {
        self.id = id
        self.destination = destination
    }
}
