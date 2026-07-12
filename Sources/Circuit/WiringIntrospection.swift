#if DEBUG
import Foundation
import Kernel
import Contract

/// Read every Circuit pipeline's shape from its real `Pipe` value into the
/// kernel's canonical carrier (`PipeDescriptor`) — no execution, no
/// hand-authoring, no re-encoding. App passes the list straight to the wiring
/// graph (App is the only ring that can see both Circuit and the tooling).
///
/// Adding a pipeline means adding its `PipeDescriptor(…)` here, built from the
/// real pipe factory (with a throwaway payload if the factory captures one —
/// compile-checked, never run). Exhaustiveness is CI-enforced by
/// `Tests/WiringTests`: a `Circuit.*` endpoint without an entry, a stale entry
/// key, or an unresolvable `divertsTo` hint fails `swift test`.
package func circuitWiringIntrospection() -> [PipeDescriptor] {
    [
        PipeDescriptor(
            key: "Circuit.Spy.fetchSessions", title: "fetchSpySessions",
            pipe: fetchSpySessionsPipe(.all),
            note: "Pre-pipe: SpyState.isLoading=true. Infrastructure.History.list runs exactly once "
                + "now, as the pipe's own head stage — its result both sizes the fan-out and IS the "
                + "in-pipe (page, tail) split the fork reads from; the pipe sizes + builds "
                + "fetchSpySessionsPagePipe(fileCount:) from the page's own count and diverts into it "
                + "(the decodeAndPublishSubagentsPipe sizing-call idiom, folding what used to be the "
                + "executor's own redundant second listing call away entirely). See "
                + "Circuit.Spy.fetchSessionsPage for the fan-out/publish shape."
        ),
        PipeDescriptor(
            key: "Circuit.Spy.fetchSessionsPage", title: "fetchSpySessionsPagePipe",
            pipe: fetchSpySessionsPagePipe(fileCount: 1),
            note: "Not a dispatch endpoint — fetchSpySessionsPipe's own divert target, built fresh per "
                + "fetch from the just-listed (page, tail) split (1 branch shown; production builds one "
                + "per SpyCatalog.pageSize-sized page). Each branch enters via the shared "
                + "pickListedFileStage prefix (.abort(nil) on a shrunken listing); a fork (b1: per-file "
                + "fan-out + Emitter, b2: the remaining listing tail passed through untouched) joins "
                + "the page's summaries with the tail so both SpyState.summaries and .remainingRefs "
                + "land in one effect — .remainingRefs is what Circuit.Spy.loadMoreSessions pages in "
                + "from."
        ),
        PipeDescriptor(
            key: "Circuit.Spy.loadMoreSessions", title: "loadMoreSpySessions",
            pipe: loadMoreSpySessionsPipe(fileCount: 1),
            note: "Pre-pipe: the executor reads SpyState directly (no kernel.call) to guard "
                + "(isLoadingMore, remainingRefs.isEmpty) and slice the next SpyCatalog.pageSize refs "
                + "off .remainingRefs (1 branch shown; production builds one per sliced ref) — the "
                + "slice becomes this pipe's own input, so unlike fetchSessions there is no in-pipe "
                + "Infrastructure.History.list call. Reuses fetchSessions' pickListedFileStage/read/"
                + "summarize fan-out verbatim; the tail is already newest-first so the fan-in only "
                + "compact-maps vanished branches, no re-sort. The final effect (SpyState.applyNextPage) "
                + "appends the page and shrinks .remainingRefs by what it consumed."
        ),
        PipeDescriptor(
            key: "Circuit.Spy.selectSession", title: "selectSpySession",
            pipe: selectSpySessionPipe(SelectSessionPayload(id: "<probe>")),
            note: "Dispatch payload SelectSessionPayload; payload.id enters the pipe. The resolve is "
                + "a single head stage: it reads SpyState's current scope directly (kernel.buffer.read), "
                + "calls the Infrastructure.History.resolveRef lookup (sweeping .all on a miss: a "
                + "cross-catalog search hit can name a session outside the current .project scope), "
                + "and the shared SpySessionResolution+Switch (keyed off the captured payload.id) "
                + "translates nil to SessionNotFoundError."
        ),
        PipeDescriptor(
            key: "Circuit.Search.catalog", title: "searchCatalog",
            pipe: searchCatalogPipe(query: "<probe>"),
            note: "Pre-pipe: SearchState.isSearching=true. The stat-only sizing list(.all) call that "
                + "used to run ahead of the pipe (in the executor) is now the pipe's own head stage — "
                + "it sizes + builds searchCatalogMatchPipe(fileCount:query:) from the just-listed refs "
                + "and diverts into it (the decodeAndPublishSubagentsPipe sizing-call idiom). See "
                + "Circuit.Search.catalogMatch for the fan-out/merge/publish shape."
        ),
        PipeDescriptor(
            key: "Circuit.Search.catalogMatch", title: "searchCatalogMatchPipe",
            pipe: searchCatalogMatchPipe(fileCount: 1, query: "<probe>"),
            note: "Not a dispatch endpoint — searchCatalogPipe's own divert target, built fresh per "
                + "search from the just-listed refs (1 branch shown; production builds one per listed "
                + "file). Infrastructure.History.read's own contract inverted (kernel.call elimination: "
                + "SessionRaw? for every caller) — each branch is now .pipe(read) + a "
                + "Switch that swallows a nil into .abort(nil) instead of failing the fork (a value + "
                + "Switch instead of a caught throw); the merge stage joins managed name-only matches "
                + "(Compute.Search.mergeCatalogHits) and the final effect clears isSearching — the "
                + "executor's catch also clears it, so a thrown search never strands the overlay."
        ),
        PipeDescriptor(
            key: "Circuit.Spy.importSession", title: "importSpySession",
            pipe: importSpySessionPipe(ImportSessionPayload(id: "<probe>")),
            note: "Dispatch payload ImportSessionPayload; payload.id enters the pipe. Same "
                + "mechanical resolve as selectSession (buffer.read(SpyState) ▶ resolveRef ▶ the "
                + "shared SpySessionResolution+Switch, fused into one head stage) but sweepsAll: false — an import only fires "
                + "from the current listing. Infrastructure.Sessions.requireUnmanaged is the "
                + "disk-fresh already-managed guard (a .tap on the ref's id — its throw stops the "
                + "pipe), Compute.History.importedMeta composes the record (payload.name folds in, "
                + "blank → nil), and the effect upserts it into SessionsState (activity order)."
        ),
        PipeDescriptor(
            key: "Circuit.Sessions.hydrate", title: "hydrateManagedSessions",
            pipe: hydrateManagedSessionsPipe(),
            note: "Pre-pipe: SessionsState.isLoading=true. Dispatched once at App boot to load the "
                + "on-disk managed-session store into SessionsState."
        ),
        PipeDescriptor(
            key: "Circuit.Sessions.loadConversation", title: "loadSessionConversation",
            pipe: loadSessionConversationPipe(LoadConversationPayload(id: "<probe>")),
            note: "Dispatch payload LoadConversationPayload; dispatched by the Sessions pane on selection "
                + "change. Windowed hydration: one full-file index+digest pass publishes the tail window "
                + "(tool payloads ref'd, not materialized), the older-turn byte-range index, and the usage "
                + "aggregate. Every skip gate is a mechanical buffer read plus a pure Switch part: "
                + "a head stage reads ConversationState directly (kernel.buffer.read) and projects RunStatus "
                + "for StreamingOwnership+Switch (never race the live loop), "
                + "resolveRef ▶ HydrationPreflight+Switch (the bare Optional ref — gone file aborts silently), and "
                + "fork(keep-ref, buffer.read ▶ Compute.Sessions.hydrationVerdict) ▶ HydrationVerdict+Switch (the "
                + "stamp compare that also preserves the filled-in payload cache, joined as a flat (ref, verdict) "
                + "pair since the ref is minted mid-pipe and cannot be captured); .streaming is "
                + "re-checked atomically inside the final mutate (ConversationState.applyDigest)."
        ),
        PipeDescriptor(
            key: "Circuit.Sessions.loadOlderTurns", title: "loadOlderSessionTurns",
            pipe: loadOlderTurnsPipe(LoadOlderTurnsPayload(id: "<probe>")),
            note: "Dispatch payload LoadOlderTurnsPayload from the conversation view's top sentinel (infinite "
                + "scroll). A head stage reads ConversationState directly (kernel.buffer.read), then "
                + "Compute.Sessions.olderPage resolves the page "
                + "(the newest ConversationWindow.size slices off ConversationState.older) with the pure "
                + "OlderPage+Switch translating nil onto the silent skip (in flight / nothing older / never "
                + "digested); fork(keep-page, readSlices) reads exactly those byte ranges while the page "
                + "flows on, parseTurnSlices re-materializes them into the session-keyed OlderTurnsParsed carrier, and "
                + "applyOlderPage prepends them to the window. The executor catches StaleHistoryIndexError "
                + "(file rewritten) by clearing the flag and re-digesting via loadSessionConversation."
        ),
        PipeDescriptor(
            key: "Circuit.Sessions.loadToolDetail", title: "loadSessionToolDetail",
            pipe: loadToolDetailPipe(LoadToolDetailPayload(id: "<probe>", toolUseID: "<probe>")),
            note: "Dispatch payload LoadToolDetailPayload from the tool accordion's first expansion. "
                + "A head stage reads ConversationState directly (kernel.buffer.read), then toolDetailRequest resolves the "
                + "ToolUseSummary.payloadRef from the buffered turns (newest first), only the bare Optional flowing on, "
                + "with the pure "
                + "ToolDetailRequest+Switch translating nil onto the silent skip, readSlices reads only its line(s) (ref.ranges), "
                + "decodeToolDetail pairs the lines back onto sides and rebuilds body (diff/JSON) + result, "
                + "and the effect fills them into the turn — kept in the buffer afterwards (cache: an "
                + "already-filled tool aborts before any I/O). The executor catches StaleHistoryIndexError "
                + "by re-digesting."
        ),
        PipeDescriptor(
            key: "Circuit.Sessions.delete", title: "deleteSession",
            pipe: deleteSessionPipe(DeleteSessionPayload(id: "<probe>")),
            note: "Dispatch payload DeleteSessionPayload from the session row's \"Delete\" context-menu item "
                + "(with a confirmation dialog in Presentation). A head stage reads ConversationState "
                + "directly (kernel.buffer.read), then "
                + "Compute.Sessions.deleteVerdict ▶ DeleteVerdict+Switch (the bare verdict plus the "
                + "captured payload.id) refuses while the session "
                + "is .streaming; otherwise deletes the on-disk record and removes it "
                + "from SessionsState (remove-by-id) and ConversationState (removeSession)."
        ),
        PipeDescriptor(
            key: "Circuit.Sessions.rename", title: "renameSession",
            pipe: renameSessionPipe(RenameSessionPayload(id: "<probe>", name: "<probe>")),
            note: "Dispatch payload RenameSessionPayload from the session row's \"Rename\" context-menu "
                + "item. No streaming guard — Compute.Sessions.renamedMeta composes the record (name "
                + "trimmed, blank clears it), Infrastructure.Sessions.save persists it, and the effect "
                + "upserts it into SessionsState.sessions."
        ),
        PipeDescriptor(
            key: "Circuit.Sessions.watchSession", title: "watchSessionPipe",
            pipe: watchSessionPipe("<probe>"),
            note: "dispatch arms + kernel.run fire-and-forget (arm-and-launch, kernel.call "
                + "elimination) — completion observed via "
                + "WatchHandlesState.handles[id], never kernel.call. Dispatch payload SessionID "
                + "from SessionsViewModel's per-tab watch Task (reconcileWatches), long-running "
                + "like the agent stream loop. Clears the previous lastExit, resolves the managed "
                + "record + native file ref, and watchSessionPreflightSwitch (this caller's own "
                + "translation of HydrationPreflightSwitch's decision) diverts a gone file into "
                + "the lightweight watchPreflightVanishedExitPipe (no handle to release yet). "
                + "Infrastructure.Sessions.resolve and Infrastructure.History.watch both went through "
                + "kernel.call elimination's contract inversion (Optional for every "
                + "caller) — each is now .pipe(symbol) + its own fail-fast Switch "
                + "(sessionResolveMissSwitch / historyWatchMissSwitch), .fail(SessionNotFoundError) on a "
                + "miss instead of a caught throw. Infrastructure.History.watch mints the WatchHandle, "
                + "WatchHandlesState.begin publishes it, and the shared Bridge "
                + "(WatchLoopPipe+Bridge.swift) enters the loop."
        ),
        PipeDescriptor(
            key: "Circuit.Sessions.unwatchSession", title: "unwatchSessionPipe",
            pipe: unwatchSessionPipe(UnwatchSessionPayload(id: "<probe>", handle: WatchHandle())),
            note: "Dispatch payload UnwatchSessionPayload from SessionsViewModel's tab-close path "
                + "(the ABA-guarded handle read at close time). A head stage reads WatchHandlesState "
                + "directly (kernel.buffer.read), then a Switch compares payload.handle against the "
                + "fresh read — a mismatch (a newer watch already replaced it) aborts as a no-op "
                + "without touching lastExit. Ordering is load-bearing: the effect settles "
                + "lastExit=.stopped BEFORE Infrastructure.History.unwatch's tap resumes any pending "
                + "nextChange, mirroring StopAgent's settle-before-SIGTERM terminal invariant."
        ),
        PipeDescriptor(
            key: "Circuit.Sessions.watchLoop", title: "watchLoopPipe",
            pipe: watchLoopPipe(WatchCursor(id: "<probe>", handle: WatchHandle())),
            note: "Not a dispatch endpoint — the shared divert target watchSessionPipe's Bridge "
                + "(WatchLoopPipe+Bridge.swift) jumps into, and every re-arm (reloadRewatchPipe's "
                + "success path, this loop's own .changed/.vanished translations) diverts straight "
                + "back into. Infrastructure.History.nextChange awaits the handle's next low-level "
                + "signal; the Switch translates it: .changed diverts into reloadRewatchPipe, "
                + ".vanished into cleanupWatchPipe, .stopped aborts (unwatchSession already cleaned "
                + "up + wrote lastExit). A framework-guaranteed iteration (O(1) stack), never a "
                + "recursion — the Agent/StreamLoop.swift shape applied to a kqueue signal."
        ),
        PipeDescriptor(
            key: "Circuit.Sessions.reloadRewatch", title: "reloadRewatchPipe",
            pipe: reloadRewatchPipe(WatchCursor(id: "<probe>", handle: WatchHandle())),
            note: "Not a dispatch endpoint — watchLoopPipe's .changed divert target. Watch mode's "
                + "counterpart to loadSessionConversationPipe: the SAME shared reload stage sequence "
                + "(appendingSharedReloadStages, ReloadConversationStages.swift) with its 3 Switches "
                + "replaced by the watch-mode versions (WatchMode+Switch.swift — skip re-arms instead "
                + "of aborting), and its terminal stage diverting back into watchLoopPipe even on "
                + "success (a successful reload is not a reason to stop watching)."
        ),
        PipeDescriptor(
            key: "Circuit.Sessions.cleanupWatch", title: "cleanupWatchPipe",
            pipe: cleanupWatchPipe(WatchCursor(id: "<probe>", handle: WatchHandle())),
            note: "Not a dispatch endpoint — watchLoopPipe's .vanished divert target (via "
                + "watchHydrationPreflightSwitch, inside reloadRewatchPipe's shared stages). The "
                + "cleanup Switch only selects diverting here; this pipe does the actual work: "
                + "effect(WatchHandlesState.end(ifCurrent:) + lastExit=.vanished), then "
                + "tap(Infrastructure.History.unwatch) releases the FD, then aborts — the loop ends, "
                + "no re-arm."
        ),
        PipeDescriptor(
            key: "Circuit.Sessions.watchPreflightVanishedExit", title: "watchPreflightVanishedExitPipe",
            pipe: watchPreflightVanishedExitPipe("<probe>"),
            note: "Not a dispatch endpoint — watchSessionPreflightSwitch's divert target for "
                + "watchSessionPipe's own preflight (before any WatchHandle exists). The lightweight "
                + "twin of cleanupWatchPipe: effect(lastExit=.vanished) then abort, with no unwatch "
                + "tap since there is no handle yet to release."
        ),
        PipeDescriptor(
            key: "Circuit.Settings.load", title: "loadSettings",
            pipe: loadSettingsPipe(),
            note: "dispatch + SettingsState observation, never kernel.call (kernel.call elimination"
                + ") — issued once at App boot, the same fire-and-forget shape as "
                + "the other three boot-time hydrations dispatched just above it, to hydrate "
                + "SettingsState from ~/.gazzo/settings.json. The store falls back to GazzoSettings() "
                + "on a missing or undecodable file — booting never blocks on settings."
        ),
        PipeDescriptor(
            key: "Circuit.Settings.save", title: "saveSettings",
            pipe: saveSettingsPipe(GazzoSettings()),
            note: "Dispatch payload GazzoSettings (the whole updated value) from the settings window. "
                + "Persist-then-publish: the flock-guarded atomic write lands before the buffer "
                + "reflects it, so SettingsState never claims a value the disk does not hold."
        ),
        PipeDescriptor(
            key: "Circuit.Permissions.ingest", title: "ingestPermissions",
            pipe: ingestPermissionsPipe(),
            note: "Dispatched at App boot (the leading sweep doubles as the startup sweep) and by the "
                + "permissions FS watcher's debounced callback (wired in App). Replaces "
                + "PermissionsState.pending from the on-disk request queue — idempotent, so watcher "
                + "self-echo events are harmless."
        ),
        PipeDescriptor(
            key: "Circuit.Permissions.respond", title: "respondPermission",
            pipe: respondPermissionPipe(RespondPermissionPayload(id: "<probe>", approved: true)),
            note: "Dispatch payload RespondPermissionPayload from the dialog's Allow/Deny buttons. The store "
                + "writes responses/<id>.json (unblocking the GazzoMCP server's awaiting ask_permission "
                + "call) and drops the request file; the effect removes the entry from "
                + "PermissionsState.pending by id."
        ),
        PipeDescriptor(
            key: "Circuit.Choices.ingest", title: "ingestChoices",
            pipe: ingestChoicesPipe(),
            note: "Dispatched at App boot (the leading sweep doubles as the startup sweep) and by the "
                + "choices FS watcher's debounced callback (wired in App). Replaces ChoicesState.pending "
                + "from the on-disk request queue — idempotent, so watcher self-echo events are harmless."
        ),
        PipeDescriptor(
            key: "Circuit.Choices.respond", title: "respondChoice",
            pipe: respondChoicePipe(RespondChoicePayload(id: "<probe>", index: 0)),
            note: "Dispatch payload RespondChoicePayload from the inline card's option pick. The store "
                + "writes responses/<id>.json (unblocking the GazzoMCP server's awaiting ask_choice "
                + "call) and drops the request file; the effect removes the entry from "
                + "ChoicesState.pending by id."
        ),
        PipeDescriptor(
            key: "Circuit.Agent.start", title: "startAgent",
            pipe: startAgentPipe(StartAgentPayload(sessionID: "<probe>", prompt: "<probe>", model: .raw("<probe>"), cwd: "<probe>")),
            note: "The whole saga is the pipe (carrier-Return doctrine): Compute.Agent.startPlan folds "
                + "the entire prepare (directive → cwd/model, SessionMeta, seed Turn, ready SpawnSpec) "
                + "into the StartPlan carrier; every later stage projects (.map) or places (.effect). "
                + "The spawn is a plain pipe stage — the loop cursor's session id is the captured "
                + "payload.sessionID (identity travels as a parameter); the handle lands in "
                + "ActiveRunsState right after, never in a local. "
                + "dispatch arms + kernel.run fire-and-forget (arm-and-launch, kernel.call elimination) "
                + "— completion observed via ActiveRunsState.handles[id], "
                + "never kernel.call, from a per-session Task. The executor is a "
                + "stateless error boundary: its catch settles .stopped on Task cancellation (quit "
                + "teardown), .failed(reason:) otherwise (+ the KernelErrorState banner), then calls "
                + "releaseRun for THIS unexpected-throw path only — the SUCCESS path's release moved "
                + "into the shared streamLoopPipe's own terminal effect, since "
                + "start/resume/rewind all converge on that one pipe. releaseRun dispatches the existing "
                + "Circuit.Agent.stop saga (fire-and-forget — its own head-stage gate against "
                + "ActiveRunsState is what makes a run already released by the stop saga a silent no-op, "
                + "never a local resolve+stop)."
        ),
        PipeDescriptor(
            key: "Circuit.Agent.resume", title: "resumeAgent",
            pipe: resumeAgentPipe(ResumeAgentPayload(id: "<probe>", instruction: "<probe>")),
            note: "Same one-pipe shape as start; resume's differences are stages: the id→resolve head "
                + "(identity travels on the payload — the executor's catch publishes under payload.id "
                + "without re-deriving it), the preflight gate as fork(keep-record, resolveRef) ▶ "
                + "SessionHistoryPreflight+Switch (native jsonl missing → "
                + "SessionHistoryMissingError, no spawn), and Compute.Agent.resumePlan (cwd verdict — "
                + ".switchTo must equal the stored cwd, else CwdMismatchError —, effective model, labels "
                + "appended dedup'd, lastResumedAt bump, launchOptions re-applied on the spec). "
                + "beginStreaming(appending:) keeps the buffered conversation and appends the follow-up "
                + "turn. dispatch arms + kernel.run fire-and-forget (arm-and-launch, kernel.call "
                + "elimination) — completion observed via ActiveRunsState.handles[id], never "
                + "kernel.call, from a per-session Task; stateless error-boundary "
                + "executor, like start (its own releaseRun covers only the unexpected-throw path — the "
                + "success path's release lives in the shared streamLoopPipe)."
        ),
        PipeDescriptor(
            key: "Circuit.Agent.rewind", title: "rewindAgent",
            pipe: rewindAgentPipe(RewindAgentPayload(
                sourceID: "<probe>", newSessionID: "<probe>", editedTurnID: UUID(), instruction: "<probe>"
            )),
            note: "Same one-pipe shape as start/resume; rewind's differences are stages: sourceID→resolve, "
                + "the preflight gate as fork(keep-record, resolveRef) ▶ SessionHistoryPreflight+Switch "
                + "(the spawned --fork-session child replays the source's jsonl; stale → no spawn), and "
                + "a head stage that reads ConversationState directly (kernel.buffer.read) → turns[source.id], then Compute.Agent.rewindPlan "
                + "(render ids resolve only in the buffered turns; fork-point rule → "
                + "RewindTurnNotFoundError/RewindAnchorMissingError/fresh-start degeneration; the NEW "
                + "SessionMeta on the source's model/cwd/options; the inherited-prefix seed). The spawn is "
                + "a plain pipe stage — the loop cursor's session id is the captured payload.newSessionID "
                + "(identity travels as a parameter); no Carried anywhere in this pipe. Everything "
                + "publishes under the NEW id — the source session is never touched. Failures publish "
                + "under the NEW id, whose tab Presentation already opened optimistically. dispatch "
                + "arms + kernel.run fire-and-forget (arm-and-launch, kernel.call elimination) "
                + "— completion observed via ActiveRunsState.handles[newSessionID], never "
                + "kernel.call, from a per-session Task, the same shape as start/resume above."
        ),
        PipeDescriptor(
            key: "Circuit.Agent.stop", title: "stopAgent",
            pipe: stopAgentPipe("<probe>"),
            note: "Dispatch payload SessionID from the Stop affordance (and the row's combined stop-and-close action) — the ONE "
                + "short Agent command on the normal dispatch path. Gate: a head stage reads "
                + "ActiveRunsState directly (kernel.buffer.read), projects the handle, then "
                + "ActiveRunGate+Switch — no handle → abort (the run already "
                + "ended — a stale Stop is "
                + "silently done). Ordering is "
                + "load-bearing: settle(.stopped) lands BEFORE Infrastructure.Agent.stop SIGTERMs the "
                + "child, so the loop's EOF verdict (.failed(\"exited …\")) is refused by the terminal "
                + "invariant. Task cancellation remains only as quit-time teardown."
        ),
        PipeDescriptor(
            key: "Circuit.FileMention.search", title: "searchFileMentions",
            pipe: fileMentionSearchPipe(FileMentionSearchPayload(cwd: "<probe>", query: "<probe>", ownerID: ComposerMentionOwnerID(), generation: 0)),
            note: "dispatch + FileMentionState observation, never kernel.call (request-scoped via "
                + "resultsByOwner[ownerID]; kernel.call elimination) — "
                + "SessionsViewModel's mentionSearchTrigger closures mint a fresh "
                + "FileMentionState.generation[ownerID] BEFORE dispatching (the stale-write guard a "
                + "kernel.call-driven Task's own Task.cancel() used to provide), dispatch "
                + "FileMentionSearchPayload carrying that generation, then await it settling via "
                + "awaitBufferCondition. The executor bails immediately if payload.generation is already "
                + "stale (a newer trigger superseded it while queued on the serial CommandBus), else marks "
                + "the payload's ownerID slot .loading, then Compute.FileMention.resolveNavigation + "
                + "FileMentionNavigation+Switch decide: an ordinary within-cwd query lists the cwd via "
                + "Infrastructure.Files (memory-cached per cwd), pairs it with the query, and scores via "
                + "Compute.FileMention (fuzzy subsequence match, top 15; an empty/\".\" query returns the "
                + "cwd's top-level entries instead); a `..`/absolute query (e.g. `../other-repo/.claude/rules/arch`) "
                + "diverts into Circuit.FileMention.searchNavigated instead, listing OUTSIDE the cwd. Both "
                + "converge on the same publish into FileMentionState.resultsByOwner[ownerID] — one key "
                + "per ComposerViewModel instance, so results can never bleed into a different tab's "
                + "picker — guarded by the SAME generation check, so a superseded search's late arrival "
                + "can never clobber a fresher .success/.failed. The executor's catch marks the owner's "
                + "slot .failed AND raises the KernelErrorState banner, both generation-guarded too, since "
                + "mentionSearchTrigger's own await drops the throw via try?."
        ),
        PipeDescriptor(
            key: "Circuit.FileMention.searchNavigated", title: "fileMentionNavigatedPipe",
            pipe: fileMentionNavigatedPipe(
                FileMentionSearchPayload(cwd: "<probe>", query: "<probe>", ownerID: ComposerMentionOwnerID(), generation: 0),
                displayPrefix: "<probe>", finalSegmentQuery: "<probe>"
            ),
            note: "Not a dispatch endpoint — the `..`/absolute-navigation branch "
                + "FileMentionNavigation+Switch diverts into from fileMentionSearchPipe's head stage when "
                + "Compute.FileMention.resolveNavigation resolves a `..`/absolute `@`-query. Lists the "
                + "resolved root (Infrastructure.Files.listDirectory — no git, no cache, never throws), "
                + "scores against the trailing segment still being typed (Compute.FileMention.score, "
                + "reused as-is), prepends the reconstructed `..`/absolute displayPrefix to every match "
                + "(Compute.FileMention.applyDisplayPrefix), then publishes through the same "
                + "FileMentionState.resultsByOwner effect fileMentionSearchPipe's within-cwd tail uses."
        ),
        PipeDescriptor(
            key: "Circuit.FileMention.release", title: "releaseFileMention",
            pipe: fileMentionReleasePipe(FileMentionReleasePayload(ownerID: ComposerMentionOwnerID())),
            note: "Dispatch payload FileMentionReleasePayload from SessionsViewModel.pruneMentionState"
                + "(forClosing:), fired when a resume composer is permanently discarded (the vanished-"
                + "session sweep, deleteSession). No Infrastructure/Compute step — drops the payload's "
                + "ownerID slot from FileMentionState.resultsByOwner so a closed tab's search results "
                + "don't linger in the buffer forever."
        ),
        PipeDescriptor(
            key: "Circuit.Agent.streamLoop", title: "streamLoopPipe",
            pipe: streamLoopPipe(),
            note: "Not a dispatch endpoint — the shared divert target the Bridge "
                + "(StreamLoopPipe+Bridge.swift) jumps into for start, resume and rewind. "
                + "StreamInitRoute+Switch detours the one system/init line per child into handshakePipe "
                + "(so the publish effect stays fetch+place only); "
                + "Compute.Stream.loopVerdict decides the ending ONCE per line "
                + "(fork(keep-update, loopVerdict) — the decision joins flat alongside the update so "
                + "the effect publishes the final RunStatus before any abort); the "
                + "Switch (StreamVerdict+Switch.swift) only translates it — .abort(final) or a self-divert "
                + "back here (a framework-guaranteed iteration, O(1) stack) until the final result event "
                + "or EOF. The publish effect is this shared loop's FIRST of two AgentResult-producing "
                + "termini (kernel.call elimination): when `final` is non-nil, it now "
                + "also calls releaseRun (kernel.dispatch(Circuit.Agent.stop), fire-and-forget, idempotent) "
                + "right alongside the settle — tail-ized here from Start/Resume/Rewind's own executors, "
                + "since all three converge on this ONE shared pipe. The second terminus is "
                + "Circuit.Agent.endingReasonSettle's own tail, for the .ended+.failed detour; every run's "
                + "completion reaches exactly one of the two, so release still fires exactly once per run."
        ),
        PipeDescriptor(
            key: "Circuit.Agent.endingReason", title: "endingReasonPipe",
            pipe: endingReasonPipe(),
            note: "Not a dispatch endpoint — EndingReasonRoute+Switch's divert target for the one "
                + "ending shape the stream can't explain itself (.ended+.failed). The visible "
                + "replacement for the old private enrichedEndingStatus fold. kernel.call elimination "
                + "reshaped all 4 stages into "
                + "fork(keep-carrier, .pipe(symbol)) + a Switch on its own Optional: resolveRef/apiReason "
                + "moved first (no other caller's contract to conflict with — resolveRef already "
                + "returned SessionFileRef?, apiErrorReason has exactly one caller); resolve/read moved "
                + "later, once their SHARED contracts inverted to an Optional for every caller "
                + "(Infrastructure.Sessions.resolve / Infrastructure.History.read — miss severity is now a "
                + "fact of the calling context, not the port; the fail-fast callers declare their own "
                + "fatality via SessionResolveMiss+Switch / HistoryReadMiss+Switch, `.fail` instead of this "
                + "pipe's `.divert`). Every stage's miss still diverts straight to endingReasonSettlePipe "
                + "with no apiReason, hit flows the carrier on — neither reshape changed the outcome, only "
                + "HOW the miss is reached (pinned by EndingReasonContractReshapeTests.swift). No "
                + "kernel.call remains in this file."
        ),
        PipeDescriptor(
            key: "Circuit.Agent.endingReasonSettle", title: "endingReasonSettlePipe",
            pipe: endingReasonSettlePipe(),
            note: "Not a dispatch endpoint — the common tail every endingReasonPipe stage's miss (and "
                + "its own always-diverting last stage) diverts into, so settle always happens "
                + "regardless of which lookup succeeded. kernel.call elimination: the apiReason-present "
                + "+ still-.failed gate is now fork(keep-outcome, a "
                + "guard that aborts the branch early with a typed nil when either condition fails) + "
                + "Compute.Stream.enrichedFailureReason — the symbol is only ever invoked when both "
                + "conditions hold, matching the original guard-let's short circuit exactly (pinned by "
                + "EndingReasonContractReshapeTests.swift). A found enrichment replaces the status; "
                + "otherwise final.status flows through untouched. Publishes ConversationState.settle, "
                + "then releaseRun (kernel.dispatch(Circuit.Agent.stop), "
                + "fire-and-forget, idempotent) — this pipe's own tail is the SECOND of "
                + "streamLoopPipe's two AgentResult-producing termini (see Circuit.Agent.streamLoop's own "
                + "note), tail-ized here from Start/Resume/Rewind's own executors — then .aborts with the "
                + "original AgentResult unchanged; enrichment only affects the published RunStatus."
        ),
        PipeDescriptor(
            key: "Circuit.Agent.handshake", title: "handshakePipe",
            pipe: handshakePipe(),
            note: "Not a dispatch endpoint — the init-handshake detour StreamInitRoute+Switch diverts "
                + "the loop's one system/init line into (once per spawned child, never on the per-line "
                + "hot path); every exit re-diverts back into streamLoopPipe, so the round trip is an "
                + "iteration. fork(keep-handshake, mcpServerFailureWarning) raises the global banner for "
                + "a present-but-failed gazzo permission server; HandshakeDrift+Switch sends the pinned "
                + "(non-drifted) path straight back, skipping the listManaged read entirely; on CLI id "
                + "drift, fork(keep-handshake, listManaged) ▶ reconciledMeta + flatten (→ "
                + "HandshakeReconcileGather, no Carried) ▶ "
                + "HandshakeReconciliation+Switch rebuild the record under the real id as a flat "
                + "(cursor, reconciled) pair, the visible .tap(Sessions.save) persists it "
                + "(resume must target what Claude Code wrote — corrected at stream head, not at run "
                + "end, so a mid-stream crash cannot lose it), and SessionsState.reconcile replaces "
                + "the minted row."
        ),
        PipeDescriptor(
            key: "Circuit.Subagent.watchSubagents", title: "watchSubagentsPipe",
            pipe: watchSubagentsPipe("<probe>"),
            note: "dispatch arms + kernel.run fire-and-forget (arm-and-launch, kernel.call "
                + "elimination) — completion observed via "
                + "SubagentsState.generation[id] two-phase (armed: current generation exceeds the "
                + "pre-dispatch snapshot — a monotonic bump the pipe's own head effect makes, race-free "
                + "even for a fast attempt, unlike an equality check against the transient lastExit=nil "
                + "reset it sits alongside; settled: lastExit[id] non-nil), never kernel.call. "
                + "Dispatch payload SessionID from SessionsViewModel's per-session subagent watch Task "
                + "(reconcileWatches), long-running like the agent stream loop and the session "
                + "file watch. Clears the previous "
                + "SubagentsState.lastExit entry (the busy-loop gate's fallback slot), then "
                + "Infrastructure.Subagent.watchSubagents arms the staged directory watch "
                + "(<projectDir> ▶ <sessionId>/ ▶ subagents/, opening its kqueue before returning — "
                + "throws SessionNotFoundError if the session has no native jsonl anywhere yet, e.g. "
                + "a brand-new session's tab racing Claude Code's first write), and the shared Bridge "
                + "enters reloadSubagentsPipe, whose own tail re-arms the loop — no separate "
                + "initial-pass special case."
        ),
        PipeDescriptor(
            key: "Circuit.Subagent.reload", title: "reloadSubagentsPipe",
            pipe: reloadSubagentsPipe(SubagentWatchCursor(id: "<probe>", handle: SubagentWatchHandle())),
            note: "Not a dispatch endpoint — watchSubagentsPipe's Bridge target (the initial pass) "
                + "AND subagentWatchLoopPipe's .entriesChanged divert target (every later re-arm) — "
                + "ONE pipe for both. A head stage reads SubagentsState.bySession[id] directly "
                + "(kernel.buffer.read), Infrastructure.Subagent.listSubagents re-lists the current "
                + "subagents/ entries, Compute.Subagent.diffSubagents reduces to the new-only refs, "
                + "and the final stage diverts into decodeAndPublishSubagentsPipe built from those "
                + "refs (a fork's branch array must be fixed at pipe-construction time; there is no "
                + "executor boundary mid-loop to pre-size it from, so the just-diffed array rides as "
                + "a captured parameter instead — the mechanical equivalent of "
                + "fetchSpySessionsPipe(fileCount:)'s executor-side sizing, applied to a stage)."
        ),
        PipeDescriptor(
            key: "Circuit.Subagent.decodeAndPublish", title: "decodeAndPublishSubagentsPipe",
            pipe: decodeAndPublishSubagentsPipe(cursor: SubagentWatchCursor(id: "<probe>", handle: SubagentWatchHandle()), refs: []),
            note: "Not a dispatch endpoint — reloadSubagentsPipe's own divert target, built fresh per "
                + "reload from the just-diffed new-only refs (0 branches shown; production builds one "
                + "per new SubagentFileRef). Each branch captures its own ref (no index re-picking "
                + "needed — nothing can shrink between the diff and this fork). kernel.call elimination "
                + "reshaped Infrastructure.Subagent.readSubagentMeta's own "
                + "contract (Data throws -> Data? throws, the handler catching the vanished-file case "
                + "itself) — a branch is now .pipe(readSubagentMeta) + a Switch that diverts a nil to "
                + ".abort(nil) (searchCatalogPipe's per-file swallow precedent, now a value + switch "
                + "instead of a caught throw) before Compute.Subagent.decodeMeta (whose own nil — "
                + "malformed JSON — flows through identically); the join compactMaps both origins away. "
                + "The trailing effect is "
                + "fetch (ConversationState.status[id]) + place (SubagentsState.addDetected) only, "
                + "and the final stage re-arms subagentWatchLoopPipe — a successful reload is not a "
                + "reason to stop watching."
        ),
        PipeDescriptor(
            key: "Circuit.Subagent.watchLoop", title: "subagentWatchLoopPipe",
            pipe: subagentWatchLoopPipe(SubagentWatchCursor(id: "<probe>", handle: SubagentWatchHandle())),
            note: "Not a dispatch endpoint — the shared divert target reloadSubagentsPipe's (and "
                + "decodeAndPublishSubagentsPipe's) tail jumps into on every re-arm. "
                + "Infrastructure.Subagent.nextSubagentChange awaits the handle's next signal; the "
                + "Switch translates it: .entriesChanged diverts into reloadSubagentsPipe (fired "
                + "uniformly whether the change was new subagents/ content or a deeper level's first "
                + "appearance), .vanished into subagentCleanupWatchPipe, .stopped aborts. A "
                + "framework-guaranteed iteration (O(1) stack), never a recursion — the "
                + "Sessions/WatchLoop.swift shape applied to a staged directory signal."
        ),
        PipeDescriptor(
            key: "Circuit.Subagent.cleanup", title: "subagentCleanupWatchPipe",
            pipe: subagentCleanupWatchPipe(SubagentWatchCursor(id: "<probe>", handle: SubagentWatchHandle())),
            note: "Not a dispatch endpoint — subagentWatchLoopPipe's .vanished divert target. "
                + "effect(SubagentsState.lastExit=.vanished) settles the exit reason BEFORE "
                + "tap(Infrastructure.Subagent.unwatchSubagents) releases the watcher's resources "
                + "(idempotent), then aborts — the loop ends, no re-arm at any of the 3 staged levels."
        ),
        PipeDescriptor(
            key: "Circuit.Subagent.loadConversation", title: "loadSubagentConversationPipe",
            pipe: loadSubagentConversationPipe("<probe>"),
            note: "Dispatch payload SessionID (the agentID) from SessionsViewModel.openSubagentTab's "
                + "dedupe-gated dispatch. appendingSubagentReloadStages resolves "
                + "SubagentMeta.transcriptPath directly from SubagentsState (never "
                + "Infrastructure.Sessions.resolve/History.resolveRef — a subagent has no managed "
                + "record), indexes + digests it with includeSidechain: true (a subagent transcript is "
                + "entirely isSidechain: true lines), and publishes under the agentID key — the same "
                + "ConversationState/ConversationView machinery a managed session's hydrate uses."
        ),
        PipeDescriptor(
            key: "Circuit.Subagent.watchTranscript", title: "watchTranscriptPipe",
            pipe: watchTranscriptPipe("<probe>"),
            note: "dispatch arms + kernel.run fire-and-forget (arm-and-launch, kernel.call "
                + "elimination) — completion observed via "
                + "WatchHandlesState.handles[agentID], never kernel.call. Dispatch payload SessionID "
                + "(the agentID) from SessionsViewModel's per-tab subagent watch Task "
                + "(reconcileWatches). Reuses "
                + "Infrastructure.History.watch/nextChange/unwatch and WatchHandlesState directly "
                + "(keyed by agentID, which never collides with a managed session's UUID). "
                + "Infrastructure.History.watch's own contract inverted (kernel.call elimination: "
                + "WatchHandle? for every caller) — this pipe is now .pipe(watch) + "
                + "subagentWatchPreflightSwitch, the swallow sibling of WatchSession.swift's fail-fast "
                + "use of the same symbol. Preflight differs from watchSessionPreflightSwitch: a miss is "
                + "classified by whether ConversationState.indexedRef[agentID] was ever set — never seen "
                + "yet diverts into subagentTranscriptAppearanceWaitPipe (retry), seen-then-gone diverts "
                + "into the reused watchPreflightVanishedExitPipe (Sessions/WatchSession.swift, terminal)."
        ),
        PipeDescriptor(
            key: "Circuit.Subagent.transcriptAppearanceWait", title: "subagentTranscriptAppearanceWaitPipe",
            pipe: subagentTranscriptAppearanceWaitPipe("<probe>"),
            note: "Not a dispatch endpoint — watchTranscriptPipe's preflight divert target for a "
                + "transcript that has not yet appeared on disk (meta.json is written before the "
                + "subagent's own .jsonl — an observed ordering). A short fixed delay then re-diverts "
                + "into watchTranscriptPipe — a framework-guaranteed iteration, not a terminal exit "
                + "(no lastExit write on this path); ends only via Task cancellation (tab close)."
        ),
        PipeDescriptor(
            key: "Circuit.Subagent.transcriptWatchLoop", title: "subagentTranscriptWatchLoopPipe",
            pipe: subagentTranscriptWatchLoopPipe(WatchCursor(id: "<probe>", handle: WatchHandle())),
            note: "Not a dispatch endpoint — the shared divert target watchTranscriptPipe's Bridge "
                + "(TranscriptWatchLoopPipe+Bridge.swift) jumps into, and every re-arm "
                + "(reloadSubagentTranscriptPipe's success path, this loop's own .changed translation) "
                + "diverts straight back into. Infrastructure.History.nextChange awaits the handle's "
                + "next signal; the Switch translates it: .changed diverts into "
                + "reloadSubagentTranscriptPipe, .vanished into the reused cleanupWatchPipe "
                + "(Sessions/WatchLoop.swift, fully generic — no subagent-specific copy), .stopped "
                + "aborts. A framework-guaranteed iteration (O(1) stack), never a recursion."
        ),
        PipeDescriptor(
            key: "Circuit.Subagent.reloadTranscript", title: "reloadSubagentTranscriptPipe",
            pipe: reloadSubagentTranscriptPipe(WatchCursor(id: "<probe>", handle: WatchHandle())),
            note: "Not a dispatch endpoint — subagentTranscriptWatchLoopPipe's .changed divert target. "
                + "The SAME appendingSubagentReloadStages loadSubagentConversationPipe uses, with its "
                + "terminal stage diverting back into subagentTranscriptWatchLoopPipe even on success "
                + "(a successful reload is not a reason to stop watching) — unlike the digest-or-skip "
                + "optimization managed sessions get, every reload here always re-indexes + re-digests "
                + "(no real on-disk mtime is available before Infrastructure.History.index runs, and "
                + "Circuit cannot stat the file itself)."
        ),
        PipeDescriptor(
            key: "Circuit.Artifact.scan", title: "scanArtifactsPipe",
            pipe: scanArtifactsPipe(),
            note: "Dispatched on the Artifact pane's first appearance and by its manual refresh "
                + "button, and re-entered by artifactReloadPipe as a nested composing call (not a "
                + "divert) on every watch .changed signal. Replaces ArtifactsState.catalog from "
                + "~/.gazzo/images (Infrastructure.Artifact.scan ▶ Compute.Artifact.pair) — "
                + "idempotent, replace-whole."
        ),
        PipeDescriptor(
            key: "Circuit.Artifact.delete", title: "deleteArtifactPipe",
            pipe: deleteArtifactPipe("<probe>"),
            note: "Dispatch payload ArtifactID from the tile's confirmed \"Delete\" context-menu item. "
                + "Deletes the PNG + sidecar pair (Infrastructure.Artifact.delete, sidecar removal "
                + "best-effort) and removes the row from ArtifactsState.catalog by id immediately — "
                + "the images-directory watch would eventually notice the same removal, but this "
                + "pipeline's own change need not wait for that round trip."
        ),
        PipeDescriptor(
            key: "Circuit.Artifact.export", title: "exportArtifactPipe",
            pipe: exportArtifactPipe(ExportArtifactPayload(id: "<probe>", destination: URL(fileURLWithPath: "/dev/null"))),
            note: "Dispatch payload ExportArtifactPayload — the tile hover/detail-view/context-menu "
                + "\"Download…\" gesture, once the view's NSSavePanel confirms a destination. A thin "
                + "one-stage pipe (Infrastructure.Artifact.export copies the PNG out): unlike delete, "
                + "no ArtifactsState effect — the catalog's own ~/.gazzo/images tree is unchanged."
        ),
        PipeDescriptor(
            key: "Circuit.Artifact.watch", title: "armArtifactWatchPipe",
            pipe: armArtifactWatchPipe(),
            note: "dispatch arms + kernel.run fire-and-forget (arm-and-launch, kernel.call "
                + "elimination) — never kernel.call; ArtifactViewModel "
                + "dispatches on the pane's first appearance and does not await completion at all "
                + "(the design's own judgment — this watch runs for the app's whole lifetime, so "
                + "there is nothing meaningful to wait for). Quit-time teardown dispatches "
                + "Circuit.Artifact.unwatch with the handle read from ArtifactsState.watch. "
                + "Dispatch payload Void, long-running like the subagent directory watch. "
                + "Infrastructure.Artifact.watch "
                + "arms the kqueue on ~/.gazzo/images (created if absent) before returning; the "
                + "handle publishes into ArtifactsState.watch, then the Bridge enters "
                + "artifactReloadPipe — the initial scan pass, no separate special case."
        ),
        PipeDescriptor(
            key: "Circuit.Artifact.reload", title: "artifactReloadPipe",
            pipe: artifactReloadPipe(ArtifactWatchHandle()),
            note: "Not a dispatch endpoint — armArtifactWatchPipe's Bridge target (the initial pass) "
                + "AND artifactWatchLoopPipe's .changed divert target (every later re-arm). Re-scans "
                + "via a nested kernel.call to the ordinary Circuit.Artifact.scan endpoint (a "
                + "composing call, not a divert, so this pipe keeps control to continue), then a "
                + "Bridge re-arms the watch loop — a successful reload is not a reason to stop "
                + "watching."
        ),
        PipeDescriptor(
            key: "Circuit.Artifact.watchLoop", title: "artifactWatchLoopPipe",
            pipe: artifactWatchLoopPipe(ArtifactWatchHandle()),
            note: "Not a dispatch endpoint — the shared divert target artifactReloadPipe's own tail "
                + "jumps into on every re-arm. Infrastructure.Artifact.nextChange awaits the handle's "
                + "next signal; the Switch translates it: .changed diverts into artifactReloadPipe (a "
                + "framework-guaranteed iteration, O(1) stack), .stopped aborts (unwatch, or the "
                + "pane-lifetime Task was cancelled). Deliberately no .vanished case (v1 "
                + "simplification, see ArtifactStore's doc) — unlike the staged subagent directory "
                + "watch, there is only one fixed directory here."
        ),
        PipeDescriptor(
            key: "Circuit.Artifact.unwatch", title: "unwatchArtifactPipe",
            pipe: unwatchArtifactPipe(ArtifactWatchHandle()),
            note: "dispatch, fire-and-forget (teardown-only), never kernel.call — armArtifactWatchPipe's "
                + "own executor dispatches this from its release fallback (releaseArtifactWatch) rather "
                + "than resolving+unwatching inline, so a pane error/quit boundary never awaits the "
                + "release finishing. A thin one-stage pipe (Infrastructure.Artifact.unwatch, idempotent "
                + "— an unknown/already-unwatched handle is a no-op); no .effect here, since the caller "
                + "already cleared ArtifactsState.watch itself before dispatching."
        ),
        PipeDescriptor(
            key: "Circuit.ModelDownload.download", title: "downloadModelPipe",
            pipe: downloadModelPipe(ModelDownloadPreset(
                id: "<probe>", displayName: "<probe>", directoryName: "<probe>", components: []
            )),
            note: "dispatch arms + kernel.run fire-and-forget (arm-and-launch, kernel.call "
                + "elimination) — completion observed via "
                + "ModelDownloadState.phase, never kernel.call. Dispatch payload ModelDownloadPreset "
                + "from SettingsViewModel's download Task (the imagegen tab's \"Get …\" button) — a "
                + "~12 GB transfer runs for minutes; the conformance method fire-and-forgets the "
                + "event loop into a detached Task so the serial CommandBus is never parked behind "
                + "it. Infrastructure.ModelDownload.start runs the prechecks (existing "
                + "install, disk headroom — thrown before any network I/O) and mints the handle; "
                + "ModelDownloadState.begin publishes the pending component rows + the handle "
                + "(resources live in the buffer — the cancel saga and the executor's release "
                + "fetch it there); the Bridge enters the event loop. The executor is a stateless "
                + "error boundary: its catch releases via the buffer-held handle (dispatches "
                + "Circuit.ModelDownload.release, fire-and-forget — idempotent Infrastructure cancel + "
                + "staging cleanup), settles .idle on Task cancellation, "
                + "publishes .failed + the KernelErrorState banner otherwise."
        ),
        PipeDescriptor(
            key: "Circuit.ModelDownload.loop", title: "modelDownloadLoopPipe",
            pipe: modelDownloadLoopPipe(ModelDownloadCursor(presetID: "<probe>", handle: DownloadHandle())),
            note: "Not a dispatch endpoint — downloadModelPipe's Bridge target, and its own "
                + "Switch's self-divert target for every non-terminal event (a framework-"
                + "guaranteed iteration, O(1) stack). Infrastructure.ModelDownload.nextEvent "
                + "awaits the run's next signal (progress throttled Infrastructure-side); the "
                + "effect publishes it via ModelDownloadState's named transitions (terminal ones "
                + "clear the handle; .cancelled publishes nothing — the cancel saga already "
                + "settled .idle); the Switch translates: progress/componentDone re-arm, "
                + "completed/failed/cancelled abort."
        ),
        PipeDescriptor(
            key: "Circuit.ModelDownload.cancel", title: "cancelModelDownloadPipe",
            pipe: cancelModelDownloadPipe(),
            note: "Dispatch payload Void from the imagegen tab's Cancel button — the ONE short "
                + "ModelDownload command on the normal dispatch path (the Circuit.Agent.stop "
                + "shape). Gate: a head stage reads ModelDownloadState directly "
                + "(kernel.buffer.read) — no handle → abort (the download already ended; a stale "
                + "Cancel is silently done). Ordering is load-bearing: settleCancelled (.idle) "
                + "lands BEFORE Infrastructure.ModelDownload.cancel aborts the transfer, so the "
                + "loop's own .cancelled event finds the settle done and a user cancel never "
                + "renders as a failure."
        ),
        PipeDescriptor(
            key: "Circuit.ModelDownload.release", title: "releaseModelDownloadHandlePipe",
            pipe: releaseModelDownloadHandlePipe(DownloadHandle()),
            note: "dispatch, fire-and-forget (teardown-only), never kernel.call — downloadModelPipe's "
                + "own executor dispatches this from its release fallback (releaseModelDownload) rather "
                + "than resolving+cancelling inline, so an error/cancellation boundary never awaits the "
                + "release finishing. A thin one-stage pipe (Infrastructure.ModelDownload.cancel, "
                + "idempotent — also deletes staging); unlike cancelModelDownloadPipe above, does not "
                + "itself settle ModelDownloadState — the caller already decided (and will publish) how "
                + "the run ended."
        ),
        PipeDescriptor(
            key: "Circuit.Subagent.releaseConversation", title: "releaseSubagentConversationPipe",
            pipe: releaseSubagentConversationPipe("<probe>"),
            note: "Dispatch payload SessionID (the agentID) from SessionsViewModel's tab-close funnel, "
                + "once a subagent's last tab anywhere closes. The one buffer write "
                + "Presentation cannot make directly: drops every ConversationState entry keyed by the "
                + "agentID (ConversationState.removeSession, reused verbatim) — the same "
                + "unbounded-growth discipline pruneMentionState/closeTabsForVanishedSessions already "
                + "establish for other per-tab state."
        ),
        PipeDescriptor(
            key: "Circuit.ImageGen.listModels", title: "listImageModelsPipe",
            pipe: listImageModelsPipe(),
            note: "dispatch + ImageModelsState observation, never kernel.call (kernel.call elimination"
                + ") — SettingsViewModel.reloadInstalledImageModels dispatches "
                + "this on the imagegen tab's first appearance and after every download settle; no "
                + "completion wait (a short op — one directory stat + sort — not arm-and-launch). Marks "
                + "ImageModelsState.isLoading before the listing call "
                + "(Infrastructure.ImageGen.listModels — infallible in practice, a missing "
                + "~/.gazzo/models root yields an empty list, never a throw), then idempotent "
                + "replace-whole publishes the catalog and clears isLoading. Replaces the old direct "
                + "kernel.call(Callable.Infrastructure.ImageGen.listModels, ()) the settings VM used to "
                + "make (the TurnImageLoader-style Presentation-calls-Infrastructure-directly exception, "
                + "now retired)."
        ),
        PipeDescriptor(
            key: "Circuit.TurnImages.materialize", title: "materializeTurnImagePipe",
            pipe: materializeTurnImagePipe(MaterializeTurnImagePayload(
                sessionID: "<probe>", refID: "<probe>", line: ByteRange(offset: 0, length: 0),
                imageIndex: 0, mediaType: "image/png"
            )),
            note: "dispatch + TurnImagesState observation (awaitBufferCondition), never kernel.call "
                + "(kernel.call elimination — images cross the bus as file paths, not bytes) "
                + "— TurnImageLoader dispatches this for every .base64 TurnImageRef a "
                + "thumbnail/full-image/QuickLook request names; idempotent, the head Switch checks "
                + "TurnImagesState.results[key] first and no-ops if already resolved. Resolves the "
                + "session's indexed ref (ConversationState.indexedRef), reads the jsonl line back "
                + "(Infrastructure.History.readSlices), decodes the block "
                + "(Compute.History.decodeTurnImage), writes the bytes to the session's disk cache "
                + "(Infrastructure.TurnImageCache.write), and publishes the resulting path. Any miss "
                + "along the chain (no indexed ref, a stale/short read, an undecodable block, a "
                + "cache-write failure) publishes TurnImagesState.results[key] = .missing instead — a "
                + "value, never a silently dropped request. Replaces TurnImageLoader's former direct "
                + "kernel.call(Infrastructure.History.readSlices)/kernel.call(Compute.History.decodeTurnImage) "
                + "pair."
        ),
    ]
}
#endif
