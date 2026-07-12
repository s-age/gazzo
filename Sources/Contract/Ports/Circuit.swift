import Foundation
import CallableMacros
import Kernel

/// Port declarations for the Circuit device — the orchestration layer.
///
/// Circuit is "just a circuit": it routes between other devices via the kernel
/// (`Compute.*` for logic, `Infrastructure.*` for I/O) and enforces flow rules,
/// but holds no business logic itself. Its operations are *composing* — they
/// take the `Kernel` (`func op(_ kernel: Kernel, _ payload: P) async throws`,
/// Void-returning, forward-only: results are published into the buffer) — which
/// `@callable` binds via the composing `register` overload. The conforming
/// types live in the `Circuit` module and delegate to the saga functions there.

/// The spy orchestration surface — browsing/importing Claude Code's native
/// sessions into `SpyState`.
@callable("Circuit.Spy")
package protocol SpyCircuiting: Sendable {
    /// Rebuild the spy catalog for the payload's scope: list the native session
    /// files, read + summarize them in parallel (fork), publish into SpyState.
    func fetchSessions(_ kernel: Kernel, _ payload: FetchSessionsPayload) async throws
    /// Page in the next `SpyCatalog.pageSize` sessions from `SpyState.remainingRefs`
    /// (the tail of the last full listing): read + summarize them in parallel
    /// (fork), append into SpyState.summaries. Skips silently when a page is
    /// already in flight or nothing remains.
    func loadMoreSessions(_ kernel: Kernel, _ payload: LoadMoreSpySessionsPayload) async throws
    /// Preview one native session: read + parse its conversation, publish it as
    /// SpyState.preview and mark it SpyState.selectedID.
    func selectSession(_ kernel: Kernel, _ payload: SelectSessionPayload) async throws
    /// Import one native session into gazzo's managed store: read + summarize
    /// it, persist a SessionMeta record, append it to SessionsState. Fails if
    /// the id is already managed.
    func importSession(_ kernel: Kernel, _ payload: ImportSessionPayload) async throws
}

/// The cross-catalog search surface — one query over both the gazzo-managed
/// sessions (name + jsonl content) and the unmanaged native ones (content),
/// publishing unified hits into `SearchState`. Its own device (not a
/// `Circuit.Spy` operation) because the search spans both panes' catalogs —
/// it belongs to neither.
@callable("Circuit.Search")
package protocol SearchCircuiting: Sendable {
    /// Search the whole catalog for the payload's query: list every native
    /// session file (`.all` — never scope-narrowed), read + match each in
    /// parallel (fork; a single unreadable file is swallowed rather than
    /// aborting the sweep), merge in managed name-only matches, publish the
    /// unified hits into SearchState (clearing `isSearching`).
    func catalog(_ kernel: Kernel, _ payload: SearchCatalogPayload) async throws
}

/// The agent orchestration surface — the long-running start/resume/rewind
/// sagas that `.divert` into the shared stream loop, publishing into
/// `ConversationState`, plus the short `stop` command that ends a run.
///
/// start/resume/rewind are arm-and-launch: `dispatch`ed from a per-session `Task` in Presentation,
/// which separately observes their end via `ActiveRunsState.handles[id]`
/// (`kernel.call` is test-only now) — the conformance methods themselves
/// fire-and-forget the stream loop into a detached `Task` (see
/// `AgentCircuit`'s doc comment in `Sources/Circuit/Circuit.swift`), so the
/// serial `CommandBus` is never blocked for the stream's whole lifetime.
/// `stop` is the opposite: a short command on the normal `dispatch` path.
@callable("Circuit.Agent")
package protocol AgentCircuiting: Sendable {
    /// Start a new agent session: compose the whole prepare in one Compute
    /// call (`Compute.Agent.startPlan`), persist the `SessionMeta`, mark it
    /// `.streaming`, spawn `claude -p`, publish the run's `StreamHandle`
    /// into `ActiveRunsState`, then divert into the shared stream loop until
    /// the final `result`/EOF. Void-returning — every result (turns, status,
    /// usage) is published into `ConversationState`.
    func start(_ kernel: Kernel, _ payload: StartAgentPayload) async throws
    /// Resume a managed session with a follow-up instruction: resolve
    /// `payload.id`, preflight the native jsonl, compose the whole prepare in
    /// one Compute call (`Compute.Agent.resumePlan` — cwd verdict, effective
    /// model, labels appended, `lastResumedAt` bumped), persist it, spawn
    /// `claude -p --resume <id>`, publish the handle, then divert into the
    /// SAME shared stream loop `start` uses. Void-returning — every result
    /// is published into `ConversationState`.
    func resume(_ kernel: Kernel, _ payload: ResumeAgentPayload) async throws
    /// Branch a NEW session off a managed one, rewound to just before the
    /// payload's edited user turn (a rewind): resolve the source,
    /// preflight its native jsonl, compose the whole fork in one Compute
    /// call (`Compute.Agent.rewindPlan` — anchor, new `SessionMeta` on the
    /// source's model/cwd, inherited seed), persist it, spawn `claude -p
    /// --resume <source> --fork-session --session-id <new>
    /// [--resume-session-at <uuid>]`, publish the handle, then divert into
    /// the SAME shared stream loop. Void-returning — every result is
    /// published into `ConversationState` under the NEW id; the source
    /// session is never touched.
    func rewind(_ kernel: Kernel, _ payload: RewindAgentPayload) async throws
    /// Stop a running session: look its `StreamHandle` up in
    /// `ActiveRunsState` (no entry → silently done — the run already ended),
    /// settle the session `.stopped` **before** terminating (ordering is the
    /// primary defense against the loop's EOF verdict publishing
    /// `.failed("exited …")` over it; `ConversationState.settle`'s terminal
    /// invariant is the backstop), then `Infrastructure.Agent.stop`
    /// (idempotent SIGTERM + reap) and clear the entry. The user-facing Stop
    /// affordance — Task cancellation remains only as quit-time teardown.
    func stop(_ kernel: Kernel, _ id: SessionID) async throws
}

/// The managed-session-list orchestration surface — keeping `SessionsState`
/// aligned with the on-disk `~/.gazzo` store.
@callable("Circuit.Sessions")
package protocol SessionsCircuiting: Sendable {
    /// Hydrate `SessionsState.sessions` from the on-disk managed-session
    /// store (`Infrastructure.Sessions.listManaged`). Dispatched once at App
    /// boot; the Sessions pane and the spy's managed-session exclusion both
    /// read the result.
    func hydrate(_ kernel: Kernel) async throws
    /// Load one managed session's persisted conversation from its native
    /// jsonl (resolve the record → index the file → digest) into
    /// `ConversationState` — the hydrate-on-select path for sessions with no
    /// live stream this launch (app restart, imports). One full-file pass
    /// publishes the tail window, the older-turn index, and the usage
    /// aggregate; residency is O(window). Never clobbers a session that is
    /// currently `.streaming`, and skips when the file is unchanged since the
    /// last digest (stamp compare). A session whose native file is gone
    /// (never ran, history purged) loads nothing, silently.
    func loadConversation(_ kernel: Kernel, _ payload: LoadConversationPayload) async throws
    /// Page one older-turn window (`ConversationWindow.size` slices) into the
    /// session's conversation — the infinite scroll's top-sentinel dispatch.
    /// Skips silently while a page is already loading, when no older turns
    /// remain, or when the session was never digested. A stale index (file
    /// rewritten) re-digests instead of failing.
    func loadOlderTurns(_ kernel: Kernel, _ payload: LoadOlderTurnsPayload) async throws
    /// Lazily decode one tool invocation's body/result into the session's
    /// buffered turn — the tool accordion's first-expansion dispatch. The
    /// filled payload stays in the buffer (cache); an already-filled tool or
    /// a ref-less one skips silently. A stale index re-digests instead of
    /// failing.
    func loadToolDetail(_ kernel: Kernel, _ payload: LoadToolDetailPayload) async throws
    /// Permanently remove one managed session's record: refuses (throws
    /// `SessionStreamingCannotDeleteError`) while the session is
    /// `.streaming` — stop it first. Otherwise deletes the on-disk record
    /// (`Infrastructure.Sessions.delete`) and removes it from both
    /// `SessionsState` and `ConversationState` (turns + status, keyed maps).
    func delete(_ kernel: Kernel, _ payload: DeleteSessionPayload) async throws
    /// Rename one managed session's record: resolves it, overwrites
    /// `SessionMeta.name` (blank clears it), persists the record
    /// (`Infrastructure.Sessions.save`), and replaces its row in
    /// `SessionsState.sessions`. No streaming guard — unlike `delete`,
    /// renaming only touches metadata and is safe on a `.streaming` session.
    func rename(_ kernel: Kernel, _ payload: RenameSessionPayload) async throws
    /// Begin watching one open tab's native jsonl for external writes — a
    /// kqueue watch, re-armed after every reload, until
    /// `unwatchSession` ends it or the file vanishes. Void-returning and
    /// long-running like the divert loop, arm-and-launch:
    /// `SessionsViewModel` `dispatch`es it from a
    /// per-tab `Task` (`watchTasks`) and observes its end via
    /// `WatchHandlesState.handles[id]`, never `kernel.call`, which is
    /// test-only now. The exit reason lands in `WatchHandlesState.lastExit`,
    /// not the call's return value — the reconciler reads it from there.
    func watchSession(_ kernel: Kernel, _ id: SessionID) async throws
    /// End one open tab's file watch (tab close, orphan-tab sweep) — a short
    /// command on the normal `dispatch` path, mirroring `Circuit.Agent.stop`.
    /// `payload.handle` must be the handle the caller read at close time (the
    /// ABA guard) — never re-resolved at dispatch time.
    func unwatchSession(_ kernel: Kernel, _ payload: UnwatchSessionPayload) async throws
}

/// The subagent-detection orchestration surface — keeping
/// `SubagentsState` aligned with what's on disk under one managed
/// session's `subagents/` directory. Its own device noun (`Subagent`),
/// reused across every ring per `arch.md`'s "pick a noun once" rule — the
/// `loadConversation`/`watchTranscript`-shaped operations below join this
/// same namespace.
@callable("Circuit.Subagent")
package protocol SubagentCircuiting: Sendable {
    /// Begin watching one parent session's `subagents/` directory tree for
    /// newly detected Agent/Task subagents: a staged kqueue watch
    /// (`<projectDir>` → `<sessionId>/` → `subagents/`), running an initial
    /// list+diff+publish pass before its first wait, then re-running that
    /// same pass on every `.entriesChanged` signal, until the watched level
    /// vanishes (`.vanished`, terminal — no re-arm at any stage) or the
    /// caller's `Task` is cancelled. Each newly detected subagent's
    /// `runStatus` is initialized from the parent's CURRENT `RunStatus` at
    /// detection time (`.running` if `.streaming`, else `.done` — see
    /// `SubagentsState.addDetected`). Void-returning and long-running like
    /// the session file watch, arm-and-launch: `SessionsViewModel`
    /// `dispatch`es it from a per-session
    /// `Task` and observes its end via `SubagentsState.lastExit[id]`, never
    /// `kernel.call`, which is test-only now.
    func watchSubagents(_ kernel: Kernel, _ id: SessionID) async throws
    /// Hydrate one subagent's own transcript into `ConversationState.turns[agentID]`
    /// — the one-shot windowed digest `Circuit.Sessions.loadConversation`
    /// does for a managed session, applied to a subagent's `SubagentMeta.transcriptPath`
    /// resolved directly (never `Infrastructure.Sessions.resolve`/`History.resolveRef` —
    /// a subagent has no managed record and no project-cwd to resolve).
    /// `Compute.History.digest` runs with `includeSidechain: true` — a
    /// subagent's own transcript is entirely `isSidechain: true` lines.
    /// Dispatched by `SessionsViewModel.openSubagentTab`.
    func loadConversation(_ kernel: Kernel, _ agentID: SessionID) async throws
    /// Begin tailing one subagent's own transcript file for appended lines
    /// — the `Circuit.Sessions.watchSession` shape applied to
    /// a subagent, reusing `Infrastructure.History.watch`/`nextChange`/`unwatch`
    /// and `WatchHandlesState` directly (an agentID never collides with a
    /// managed session's UUID). Differs from `watchSession`'s preflight: a
    /// transcript that has never yet appeared on disk (meta.json is written
    /// first — see `SubagentMeta`'s doc) retries rather than terminating as
    /// `.vanished`; `.vanished` is reserved for a transcript that existed and
    /// then disappeared. Void-returning and long-running, arm-and-launch:
    /// `SessionsViewModel` `dispatch`es
    /// it from a per-tab `Task` and observes its end via
    /// `WatchHandlesState.handles[agentID]`, never `kernel.call`, which is
    /// test-only now.
    func watchTranscript(_ kernel: Kernel, _ agentID: SessionID) async throws
    /// Release one subagent tab's `ConversationState` entry —
    /// the one buffer write a tab close needs that `SessionsViewModel` cannot
    /// make directly (`arch-presentation`'s "never write `kernel.buffer`"),
    /// mirroring `Circuit.FileMention.release`'s role for
    /// `FileMentionState.resultsByOwner`. Dispatched by
    /// `SessionsViewModel`'s tab-close funnel once a subagent's last tab
    /// anywhere closes.
    func releaseConversation(_ kernel: Kernel, _ agentID: SessionID) async throws
}

/// The Artifact browser's orchestration surface — keeping
/// `ArtifactsState` aligned with `~/.gazzo/images` and carrying the
/// browser's delete gesture back to disk.
///
/// Drive modes split the same way the ImageGen/Subagent devices' do:
/// `scan`/`delete`/`export` are short commands on the normal `dispatch` path
/// (idempotent replace-whole / remove-by-id / a stateless disk copy); `watch`
/// is the long-running self-diverting loop — `dispatch`ed by `ArtifactViewModel`
/// on the pane's first appearance, arm-and-launch: the conformance method fire-and-forgets the loop into a
/// detached `Task` (`Sources/Circuit/Circuit.swift`), so the serial
/// `CommandBus` is never parked for the pane's whole lifetime. `kernel.call`
/// is test-only now.
@callable("Circuit.Artifact")
package protocol ArtifactCircuiting: Sendable {
    /// Rebuild `ArtifactsState.catalog` from `~/.gazzo/images`
    /// (`Infrastructure.Artifact.scan` ▶ `Compute.Artifact.pair`). Dispatched
    /// on the Artifact pane's first appearance, by its manual refresh button,
    /// and re-entered by the watch loop on every `.changed` signal —
    /// idempotent, replace-whole (the `refreshImageGenModels` shape).
    func scan(_ kernel: Kernel) async throws
    /// Delete one artifact's PNG + sidecar pair
    /// (`Infrastructure.Artifact.delete`) and remove its row from
    /// `ArtifactsState.catalog` by id — immediate, rather than waiting for the
    /// watch loop's own eventual re-scan to notice the removal.
    func delete(_ kernel: Kernel, _ id: ArtifactID) async throws
    /// Copy one artifact's PNG to the payload's user-chosen destination
    /// (`Infrastructure.Artifact.export`) — the download gesture (tile
    /// hover / detail view / context menu all share this one dispatch).
    /// A thin one-stage pipe: unlike `delete`, this never touches
    /// `ArtifactsState` — the catalog's on-disk source of truth
    /// (`~/.gazzo/images`) is unchanged by copying elsewhere.
    func export(_ kernel: Kernel, _ payload: ExportArtifactPayload) async throws
    /// Begin watching `~/.gazzo/images` for external changes (manual deletes,
    /// a generation completing while the pane is open): arms the kqueue
    /// (`Infrastructure.Artifact.watch`), publishes the handle into
    /// `ArtifactsState.watch`, runs the initial scan, then loops — awaiting
    /// the next signal and re-scanning on `.changed` — until `.stopped`
    /// (unwatch, or the caller's `Task` is cancelled at quit/pane teardown).
    /// Void-returning and long-running like the subagent directory watch.
    func watch(_ kernel: Kernel) async throws
    /// Release one watch's kqueue (`Infrastructure.Artifact.unwatch`,
    /// idempotent — an unknown/already-unwatched handle is a no-op).
    /// Teardown-only: `watch`'s own executor `dispatch`es this from its
    /// release fallback rather than resolving+unwatching inline, so a pane
    /// teardown/error boundary never awaits the release finishing. Never a
    /// user-facing affordance — `watch`'s own loop `.stopped` case is the
    /// normal end.
    func unwatch(_ kernel: Kernel, _ handle: ArtifactWatchHandle) async throws
}

/// The model-download orchestration surface —
/// carrying one preset download from the settings imagegen tab's button to
/// an installed `~/.gazzo/models/<dir>/`, publishing every step into
/// `ModelDownloadState`.
///
/// Drive modes split the way `Circuit.Agent`'s do: `download` is the
/// long-running self-diverting event loop (a ~12 GB transfer runs for
/// minutes), arm-and-launch — `dispatch`ed
/// from a `SettingsViewModel`-held `Task`, which observes completion via
/// `ModelDownloadState.phase`; the conformance method itself fire-and-forgets
/// the loop into a detached `Task` (`Sources/Circuit/Circuit.swift`), so the
/// serial `CommandBus` is never parked for the download's whole lifetime.
/// `kernel.call` is test-only now. `cancel` is a short command on the normal
/// `dispatch` path (the `Circuit.Agent.stop` shape).
@callable("Circuit.ModelDownload")
package protocol ModelDownloadCircuiting: Sendable {
    /// Download one preset: run the prechecks and start the transfer
    /// (`Infrastructure.ModelDownload.start`), publish the run into
    /// `ModelDownloadState` (pending component rows + the handle), then
    /// divert into the event loop — each `nextEvent` signal lands in the
    /// buffer via the state's named transitions until the terminal chunk
    /// (`.completed` / `.failed` / `.cancelled`). Void-returning — the
    /// settings tab reads everything from `ModelDownloadState`.
    func download(_ kernel: Kernel, _ preset: ModelDownloadPreset) async throws
    /// Cancel the in-flight download: look its `DownloadHandle` up in
    /// `ModelDownloadState` (no handle → silently done — the download
    /// already ended), settle the phase back to `.idle` **before** the
    /// Infrastructure cancel (the `Circuit.Agent.stop` settle-before-SIGTERM
    /// ordering — a user cancel must never render as a failure), then
    /// `Infrastructure.ModelDownload.cancel` (idempotent; deletes staging).
    func cancel(_ kernel: Kernel) async throws
    /// Release one download's transfer (`Infrastructure.ModelDownload.cancel`,
    /// idempotent — also deletes staging). Teardown-only: `download`'s own
    /// executor `dispatch`es this from its release fallback rather than
    /// resolving+cancelling inline, so an error/cancellation boundary never
    /// awaits the release finishing. Unlike `cancel` above, does not itself
    /// settle `ModelDownloadState` — the caller already decided (and will
    /// publish) how the run ended.
    func release(_ kernel: Kernel, _ handle: DownloadHandle) async throws
}

/// The image-model catalog listing surface (settings imagegen tab's Default
/// Model picker) — wraps the
/// single pure query `Infrastructure.ImageGen.listModels` in the ordinary
/// Circuit shape so `SettingsViewModel` can `dispatch` + observe
/// `ImageModelsState` instead of `kernel.call`ing an `Infrastructure.*`
/// symbol directly from Presentation (the one thing this device replaces:
/// `TurnImageLoader`'s own former direct `Infrastructure.*` calls are handled
/// separately, see `Circuit.TurnImages`). A short command, `dispatch`-driven
/// like `Circuit.Artifact.scan`/`Circuit.ModelDownload.cancel` — listing
/// `~/.gazzo/models` is a directory stat + a name-ascending sort, not a
/// long-running transfer.
@callable("Circuit.ImageGen")
package protocol ImageGenCircuiting: Sendable {
    /// Re-list `~/.gazzo/models` and replace `ImageModelsState.installed`
    /// whole (`Infrastructure.ImageGen.listModels` — infallible in practice,
    /// see that port's doc: a missing root yields an empty list, never a
    /// throw). Idempotent — a failed listing (a stub build with no sd.cpp
    /// libs) simply leaves the catalog at its previous value, same as before
    /// this port existed.
    func listModels(_ kernel: Kernel) async throws
}

/// The turn-image materialize surface (the "pass a path, not bytes"
/// scheme) — decodes one
/// `.base64` `TurnImageRef`'s bytes exactly once and writes them to
/// `Infrastructure.TurnImageCache`'s per-session disk cache, publishing only
/// the resulting path (never the bytes themselves) into `TurnImagesState`.
/// Replaces `TurnImageLoader`'s former direct `kernel.call`s to
/// `Infrastructure.History.readSlices`/`Compute.History.decodeTurnImage` —
/// those two symbols are now reached exclusively through this saga.
///
/// `dispatch`-driven (`TurnImageLoader` observes `TurnImagesState` via
/// `awaitBufferCondition` rather than blocking on a return value) and
/// idempotent: a second `materialize` for an already-resolved
/// `TurnImageMaterializeKey` (`.path` or `.missing`) is a no-op — the pipe's
/// own head stage checks the buffer before doing any I/O, so a thumbnail
/// grid's repeated on-appear requests for the same ref cost one buffer read
/// each, not a re-decode.
@callable("Circuit.TurnImages")
package protocol TurnImagesCircuiting: Sendable {
    /// Resolve `payload`'s session-indexed ref (`ConversationState.indexedRef`),
    /// read its jsonl line back (`Infrastructure.History.readSlices`), decode
    /// the block at `payload.imageIndex` (`Compute.History.decodeTurnImage`),
    /// write the bytes to the session's disk cache
    /// (`Infrastructure.TurnImageCache.write`), then publish
    /// `TurnImagesState.results[key] = .path(...)`. Any miss along the way
    /// (no indexed ref, a stale/short read, an undecodable block) publishes
    /// `.missing` instead — a value, never a silently dropped request.
    func materialize(_ kernel: Kernel, _ payload: MaterializeTurnImagePayload) async throws
}

/// The settings orchestration surface — keeping `SettingsState` aligned with
/// the on-disk `~/.gazzo/settings.json` store the later settings cards build
/// their fields on.
@callable("Circuit.Settings")
package protocol SettingsCircuiting: Sendable {
    /// Hydrate `SettingsState.settings` from the on-disk store
    /// (`Infrastructure.Settings.load`). Issued once at App boot via
    /// `kernel.dispatch` — the same fire-and-forget shape as the other
    /// boot-time hydrations; the store falls back to `GazzoSettings()` on a missing
    /// or undecodable file, so booting never blocks on settings.
    func load(_ kernel: Kernel) async throws
    /// Persist the edited settings (`Infrastructure.Settings.save`, whole-value
    /// replace) and publish them into `SettingsState`. Dispatched by the
    /// settings window on every edit.
    func save(_ kernel: Kernel, _ payload: GazzoSettings) async throws
}

/// The composer's `@`-mention orchestration surface — one query over the
/// composer's effective cwd, publishing scored candidates into
/// `FileMentionState`. Its own device (not folded into `Circuit.Spy`/
/// `Search`) because it is a composer-UX concern scoped to
/// `Infrastructure.Files`, not a session/catalog one.
///
/// Void-returning, the ordinary Circuit shape — every result (loading flag,
/// candidates, failure) is published into `FileMentionState`, keyed by
/// `payload.ownerID`. Driven via `kernel.dispatch` from `SessionsViewModel`'s
/// injected `mentionSearchTrigger` closures — a short-enough op that briefly
/// parking the serial `CommandBus` is acceptable, unlike the multi-minute
/// agent sagas that still bypass it. Keying the buffer by
/// `ComposerMentionOwnerID` — one id per `ComposerViewModel` instance — is
/// what keeps a background tab's search results from bleeding into a
/// foreground tab's picker (a single global `FileMentionState` slot could not
/// otherwise tell "whose query is this"), while staying inside the ordinary
/// Void-returning/buffer-write Circuit shape, the same fix
/// `ConversationState`'s `SessionID` keying applies to N concurrent stream
/// loops. Staleness across a dispatch's fire-and-forget gap is handled by
/// `FileMentionSearchPayload.generation`/`FileMentionState.generation` — see
/// `searchFileMentions`'s doc comment (`Sources/Circuit/Composer/SearchFileMentions.swift`).
@callable("Circuit.FileMention")
package protocol FileMentionCircuiting: Sendable {
    /// Build the `@`-mention candidates for the payload's cwd + query: list
    /// the cwd's workspace files (`Infrastructure.Files`, memory-cached per
    /// cwd), fuzzy-score them against the query (`Compute.FileMention`, top
    /// 15), and publish them into `FileMentionState.resultsByOwner[payload.ownerID]`.
    func search(_ kernel: Kernel, _ payload: FileMentionSearchPayload) async throws
    /// Drop one owner's slot from `FileMentionState.resultsByOwner` — called
    /// (via `kernel.dispatch`, fire-and-forget, the ordinary short-command
    /// shape) when a resume composer is permanently discarded, so a closed
    /// tab's search results don't linger in the buffer forever. The
    /// Presentation-side rule ("never write `kernel.buffer`") stays intact:
    /// this port is the one legitimate writer, same as `search` above.
    func release(_ kernel: Kernel, _ payload: FileMentionReleasePayload) async throws
}

/// The permission-prompt orchestration surface — keeping `PermissionsState`
/// aligned with the on-disk queue the `GazzoMCP` server writes, and carrying
/// the dialog's verdicts back into it.
@callable("Circuit.Permissions")
package protocol PermissionsCircuiting: Sendable {
    /// Rebuild `PermissionsState.pending` from the on-disk request queue:
    /// sweep stale files, list the decodable requests, replace the buffer
    /// slot (idempotent — safe to re-fire on every watcher event).
    /// Dispatched at App boot and by the permissions FS watcher's debounced
    /// callback (wired in App, the only ring that sees both sides).
    func ingest(_ kernel: Kernel) async throws
    /// Answer one pending request with the dialog's verdict: persist the
    /// response file (which unblocks the awaiting `GazzoMCP` call), drop the
    /// request file, and remove the entry from `PermissionsState.pending`.
    func respond(_ kernel: Kernel, _ payload: RespondPermissionPayload) async throws
}

/// The choice-question orchestration surface — keeping `ChoicesState`
/// aligned with the on-disk queue the `GazzoMCP` server's `ask_choice` tool
/// writes, and carrying the user's selections back into it. Deliberately the
/// same two-operation shape as `PermissionsCircuiting` — the queues differ
/// only in what they carry.
@callable("Circuit.Choices")
package protocol ChoicesCircuiting: Sendable {
    /// Rebuild `ChoicesState.pending` from the on-disk request queue: sweep
    /// stale files, list the decodable requests, replace the buffer slot
    /// (idempotent — safe to re-fire on every watcher event). Dispatched at
    /// App boot and by the choices FS watcher's debounced callback (wired in
    /// App, the only ring that sees both sides).
    func ingest(_ kernel: Kernel) async throws
    /// Answer one pending question with the picked option's index: persist
    /// the response file (which unblocks the awaiting `GazzoMCP` `ask_choice`
    /// call), drop the request file, and remove the entry from
    /// `ChoicesState.pending`.
    func respond(_ kernel: Kernel, _ payload: RespondChoicePayload) async throws
}
