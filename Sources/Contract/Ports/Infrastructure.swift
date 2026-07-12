import Foundation
import CallableMacros
import Kernel

/// Port declarations for the Infrastructure (I/O) device ring.
///
/// Each protocol is its device's operation surface and the single source of
/// truth: `@callable` generates the typed `Symbol`s + wiring (the peer
/// `…Callable` enums). The concrete actors live in the `Infrastructure` module
/// (kept internal); they conform there and are injected as `any …Storing` /
/// `any …Processing`.
///
/// The protocols live HERE rather than in Infrastructure so the generated
/// symbols sit in Contract — letting Circuit call the devices through the mesh
/// without depending on the Infrastructure module.

/// Read-only access to Claude Code's native session storage
/// (`~/.claude/projects/<cwd-slug>/*.jsonl`). It enumerates and reads another
/// tool's files — it never writes, and treats format drift defensively.
@callable("Infrastructure.History")
package protocol HistoryStoring: Sendable {
    /// List the scope's session files as lightweight refs (path + stat only —
    /// no contents are read). Unreadable entries are skipped, never thrown.
    func list(_ scope: HistoryScope) async throws -> [SessionFileRef]
    /// Resolve one session id to its file ref, existence proven by the
    /// listing itself: list `payload.scope` first (the fast path), and when
    /// the id is not there and `payload.sweepsAll` is set, sweep `.all`. The
    /// whole-root fallback exists because a stored `cwd` doesn't always
    /// reproduce Claude Code's own project-slug — e.g. a symlinked path like
    /// `/var` → `/private/var` (discovered building
    /// `loadSessionConversationPipe`). Session ids are UUIDs, so an id match
    /// across the whole root is unambiguous, and `list` is stat-only — cheap
    /// even at whole-root scope for a one-off lookup. `nil` means genuinely
    /// missing: no file backs this session anywhere under the history root —
    /// what that *means* is the caller's translation (a browse gesture
    /// aborts silently, a select fails as `SessionNotFoundError`, a
    /// resume/rewind preflight as `SessionHistoryMissingError`).
    func resolveRef(_ payload: ResolveHistoryRefPayload) async throws -> SessionFileRef?
    /// Read one session file's jsonl lines sequentially (still undecoded —
    /// parsing is Compute's job). `nil` when the file has gone away since it
    /// was resolved — the handler catches that ONE case itself: miss
    /// severity is a fact of the calling
    /// context, not this port — `LoadMoreSessions`/`FetchSessions`/
    /// `SelectSession`/`ImportSession` each declare it fatal via their own
    /// `.pipe(read)` + Switch; `EndingReason`/`SearchCatalog` declare it soft
    /// via their own `.divert`/`.abort` Switch. A genuine read I/O error
    /// (not the vanished-file case) still throws — only the miss became a
    /// value.
    func read(_ ref: SessionFileRef) async throws -> SessionRaw?
    /// Read one session file's lines *with byte ranges* plus the stamp the
    /// ranges are valid against — the windowed hydration's read (the digest
    /// keeps only the tail; older ranges are read back via `readSlices`).
    /// Throws if the file has gone away.
    func index(_ ref: SessionFileRef) async throws -> SessionRawIndexed
    /// Read specific byte ranges back from a previously indexed file, in
    /// request order (older-page turns, lazy tool payloads). Throws
    /// `StaleHistoryIndexError` when the file shrank below the stamp's size
    /// (rewritten — every offset void); a grown file is fine (append-only).
    func readSlices(_ payload: ReadSlicesPayload) async throws -> [String]
    /// Begin watching one session file for external writes — a kqueue
    /// `DispatchSourceFileSystemObject` on the file's own FD
    /// (never a directory-level or whole-project sweep), scoped to exactly
    /// the caller's open tab. `nil` when the file cannot be opened (already
    /// gone, or never existed) — the handler catches that case itself: miss
    /// severity is a fact
    /// of the calling context — `WatchSession` declares it fatal via its
    /// own `.pipe(watch)` + Switch; `WatchTranscript` declares it soft via
    /// its own wait-vs-vanished Switch.
    func watch(_ ref: SessionFileRef) async throws -> WatchHandle?
    /// Await the handle's next low-level change signal: `.changed`
    /// (write/extend), `.vanished` (delete/rename), or `.stopped`
    /// immediately for an unknown/already-`unwatch`ed handle — a caller must
    /// never be parked on a continuation that will never resume.
    func nextChange(_ handle: WatchHandle) async throws -> SessionFileChangeSignal
    /// End one watch (idempotent). Resolves any pending `nextChange`
    /// immediately with `.stopped`, and every later `nextChange` on this
    /// handle returns `.stopped` too.
    func unwatch(_ handle: WatchHandle) async
}

/// Detection of Agent/Task subagents launched under one managed session's
/// native `subagents/` directory — a staged kqueue
/// watch (`<projectDir>` → `<sessionId>/` → `subagents/`, escalating as each
/// level appears; the staging itself never crosses this port — a single
/// `SubagentWatchHandle` per arm, unchanged for its whole lifetime). Shares
/// `ClaudeHistoryStore`'s read-only `~/.claude/projects` access — no new
/// Infrastructure type.
@callable("Infrastructure.Subagent")
package protocol SubagentStoring: Sendable {
    /// List one session's `subagents/` directory entries (path + mtime only —
    /// contents unread). Neither the session's own `<sessionId>/` directory
    /// nor its `subagents/` child needs to exist yet — a miss at either level
    /// yields an empty list, never a throw (`HistoryStoring.list`'s
    /// "unreadable/missing is skip" convention). `<projectDir>` is derived
    /// from the session's own native `SessionFileRef.path`'s dirname (never
    /// re-derived from cwd — the same symlink-mismatch reason
    /// `resolveRef`'s `sweepsAll` fallback exists for).
    func listSubagents(_ sessionID: SessionID) async throws -> [SubagentFileRef]
    /// Read one `agent-<id>.meta.json` file's raw bytes (still undecoded —
    /// parsing is `Compute.Subagent.decodeMeta`'s job). `nil` when the file
    /// has gone away since it was listed (rare: meta.json is write-once,
    /// never rewritten while its parent session's history lives) — the sole
    /// caller (`WatchSubagents.swift`'s per-file fan-out) already swallows
    /// this into a skip via `try?`, so the miss is a plain value: the
    /// route — skip this one file, the sweep continues — makes the miss
    /// reifiable as a value; contrast `HistoryStoring.read`, whose
    /// `SessionNotFoundError` other call sites rely on propagating, so it
    /// keeps throwing.
    func readSubagentMeta(_ ref: SubagentFileRef) async throws -> Data?
    /// Begin a staged watch over one session's subagent directory tree.
    /// Watch-then-list ordering is this call's own responsibility: it opens
    /// whichever level currently exists (deepest-first: `subagents/` →
    /// `<sessionId>/` → `<projectDir>`) BEFORE returning, so a caller that
    /// lists immediately after this returns cannot miss anything that
    /// appeared in between. Throws `SessionNotFoundError` if the session
    /// cannot be resolved to any project directory at all (no native jsonl
    /// anywhere under the history root — the pathological case; a session
    /// whose tab is already open should already have one).
    func watchSubagents(_ sessionID: SessionID) async throws -> SubagentWatchHandle
    /// Await the handle's next signal: `.entriesChanged` (re-list — fired
    /// uniformly whether the change was new `subagents/` content or a
    /// deeper level's first appearance), `.vanished` (the currently-watched
    /// level's own directory vanished — terminal, no re-arm at any stage),
    /// or `.stopped` immediately for an unknown/already-`unwatch`ed handle.
    func nextSubagentChange(_ handle: SubagentWatchHandle) async throws -> SubagentWatchSignal
    /// End one watch (idempotent). Resolves any pending `nextSubagentChange`
    /// immediately with `.stopped`, and every later call on this handle does
    /// too.
    func unwatchSubagents(_ handle: SubagentWatchHandle) async
}

/// The gazzo-managed session store — `~/.gazzo/sessions/<id>.json`, flock-guarded
/// so the later `GazzoMCP` process can share it safely.
@callable("Infrastructure.Sessions")
package protocol SessionStoring: Sendable {
    /// List every gazzo-managed session's metadata from `~/.gazzo/sessions`
    /// (lightweight catalog read; unreadable files are skipped, never thrown).
    func listManaged() async throws -> [SessionMeta]
    /// Persist one session's metadata (flock-guarded read-modify-write) —
    /// creates or overwrites `~/.gazzo/sessions/<id>.json`.
    func save(_ meta: SessionMeta) async throws
    /// Resolve a `SessionRef` (id or name) to its
    /// managed record. `nil` when neither an id nor a name matches — the
    /// handler catches that ONE case itself: miss severity is a fact of the calling context, not this
    /// port — `ResumeAgent`/`RewindAgent`/`RenameSession`/`WatchSession`/
    /// `ReloadConversationStages` each declare it fatal via their own
    /// `.pipe(resolve)` + Switch; `EndingReason` declares it soft via its own
    /// `.divert` Switch. Still throws `SessionNameAmbiguousError` when a
    /// name matches more than one record — that is a distinct failure kind
    /// (found too much, not a miss), never swallowed into the Optional.
    func resolve(_ ref: SessionRef) async throws -> SessionMeta?
    /// Assert an id has no managed record yet — the import preflight
    /// (importing an already-managed id would silently overwrite its
    /// `~/.gazzo/sessions/<id>.json`; re-import is not the same operation as
    /// edit). Reads the on-disk catalog fresh, never a buffer snapshot: the
    /// `~/.gazzo` store is shared with the later `GazzoMCP` process, so only
    /// the disk can answer "is this id managed *now*". Throws
    /// `SessionAlreadyManagedError`. An existence check is I/O — it lives
    /// here, never in a Circuit guard (the `Files.requireCwd` precedent).
    func requireUnmanaged(_ id: SessionID) async throws
    /// Permanently remove one managed session's record — same flock-guarded
    /// critical section as `save`/`listManaged`. Idempotent: deleting an id
    /// with no record is a no-op, not an error (a retried delete after a
    /// prior success must not surface a spurious failure).
    func delete(_ id: SessionID) async throws
}

/// The gazzo-managed settings store — the single `~/.gazzo/settings.json`
/// file, flock-guarded with the same `.gazzo.lock` sentinel as the sessions
/// store (the later-phase `GazzoMCP` process shares the `~/.gazzo` root, so
/// cross-process safety is built in from day one).
@callable("Infrastructure.Settings")
package protocol SettingsStoring: Sendable {
    /// Read the persisted settings. A missing file or a decode failure falls
    /// back to `GazzoSettings()`, never a throw — settings must not stop the
    /// app from booting.
    func load() async throws -> GazzoSettings
    /// Persist the whole settings value (flock-guarded critical section,
    /// atomic write) — creates or overwrites `~/.gazzo/settings.json`.
    func save(_ settings: GazzoSettings) async throws
}

/// The app-side surface of the shared permissions queue —
/// `~/.gazzo/permissions/{requests,responses}/<id>.json`, the file rendezvous
/// between the `GazzoMCP` server (which writes requests and awaits responses;
/// its process-local surface is `PermissionsRequesting` in the Infrastructure
/// module — it never crosses this bus) and the GUI dialog. Write-once files
/// with unique basenames, replaced atomically (temp + rename) — no
/// read-modify-write, so no flock (unlike the sessions store).
@callable("Infrastructure.Permissions")
package protocol PermissionsStoring: Sendable {
    /// List the pending permission requests (every decodable
    /// `requests/<id>.json`), oldest first (`requestedAt` ascending, id as
    /// the tiebreak). Malformed/unreadable files are skipped, never thrown —
    /// one torn request must not hide the rest of the queue.
    func listRequests() async throws -> [PermissionRequest]
    /// Answer one request: write `responses/<id>.json` (atomic temp+rename —
    /// the awaiting `GazzoMCP` poll never sees a torn file), then remove the
    /// request file (best effort). Response first, so a crash between the two
    /// can only leave a stale request behind (re-answered or swept), never a
    /// lost answer.
    func respond(_ payload: RespondPermissionPayload) async throws
    /// Delete stale queue files (both directories) — anything older than the
    /// server's await window plus slack, i.e. files whose asking process has
    /// long since timed out and denied. Runs at the head of every `ingest`,
    /// so app launch doubles as the startup sweep.
    func sweep() async throws
}

/// The app-side surface of the shared choices queue —
/// `~/.gazzo/choices/{requests,responses}/<id>.json`, the file rendezvous
/// between the `GazzoMCP` server (which writes `ask_choice` requests and
/// awaits selections; its process-local surface is `ChoicesRequesting` in the
/// Infrastructure module — it never crosses this bus) and the GUI's inline
/// question card. Same write-once temp+rename discipline as the permissions
/// queue (unique basenames, atomic replace, no read-modify-write, no flock) —
/// only the request/response shapes differ, so it rides its own directory
/// rather than a `kind` field mixed into the permissions queue.
@callable("Infrastructure.Choices")
package protocol ChoicesStoring: Sendable {
    /// List the pending choice requests (every decodable
    /// `requests/<id>.json`), oldest first (`requestedAt` ascending, id as
    /// the tiebreak). Malformed/unreadable files are skipped, never thrown —
    /// one torn request must not hide the rest of the queue.
    func listRequests() async throws -> [ChoiceRequest]
    /// Answer one request: write `responses/<id>.json` (atomic temp+rename —
    /// the awaiting `GazzoMCP` poll never sees a torn file), then remove the
    /// request file (best effort). Response first, so a crash between the two
    /// can only leave a stale request behind (re-answered or swept), never a
    /// lost answer.
    func respond(_ payload: RespondChoicePayload) async throws
    /// Delete stale queue files (both directories) — anything older than the
    /// server's await window plus slack, i.e. files whose asking process has
    /// long since timed out. Runs at the head of every `ingest`, so app
    /// launch doubles as the startup sweep.
    func sweep() async throws
}

/// Workspace file listing for the composer's `@`-mention picker — tracked +
/// untracked-but-not-ignored files under a git cwd (`git ls-files
/// --recurse-submodules` + `--others --exclude-standard`; gitignored entries
/// are always excluded, no configurable toggle), or a plain recursive
/// enumeration (`.git`/`.svn`/`.hg`/`.bzr` pruned) for a non-git cwd.
/// Memory-cached per cwd (a cwd change discards the previous entry) — no
/// mtime-diff invalidation, no ripgrep bundling (a deliberate scope
/// reduction from Claude Code's own `@`-mention implementation).
@callable("Infrastructure.Files")
package protocol FileListing: Sendable {
    /// List every tracked/untracked-but-visible file and directory under
    /// `cwd`, relative paths (forward-slash separated, no leading `./`).
    /// Throws `CwdNotFoundError` when `cwd` does not exist; a `git`
    /// invocation failure (not a repo, `git` not on `PATH`) degrades to the
    /// `FileManager` fallback rather than throwing.
    func listFiles(_ cwd: URL) async throws -> [WorkspaceFile]
    /// Assert one working directory exists (and is a directory) — the agent
    /// sagas' spawn preflight (`SpawnSpec.cwd` is documented "must exist",
    /// and `Process.run()`'s own failure for a vanished cwd is opaque).
    /// Checked *before* any persist, so a doomed run wastes no record write.
    /// Throws `CwdNotFoundError`. An existence check is I/O — it lives here,
    /// never in a Circuit guard (arch-circuit's decisions/effects rule).
    func requireCwd(_ cwd: String) async throws
    /// List `dir`'s immediate children only (no recursion, no git, no cache —
    /// the `..`/absolute `@`-navigation branch's listing step;
    /// `resolveNavigation` has already worked out which directory to browse,
    /// so this is one cheap syscall, not worth the git-listing cache's TTL
    /// machinery). **Never throws** — deliberately, unlike `listFiles`/
    /// `requireCwd`'s precondition-style throws: a mistyped `..`-navigation
    /// target (a typo mid-path, a directory that doesn't exist) is an
    /// ordinary, constantly-occurring condition while the user is still
    /// typing, and must degrade to `[]` (the picker's existing "No matching
    /// files") rather than raise `searchFileMentions`'s catch-all error
    /// banner. Returns `[]` for anything that isn't a readable directory.
    func listDirectory(_ dir: URL) async -> [WorkspaceFile]
}

/// The local image-generation engine (MCP-internalized) — the
/// one owner of the `sd_ctx_t*`: model load/free, the blocking
/// `generate_image` run on a dedicated thread, the global progress-callback
/// trampoline, PNG + sidecar output under `~/.gazzo/images`, and the
/// `~/.gazzo/models` catalog (RO). Only ids and value types leave the actor
/// — the context pointer and the raw RGB buffers never do. Strictly serial
/// (one generation at a time): `sd_set_progress_callback` is process-global,
/// so each process must hold a single instance; *cross*-process generation
/// is serialized by the `~/.gazzo/imagegen/engine.lock` flock the `GazzoMCP`
/// tool acquires around load+generate. The production caller is the
/// `GazzoMCP` process's `generate_image` tool, which drives the actor
/// directly (plain `async throws` — no kernel). Built without the sd.cpp
/// static libs (`scripts/build-sdcpp.sh` never ran), the stub impl still
/// lists models but throws `ImageGenUnavailableError` for everything else.
@callable("Infrastructure.ImageGen")
package protocol ImageGenProcessing: Sendable {
    /// List `~/.gazzo/models`'s models as lightweight specs (paths + stat
    /// only), name-ascending: bare gguf/safetensors files as single-file
    /// `.sd` refs, subdirectories as multi-component FLUX specs (component
    /// roles resolved by the catalog's file-name heuristic — see
    /// `ImageModelCatalog`; a directory the heuristic cannot complete is
    /// still listed, failing only at `loadModel` with the named
    /// `ImageGenModelSpecError`). A missing root yields an empty list,
    /// never a throw (the `HistoryStoring.list` skip convention).
    func listModels() async throws -> [ModelRef]
    /// Ensure one model is loaded in the engine (`new_sd_ctx`,
    /// `flash_attn = true` — measured ~4x faster than without on M1).
    /// Blocking (seconds to minutes) but run on a
    /// dedicated thread, so the actor stays responsive. **Idempotent on the
    /// same path**: the ref already resident is a no-op (the tool's lazy-load
    /// rule — reloading identical weights every call would cost minutes for
    /// nothing); a *different* ref replaces the loaded model (freeing its
    /// context first — the unload→load switch). Throws
    /// `ImageGenEngineBusyError` while a generation is running (never
    /// `free_sd_ctx` under a live `generate_image`),
    /// `ImageGenModelSpecError` for an incomplete/ambiguous multi-component
    /// spec (checked before the C boundary), `ImageGenModelLoadError` when
    /// `new_sd_ctx` fails.
    func loadModel(_ ref: ModelRef) async throws
    /// Free the loaded context (idempotent — no model loaded is a no-op).
    /// Throws `ImageGenEngineBusyError` while a generation is running.
    func unloadModel() async throws
    /// Begin one generation job: validates the engine is ready and idle,
    /// then returns immediately — the blocking `generate_image` runs on a
    /// dedicated thread, and every subsequent signal (per-step progress, the
    /// terminal outcome) arrives via `nextEvent`. On completion the engine
    /// copies the RGB out, frees the C images at once, writes
    /// `~/.gazzo/images/<jobID>.png` and the `<jobID>.json` sidecar
    /// (temp+rename) before emitting `.finished`.
    func startGeneration(_ payload: StartGenerationPayload) async throws
    /// Await the job's next signal: `.progress` per sampler step, or one of
    /// the three terminal chunks (`.finished`/`.failed`/`.cancelled`) — after
    /// which the job's queue is released and further reads throw
    /// `ImageGenJobUnknownError` (the generation loop stops at the terminal
    /// chunk, so a correct loop never sees that throw).
    func nextEvent(_ jobID: GenJobID) async throws -> ImageGenChunk
    /// Cancel the running generation (`sd_cancel_generation`, thread-safe —
    /// it only flips an atomic flag inside the library). Idempotent: nothing
    /// running is a no-op. The aborted run surfaces through the job's own
    /// `nextEvent` stream as `.cancelled`.
    func cancelGeneration() async throws
}

/// The image-model preset downloader — fetches a
/// curated preset's components from their upstream URLs into
/// `~/.gazzo/models/<dir>/`, the directory layout `ImageModelCatalog`
/// already reads. All work happens under a hidden staging directory
/// (`~/.gazzo/models/.staging/<dir>/`) and is renamed into place only after
/// EVERY component landed — a partial download must never surface as an
/// incomplete model directory the catalog would list and fail to load. Only
/// ids and value types cross the bus: the `URLSession` and its download
/// tasks stay inside the actor.
@callable("Infrastructure.ModelDownload")
package protocol ModelDownloading: Sendable {
    /// Begin one preset download and hand back its `DownloadHandle` id —
    /// returns as soon as the prechecks pass; every subsequent signal
    /// arrives via `nextEvent`. Prechecks (thrown here, before any network):
    /// `~/.gazzo/models/<dir>/` must not already exist
    /// (`ModelAlreadyInstalledError` — never overwrite an install), and the
    /// volume must hold the preset's estimated total × 1.1
    /// (`ModelDownloadDiskFullError`). A stale staging residue from an
    /// earlier crashed/failed attempt is deleted first — resume is out of
    /// scope, every attempt starts clean.
    func start(_ preset: ModelDownloadPreset) async throws -> DownloadHandle
    /// Await the download's next signal: `.progress` (throttled — ≥1% growth
    /// or a few hundred ms since the last emit), `.componentDone` per
    /// component in preset order, then exactly one terminal chunk
    /// (`.completed` after the staging→models rename / `.failed` with the
    /// staging cleaned up / `.cancelled`) — after which the handle is
    /// released and further reads throw `ModelDownloadHandleUnknownError`
    /// (the download loop stops at the terminal chunk, so a correct loop
    /// never sees that throw). The `ImageGenProcessing.nextEvent` shape.
    func nextEvent(_ handle: DownloadHandle) async throws -> ModelDownloadEvent
    /// Cancel the handle's download: aborts the in-flight transfer and
    /// deletes the staging directory; the run surfaces `.cancelled` through
    /// its own `nextEvent` stream. Idempotent — an unknown/already-finished
    /// handle is a no-op.
    func cancel(_ handle: DownloadHandle) async
}

/// Read-only(ish) access to the generated-image gallery under
/// `~/.gazzo/images` — enumerates `<id>.png`/`<id>.json` pairs
/// `Infrastructure.ImageGen.startGeneration` wrote, deletes them on request,
/// and copies one out to a user-chosen destination (`export`, the per-item
/// download/delete gesture). Shares the same directory `SDEngine` writes to, but
/// this port never generates — it only browses what is already on disk. Format
/// knowledge (the sidecar's `GenImageMeta` shape) stays out of this port:
/// `scan` hands back raw, still-undecoded bytes; `Compute.Artifact` does the
/// decoding/pairing.
@callable("Infrastructure.Artifact")
package protocol ArtifactStoring: Sendable {
    /// Enumerate every `<id>.png` under `~/.gazzo/images` paired with its
    /// sidecar's raw bytes (`nil` when the sidecar is missing/unreadable) and
    /// the PNG's own mtime (the createdAt fallback). Temp+rename staging
    /// files (`.tmp-*`) are never listed. A missing images directory (no
    /// generation has ever completed) yields `[]`, never a throw (the
    /// `HistoryStoring.list` skip convention).
    func scan() async throws -> [ArtifactFileEntry]
    /// Delete one artifact's PNG + sidecar pair. The sidecar's removal is
    /// best-effort (a metadata-less entry has none to begin with); a missing
    /// PNG is a no-op, not a throw — idempotent, mirroring
    /// `SessionStoring.delete`.
    func delete(_ id: ArtifactID) async throws
    /// Copy `<id>.png` to `payload.destination` — the download gesture's
    /// write. Overwriting an existing destination is `removeItem` then
    /// `copyItem` (never `replaceItemAt(_:withItemAt:)`, whose `withItemAt:`
    /// side is MOVED to perform the replace — passing the original
    /// `~/.gazzo/images/<id>.png` there would delete the gallery's own copy).
    /// Throws if the source PNG is missing (e.g. deleted moments earlier).
    func export(_ payload: ExportArtifactPayload) async throws
    /// Begin watching `~/.gazzo/images` (created if absent — this side owns
    /// `~/.gazzo`). Opens its kqueue BEFORE returning, so a caller that scans
    /// immediately after this returns cannot miss a write that landed in
    /// between (the `SubagentStoring.watchSubagents` ordering).
    func watch() async throws -> ArtifactWatchHandle
    /// Await the handle's next signal: `.changed` on any directory mutation,
    /// `.stopped` immediately for an unknown/already-`unwatch`ed handle or a
    /// cancelled caller Task.
    func nextChange(_ handle: ArtifactWatchHandle) async throws -> ArtifactWatchSignal
    /// End one watch (idempotent). Resolves any pending `nextChange`
    /// immediately with `.stopped`, and every later call on this handle does
    /// too.
    func unwatch(_ handle: ArtifactWatchHandle) async
}

/// Disk cache for materialized `.base64` turn-image bytes (the "pass a path,
/// not bytes" scheme): gazzo never carries image bytes through `kernel.buffer` —
/// `Circuit.TurnImages.materialize` decodes once and writes here, publishing
/// only the resulting path into `TurnImagesState` as a lightweight token.
/// Rooted at `~/.gazzo/turn-image-cache/<sessionID>/`, one subdirectory per
/// session so a whole session's cache can be dropped in one `removeItem`
/// (`sweep`, wired into `Circuit.Sessions.delete`'s saga).
@callable("Infrastructure.TurnImageCache")
package protocol TurnImageCaching: Sendable {
    /// Write `payload.data` under the session's subdirectory, named
    /// `payload.fileName` (Circuit's own sanitized-ref-id + extension —
    /// this port is a dumb disk write, it does no naming). Idempotent: a
    /// file already at the computed path is left as-is (the caller already
    /// knows a re-materialize of the same ref would write identical bytes)
    /// and its path is returned without a rewrite.
    func write(_ payload: TurnImageCacheWritePayload) async throws -> String
    /// Delete one session's whole cache subdirectory — a no-op if it was
    /// never created (nothing was ever materialized for that session).
    func sweep(_ sessionID: SessionID) async throws
}

/// The `claude` CLI process device: spawn `claude -p` children, read stdout
/// line-by-line, observe exits. Only ids cross the bus — the `Process` and its
/// pipes stay inside the actor. Leaf: no parsing (raw `String` lines out), no
/// orchestration — the divert loop in Circuit owns the cadence.
@callable("Infrastructure.Agent")
package protocol AgentProcessing: Sendable {
    /// Launch one `claude -p` child (stream-json stdout, cwd from the spec)
    /// and hand back its `StreamHandle` id. Throws if the executable cannot
    /// be launched.
    func spawn(_ spec: SpawnSpec) async throws -> StreamHandle
    /// The next stdout line of the handle's child, or `.eof(exitCode)` once
    /// the stream ends and the child has exited. If the calling Task is
    /// cancelled while a read is pending, the child is terminated (reaped —
    /// no zombies) and the cancellation propagates.
    func readLine(_ handle: StreamHandle) async throws -> StreamChunk
    /// Terminate the handle's child if it is still running, await its exit,
    /// and release the handle. Idempotent — an unknown/already-released
    /// handle is a no-op. The executors call this on every exit path (normal,
    /// failed, cancelled) so a run can never leak a process.
    func stop(_ handle: StreamHandle) async throws
}
