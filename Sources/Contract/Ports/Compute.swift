import Foundation
import CallableMacros
import Kernel

/// Port declarations for the Compute device — pure business logic, leaf
/// handlers. The signatures take no kernel (`func op(_ payload: P) -> O`):
/// everything arrives as already-read data; I/O belongs to Infrastructure.
/// The concrete stateless structs live in the `Compute` module.

/// Decoding/matching over Claude Code's native jsonl session files. Format
/// drift never throws: unknown/malformed lines are skipped.
@callable("Compute.History")
package protocol HistoryComputing: Sendable {
    /// Reduce one session's raw lines to a catalog row: id / cwd / lastModified
    /// / turn count / first prompt. Unknown lines are skipped, never thrown.
    func summarize(_ raw: SessionRaw) -> SessionSummary
    /// Parse one session's raw lines into conversation turns (user/assistant
    /// text, tool-use summaries, thinking blocks, timestamps, usage). Unknown
    /// lines are skipped.
    func parseConversation(_ raw: SessionRaw) -> [Turn]
    /// Match one session's raw lines against a search query — case-insensitive
    /// substring over each turn's text. `nil` when no turn matches (or the
    /// query is empty/whitespace-only).
    func match(_ payload: MatchComputePayload) -> SearchHit?
    /// Compose an imported session's managed record from its catalog summary:
    /// identity and cwd from the summary, name trimmed (blank → `nil` — the
    /// `ImportSessionPayload.name` convention), fresh labels, no model, and
    /// no `lastResumedAt` — an import has no activity yet, so
    /// `SessionMeta.byRecentActivity` files it into the never-prompted tail.
    /// The import-path sibling of `Compute.Agent.startMeta`/`resumedMeta`/
    /// `forkMeta`; it lives on this device because its input is a
    /// `SessionSummary` — History-catalog vocabulary, not an agent run's.
    func importedMeta(_ payload: ImportedMetaComputePayload) -> SessionMeta
    /// The last API-error message recorded in one session's raw lines — the
    /// jsonl-side reason for a run that died *without* a stream `result`
    /// event (Claude Code writes the API failure into the session file as a
    /// synthetic assistant record, `isApiErrorMessage: true`, but exits with
    /// a bare code 1 on stdout). Scoped to the records after the last typed
    /// user instruction, so a resumed session never reports a previous run's
    /// (recovered) error as this run's death. `nil` when the current run
    /// recorded none — the stream loop's ending verdict then keeps its
    /// exit-code reason.
    func apiErrorReason(_ raw: SessionRaw) -> String?
    /// One full-file pass over an indexed read: the tail-window turns (tool
    /// payloads ref'd by byte range, never materialized), the older-turn
    /// slice index (each slice self-contained: record line + its tool_result
    /// lines), and the session-wide usage aggregate. Everything outside the
    /// window is analyzed (roles, result joins, usage) but discarded — the
    /// buffer's residency is O(window).
    func digest(_ payload: DigestComputePayload) -> ConversationDigest
    /// Re-materialize paged-in older turns from their slices' lines (flattened
    /// in slice order). Same decoding path as the digest — payloads stay
    /// ref'd, results already joined within each slice. A slice whose lines
    /// no longer parse to a turn (drift) is skipped, never thrown — the
    /// consumed-slice count still reports the *whole* page (`applyOlderPage`
    /// must shrink `older` by what was requested, not what survived).
    /// Returns the carrier `OlderTurnsParsed` (session-keyed, ready for the
    /// buffer-apply effect — the `decodeToolDetail` precedent).
    func parseTurnSlices(_ payload: ParseTurnSlicesPayload) -> OlderTurnsParsed
    /// Decode one tool invocation's body/result from the raw lines its
    /// `ToolPayloadRef` pointed at — the accordion's lazy load. Absent/
    /// undecodable sides come back `nil`, never thrown. Returns the decoded
    /// update *keyed to its session* (`ToolDetailDecoded`) — the carrier
    /// Return the buffer-fill effect places directly.
    func decodeToolDetail(_ payload: DecodeToolDetailPayload) -> ToolDetailDecoded
    /// Extract one `.base64` turn image's bytes from the raw line its
    /// `TurnImageRef` pointed at (already read back via
    /// `Infrastructure.History.readSlices` — Compute stays I/O-free): resolve
    /// `payload.imageIndex` against the line's canonical image enumeration
    /// (the same depth-first scan the extraction used) and base64-decode that
    /// block's data. `nil` on any drift — the display degrades to a
    /// placeholder, never a throw. Called at display time only (thumbnails /
    /// QuickLook / copy); the bytes are never buffered.
    func decodeTurnImage(_ payload: DecodeTurnImagePayload) -> Data?
}

/// Decoding of `claude -p` stream-json lines into `StreamEvent`s, plus the
/// stream loop's pure decisions (the loop-ending verdict, the handshake
/// health check, failure-reason composition).
@callable("Compute.Stream")
package protocol StreamComputing: Sendable {
    /// Decode one stream-json stdout line: `system/init` → `.initialized`,
    /// renderable `assistant` messages (text / tool_use / thinking blocks) →
    /// `.assistant(Turn)`, the final `result` → `.result`. Every other shape
    /// — junk, drift, system noise — decodes to `.unknown`, never throws.
    func parseEvent(_ line: String) -> StreamEvent
    /// The loop-ending rule: the final `result` event or end-of-stream ends
    /// the run; every other signal keeps the loop reading (`nil` = keep
    /// reading). Failures carry a reason:
    /// - error `result` → the CLI's own error text (e.g. "No conversation
    ///   found with session ID: …"),
    /// - nonzero exit → the exit code plus the captured stderr tail (e.g.
    ///   `env: claude: No such file or directory` for a PATH-less spawn),
    /// - exit 0 *before any stdout line* (`cursor.sawEvent == false`) → a
    ///   spawn that never became a stream must not masquerade as `.done`.
    func loopVerdict(_ update: StreamLoopUpdate) -> AgentResult?
    /// The init-handshake health check for gazzo's own permission server: a
    /// `gazzo` server reported **failed** means the spawn passed
    /// `--mcp-config`/`--permission-prompt-tool` but Claude Code could not
    /// start the server — permission prompts will be auto-denied, so the run
    /// must say so instead of silently never showing the dialog. Statuses
    /// observed live (Claude Code 2.1.x, 2026-07 smoke): a broken `command`
    /// reports `"failed"`; a healthy stdio server usually reports `"pending"`
    /// (init is emitted before the MCP handshake settles — the tool still
    /// works seconds later), sometimes `"connected"`. Only `"failed"` is a
    /// proven-dead server — warning on anything else would false-positive
    /// every healthy run. `nil` also when the server is absent entirely
    /// (absent = the spawn went flag-less, which the App-boot resolution
    /// warning already covers — this check owns only the present-but-failed
    /// case).
    func mcpServerFailureWarning(_ payload: MCPServerWarningComputePayload) -> String?
    /// Compose the final failure reason for an `.ended` verdict whose session
    /// jsonl recorded an API error (the one blind spot the stream can't
    /// explain itself — see `enrichedEndingStatus`, StreamLoop.swift): the
    /// API message headlines, the verdict's own exit-code reason follows.
    func enrichedFailureReason(_ payload: EnrichedReasonComputePayload) -> String
}

/// The agent sagas' pure decisions and compositions, one **plan** per saga:
/// each call folds the whole prepare composition (cwd verdict, effective
/// model, `SessionMeta` build, seed turns, ready `SpawnSpec`) into a carrier
/// Return (`Contract/Model/AgentPlan.swift`) that the saga pipe flows from
/// that stage on — the carrier-Return doctrine (`arch-circuit.md`): Circuit
/// only *translates* and reshapes, never composes. The `Date()`/`UUID()`
/// mints inside (`lastResumedAt`, `Turn.id`) are arch-compute's sanctioned
/// exception to determinism.
@callable("Compute.Agent")
package protocol AgentComputing: Sendable {
    /// The whole start composition, one call: everything the saga needs past
    /// this point comes back as the `StartPlan` carrier (the carrier-Return
    /// doctrine — no value ever rides "alongside" the pipe).
    /// - **cwd**: an explicit pick (`.switchTo` — chip select / Cmd+Enter /
    ///   NSOpenPanel all send one) **is** the spawn cwd, verbatim; no pick
    ///   (`.stay`) falls back to `payload.cwd` (the composer's default).
    ///   Unlike resume, any picked directory is valid — there is no session
    ///   to be scoped to yet.
    /// - **model**: prefer the composer's per-prompt pick
    ///   (`directive.modelOverride`) over the payload's session-default,
    ///   falling back to `.haiku` only if both are unknown.
    /// - **meta**: name trimmed (blank → `nil`), all-default options
    ///   persisted as `nil` (records with and without the setup card touched
    ///   read identically on disk), and `lastResumedAt` stamped now — the
    ///   field reads as "the last time a prompt was sent through this
    ///   session", which `SessionMeta.byRecentActivity` sorts the sidebar by.
    /// - **seed**: the prompt as the optimistic user `Turn`.
    func startPlan(_ payload: StartAgentPayload) -> StartPlan
    /// The whole resume composition, one call → `ResumePlan`.
    /// - **cwd verdict**: a resume **always runs in the session's own stored
    ///   cwd**. `.stay` resolves straight to it (the resume composer's chip
    ///   displays that cwd, so "no pick" means "the directory shown" — never
    ///   the app process's own working directory).
    ///   `.switchTo(path)` must *equal* it — anything else throws
    ///   `CwdMismatchError`: Claude Code's `--resume` is itself cwd-scoped
    ///   (empirically, 2.1.198: a different cwd fails with "No conversation
    ///   found with session ID"). This is the enforcement boundary
    ///   regardless of what Presentation sends.
    /// - **model**: per-prompt pick over the record's stored model, `.haiku`
    ///   only if both are unknown. What it does NOT do: rewrite
    ///   `SessionMeta.model` — a per-prompt pick is only ever a deviation
    ///   for *this* run; the session's baseline stays fixed.
    /// - **meta**: append (never replace) `appendLabels`, skipping
    ///   duplicates (append-if-absent — re-resuming with the same label
    ///   doesn't pile up copies), and bump `lastResumedAt`.
    /// - **spec**: re-applies the record's persisted `launchOptions` — the
    ///   CLI flags are per-invocation, so without this every resume would
    ///   silently drop the allowed-tools/system-prompt/… the session was
    ///   started with.
    func resumePlan(_ payload: ResumePlanComputePayload) throws -> ResumePlan
    /// The whole rewind-fork composition, one call → `RewindPlan`.
    /// - **anchor** (the fork-point rule): rewinding an edited user turn
    ///   means "keep everything strictly before it" — anchor at the **last
    ///   assistant turn preceding it** (`--resume-session-at` is inclusive
    ///   of its message). The edited id missing from `turns`, or naming a
    ///   non-user turn → `RewindTurnNotFoundError` (the buffer was replaced
    ///   under the click — e.g. a richer hydration landed mid-flight). A
    ///   preceding assistant turn exists but the *last* one carries no
    ///   `sourceUUID` → `RewindAnchorMissingError`: anchoring to an earlier
    ///   uuid would silently drop turns, and forking with no anchor would
    ///   inherit the whole history including the exchange being edited away
    ///   — refusing is the only honest verdict. No preceding assistant turn
    ///   at all (the first instruction, possibly behind tag-shaped meta user
    ///   turns) → the spec degenerates to a plain `.start` under the new id
    ///   (nothing to inherit).
    /// - **meta**: unnamed (the sidebar title falls back to the edited
    ///   instruction), fresh labels, the source's cwd, model and persisted
    ///   launch options baked in (a fork continues that conversation, so its
    ///   own future resumes keep re-applying them), `lastResumedAt` stamped.
    /// - **seed**: the inherited turn prefix (up to the anchor) plus the
    ///   edited instruction as the optimistic user turn.
    func rewindPlan(_ payload: RewindPlanComputePayload) throws -> RewindPlan
    /// The stream loop's init-reconcile composition: find the minted record
    /// in the managed catalog and rebuild it under the handshake-reported id
    /// (CLI drift — resume must target what Claude Code actually wrote).
    /// `nil` when the minted record is absent (nothing to reconcile).
    func reconciledMeta(_ payload: ReconciledMetaComputePayload) -> SessionMeta?
}

/// The Sessions pipelines' pure decisions and compositions — the delete and
/// hydration verdicts, the rename composition, and the windowed pair's
/// resolve steps (which older page to read, which tool payload to decode).
/// Circuit's Sessions sagas call these and only *translate* the returned
/// data into flow (a verdict/Optional onto a verb — the "Compute decides,
/// Circuit translates" rule, see `arch-circuit.md`).
@callable("Compute.Sessions")
package protocol SessionsComputing: Sendable {
    /// The delete guard: a session currently `.streaming` cannot be deleted —
    /// its `claude` child is still running under a Presentation-owned Task
    /// the delete pipeline cannot reach, so deleting the record would orphan
    /// the process. Every other status — including no status at all (a
    /// record that never ran this launch) — allows the delete.
    func deleteVerdict(_ status: RunStatus?) -> Bool
    /// The digest-or-skip rule for one hydration attempt: `false` means
    /// "keep what the buffer has" — never while the session is `.streaming`
    /// (the live loop owns its `ConversationState` key), and not when the
    /// file is unchanged since the last digest (same mtime as the recorded
    /// stamp — a re-digest would only discard the lazily-filled payload
    /// cache).
    func hydrationVerdict(_ payload: HydrationVerdictComputePayload) -> Bool
    /// Compose the renamed record: overwrite `name` with the payload's,
    /// trimmed, blank → `nil` (clearing the name falls back to the title
    /// chain — the same trim rule `Compute.Agent.startMeta` applies, shared
    /// inside Compute). Everything else is untouched — renaming only edits
    /// metadata.
    func renamedMeta(_ payload: RenamedMetaComputePayload) -> SessionMeta
    /// The older-page resolve for one page-in attempt: `nil` skips — a page
    /// already in flight, no older turns left, or a never-digested session
    /// (the sentinel fires on appearance, so a no-op must stay silent).
    /// Otherwise the page is `older`'s tail `ConversationWindow.size` slices
    /// (the turns adjacent to the loaded window, oldest first) plus the
    /// indexed ref to read them from.
    func olderPage(_ payload: OlderPageComputePayload) -> OlderTurnsPage?
    /// The tool-detail resolve for one accordion expansion: find the
    /// `toolUseID`'s summary in the buffered turns (newest first — the
    /// `applyToolResult` convention) and return the read request for its
    /// `payloadRef`. `nil` skips: already filled (the buffer doubles as the
    /// cache), ref-less (live-streamed turns arrive materialized), or a
    /// never-digested session.
    func toolDetailRequest(_ payload: ToolDetailRequestComputePayload) -> ToolDetailRequest?
}

/// The cross-catalog search's pure merge — the fork sweep's content hits
/// joined with the managed catalog into the unified result rows. Its own
/// device (the `Search` noun `Circuit.Search`/`SearchState` already use):
/// the merge is a cross-catalog composition against Sessions metadata, not
/// jsonl format knowledge — so it does not belong to `Compute.History`.
@callable("Compute.Search")
package protocol SearchComputing: Sendable {
    /// Merge the content hits with the managed catalog into the unified
    /// result rows:
    /// - every content hit is classified managed/native by id and carries
    ///   the managed record's name when it has one;
    /// - a managed record whose *name* matches the query but whose content
    ///   didn't produces a name-only hit (`matchCount: 0`, the name as its
    ///   snippet), ordered by its last activity (`lastResumedAt`,
    ///   `.distantPast` when never prompted);
    /// - the whole set sorts last-modified descending, id-ascending on ties
    ///   for a deterministic listing.
    /// The name needle is the query trimmed + lowercased — the same
    /// case-insensitive substring semantics as `Compute.History.match`
    /// (deliberately two implementations, cross-referenced; content matching
    /// stays format knowledge, name matching stays catalog knowledge).
    func mergeCatalogHits(_ payload: MergeCatalogHitsComputePayload) -> [CatalogSearchHit]
}

/// Pure decoding/matching for subagent detection —
/// meta.json decoding and the known-vs-listed diff. No I/O: the bytes and the
/// listing both arrive already read, from `Infrastructure.Subagent`.
@callable("Compute.Subagent")
package protocol SubagentComputing: Sendable {
    /// Decode one `agent-<id>.meta.json`'s bytes into a `SubagentMeta`. `nil`
    /// on any decode failure (missing/malformed JSON, missing required
    /// field) — a torn or drifted file degrades to "skip this entry", never
    /// a throw, mirroring `HistoryComputing`'s tolerance of format drift.
    /// `transcriptPath` is derived from `payload.ref.metaPath` (the sibling
    /// `.jsonl`), never read from the JSON content.
    func decodeMeta(_ payload: DecodeSubagentMetaPayload) -> SubagentMeta?
    /// The known-vs-listed diff: entries whose `agentID` is not already in
    /// `payload.known`, sorted `modifiedAt` ascending (`agentID` ascending on
    /// ties) — the one place this ordering is guaranteed, so a single
    /// debounced event that surfaces several new `meta.json` files at once
    /// still publishes them in a deterministic order regardless of
    /// `FileManager`'s own (unspecified) enumeration order.
    func diffSubagents(_ payload: DiffSubagentsPayload) -> [SubagentFileRef]
    /// The task-notification scan: entries in `payload.lines`
    /// shaped as a parent-jsonl/stream `task-notification` line
    /// (`origin.kind == "task-notification"`, a plain-string `message.content`
    /// carrying a `<tool-use-id>…</tool-use-id>` tag), matched against
    /// `payload.subagents` by `toolUseID`. Returns the matched agentIDs — an
    /// immediacy optimization ahead of `SubagentsState.markAllRunningDone`'s
    /// settle-time sweep, which alone guarantees every subagent eventually
    /// reaches `.done`.
    func detectCompletions(_ payload: DetectSubagentCompletionsPayload) -> [String]
}

/// The image-generation device's pure decision — request
/// normalization. No I/O, no randomness: the random fallback seed arrives
/// already minted on the payload (the `GazzoMCP` tool core injects it just
/// before calling), so the table tests stay deterministic. The production
/// caller is the `GazzoMCP` process, which calls the struct directly (a pure
/// function needs no kernel); the port stays `@callable` so the GUI bus
/// vocabulary keeps one shape per ring.
@callable("Compute.ImageGen")
package protocol ImageGenComputing: Sendable {
    /// Normalize one raw request into the concrete `GenRequest` the engine
    /// executes. A `nil` draft field resolves down the priority ladder
    /// **draft > settings override (`payload.settingsOverride`) > the
    /// `ImageModelFamily` constants** (the per-family defaults table); clamps
    /// apply to the resolved value:
    /// - **prompt/negativePrompt**: trimmed;
    /// - **width/height**: rounded to the nearest multiple of 64 (SD's
    ///   latent-grid requirement), clamped to 256…2048; `nil` → 512
    ///   (family-independent);
    /// - **steps**: ladder (family default 20 / 28 / 4), clamped to 1…150;
    /// - **cfg**: ladder (family default 7 / 1 / 1), clamped to 1…30;
    /// - **distilledGuidance**: ladder (family default nil / 3.5 / nil),
    ///   clamped to 0…30 when present; a fully-`nil` ladder stays `nil`
    ///   (the knob is unused — sd.cpp's own default holds);
    /// - **sampler**: ladder (family default `.automatic` / euler / euler);
    /// - **seed**: `draft.seed ?? fallbackSeed`, clamped non-negative
    ///   (sd.cpp reserves negatives for its own randomize sentinel — gazzo
    ///   always records the concrete seed so a result is reproducible).
    func normalize(_ payload: NormalizeGenRequestComputePayload) -> GenRequest
}

/// The Artifact browser's pure decision — sidecar decoding and
/// PNG/sidecar pairing + sort. No I/O: `Infrastructure.Artifact.scan` already
/// read the raw bytes; this device only decodes and orders them.
@callable("Compute.Artifact")
package protocol ArtifactComputing: Sendable {
    /// Decode each entry's sidecar bytes into a `GenImageMeta` (`nil` on a
    /// missing/undecodable sidecar — a metadata-less PNG still produces a
    /// row, per `ArtifactRef`'s doc) and sort the result newest first
    /// (`createdAt` — `meta.createdAt` when decodable, else the PNG's own
    /// mtime — descending, `id` descending on ties).
    func pair(_ entries: [ArtifactFileEntry]) -> [ArtifactRef]
}

/// Fuzzy incremental-search scoring over a cwd's workspace file listing — the
/// composer's `@`-mention picker (fzf-v2/nucleo-style non-contiguous
/// matching). No I/O, no kernel — `Infrastructure.Files.listFiles` already
/// read the listing.
@callable("Compute.FileMention")
package protocol FileMentionComputing: Sendable {
    /// Score and sort `payload.files` against `payload.query`, capped at 15.
    /// An empty query (or `.`/`./`) skips fuzzy matching and returns the
    /// cwd's top-level entries instead (directories first, then
    /// alphabetical) — see `FileMentionCompute`'s doc comment.
    func score(_ payload: FileMentionQueryPayload) -> [FileMentionMatch]
    /// Decide whether `payload.rawQuery` stays on the ordinary within-cwd
    /// browse/fuzzy-search path or names a `..`/absolute path stepping
    /// outside `payload.cwd` — the decision `FileMentionNavigation+Switch`
    /// translates into which branch of `fileMentionSearchPipe` runs. Pure:
    /// see `FileMentionCompute`'s doc comment for the exact split algorithm.
    func resolveNavigation(_ payload: FileMentionRawQueryPayload) -> FileMentionNavigation
    /// Prepend `payload.prefix` to every match's `WorkspaceFile.relativePath`
    /// — the navigated branch's last step, turning a `root`-relative listing
    /// back into the full display/insertion string the composer expects
    /// (see `WorkspaceFile`'s doc comment). `score`/`isDirectory` pass through
    /// unchanged.
    func applyDisplayPrefix(_ payload: FileMentionPrefixPayload) -> [FileMentionMatch]
}
