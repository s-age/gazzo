import AppKit
import Foundation
import Observation
import Kernel
import Contract

/// Fires `Circuit.FileMention.search`: mint a fresh generation for `ownerID`
/// — synchronously, BEFORE the dispatch, so a back-to-back trigger for the
/// same owner always bumps past whatever this call just set — write it into
/// `FileMentionState`, then `dispatch` (never `kernel.call`; this site is
/// short enough not to need the arm-and-launch treatment) and wait for THIS
/// generation to settle (`awaitBufferCondition`) — a newer trigger
/// superseding this one before it settles counts as settled too, since
/// there is nothing left for this call to usefully wait for once its own
/// request no longer matters.
///
/// A free function, not a `SessionsViewModel` method, deliberately: it only
/// closes over `kernel` (never `self`), so wiring it into `composer(for:)`'s
/// and `startComposer(for:)`'s `mentionSearchTrigger` closures introduces no
/// new `SessionsViewModel` retain cycle through the composers it owns
/// (`resumeComposers`/`startComposers`).
///
/// Preserves the picker's observable behavior: `ComposerViewModel.scheduleMentionSearch`
/// awaits this closure before clearing `pendingMentionSearch`
/// (`isMentionSearchLoading`'s window).
@MainActor
private func triggerFileMentionSearch(
    kernel: Kernel, ownerID: ComposerMentionOwnerID, cwd: String, query: String
) async {
    let generation = (kernel.buffer.read(FileMentionState.self).generation[ownerID] ?? 0) + 1
    kernel.buffer.mutate(FileMentionState.self) { $0.generation[ownerID] = generation }
    kernel.dispatch(
        Callable.Circuit.FileMention.search,
        FileMentionSearchPayload(cwd: cwd, query: query, ownerID: ownerID, generation: generation)
    )
    _ = await awaitBufferCondition(kernel, FileMentionState.self) { state in
        guard state.generation[ownerID] == generation else { return true }
        switch state.resultsByOwner[ownerID] {
        case .success, .failed: return true
        case .idle, .loading, nil: return false
        }
    }
}

// MARK: - arm-and-launch completion waits
//
// `Circuit.Agent.start`/`.resume`/`.rewind` and the three `reconcileWatches`
// sagas are `dispatch`-armed (`AgentCircuit`/`SessionsCircuit`/
// `SubagentCircuit`'s conformance methods in `Sources/Circuit/Circuit.swift`
// fire-and-forget their long-running pipe into a detached `Task` and return
// immediately, so the serial CommandBus is never held for a run's whole
// lifetime) — launch (`dispatch`) and the completion signal (one of the
// waits below) are two separate steps, observed off the SAME buffer state
// the saga always published into.

/// `Circuit.Agent.start`/`.resume`/`.rewind`'s completion wait:
/// `ActiveRunsState.handles[id]` is "is a run live right now" for exactly one
/// session id, round-tripping nil → handle → nil regardless of the id's
/// history (`.end` always clears it), so waiting for it to become populated
/// THEN clear again is race-free even for `resume`/`rewind`'s length reused
/// ids. The "became populated" half is BOUNDED (`armTimeout`) — a safety net
/// for a run that fails before ever arming (a spawn error before
/// `ActiveRunsState.begin`, e.g. the `claude` binary being unresolvable):
/// genuinely rare, and a real launch arms in well under a second, but
/// without a bound this would hang `runTasks[id]`'s cleanup forever. No
/// thrown error carries information this wait needs — a bounded miss on
/// the arm half is exactly as final as an unbounded settle on the clear
/// half, from this method's point of view.
@MainActor
private func awaitRunSettled(kernel: Kernel, sessionID: SessionID, armTimeout: Duration = .seconds(10)) async {
    let armed = await awaitBufferCondition(kernel, ActiveRunsState.self, timeout: armTimeout) {
        $0.handles[sessionID] != nil
    }
    guard armed else { return }
    _ = await awaitBufferCondition(kernel, ActiveRunsState.self) { $0.handles[sessionID] == nil }
}

/// `Circuit.Sessions.watchSession`/`Circuit.Subagent.watchTranscript`'s
/// completion wait — `awaitRunSettled`'s shape applied to
/// `WatchHandlesState.handles`, which round-trips nil → handle → nil the
/// same way `ActiveRunsState.handles` does (`WatchHandlesState.begin`/`.end`
/// are the symmetric pair).
@MainActor
private func awaitWatchSettled(kernel: Kernel, id: SessionID, armTimeout: Duration = .seconds(10)) async {
    let armed = await awaitBufferCondition(kernel, WatchHandlesState.self, timeout: armTimeout) {
        $0.handles[id] != nil
    }
    guard armed else { return }
    _ = await awaitBufferCondition(kernel, WatchHandlesState.self) { $0.handles[id] == nil }
}

/// `Circuit.Subagent.watchSubagents`'s completion wait — `SubagentsState` has
/// no handle field to two-phase against directly (unlike `WatchHandlesState`).
/// Two earlier shapes were tried and rejected:
/// - A plain snapshot-then-wait-for-DIFFERENCE on `lastExit[id]`: a tab
///   closed and reopened resets only the VM-local `lastSubagentWatchExitReason`
///   gate, never `lastExit[id]` itself, so a SECOND attempt ending in the
///   exact SAME reason as a prior one (e.g. the same persistent lookup
///   failure) would leave `lastExit[id]` observably unchanged forever.
/// - Two-phase against `lastExit[id] == nil` as the "armed" sentinel
///   (`watchSubagentsPipe`'s head effect resets it to `nil` before any chance
///   of failure): raced under load — a fast attempt can reset-then-refail
///   between two of this `Task`'s own scheduling slices, so the FIRST check
///   after dispatch can observe the value having already skipped past `nil`
///   straight to the new failure, leaving the "armed" wait stuck until its
///   timeout even though the attempt had already finished.
///
/// `SubagentsState.generation[id]` fixes this: it only ever increases,
/// bumped in the SAME atomic `buffer.mutate` as the `lastExit = nil` reset,
/// so "current generation is greater than my pre-dispatch snapshot" is a
/// correct, non-racy "a newer attempt has begun" signal no matter how fast
/// the attempt runs or when this `Task` first gets to check — unlike
/// equality against a transient value, a monotonically increasing counter
/// can never be "skipped past" unnoticed.
@MainActor
private func awaitSubagentWatchSettled(kernel: Kernel, id: SessionID, armTimeout: Duration = .seconds(10)) async {
    let generationBeforeDispatch = kernel.buffer.read(SubagentsState.self).generation[id] ?? 0
    let armed = await awaitBufferCondition(kernel, SubagentsState.self, timeout: armTimeout) {
        ($0.generation[id] ?? 0) > generationBeforeDispatch
    }
    guard armed else { return }
    _ = await awaitBufferCondition(kernel, SubagentsState.self) { $0.lastExit[id] != nil }
}

/// View model for the managed-session pane: the session list read observably
/// from `SessionsState` (hydrated from disk at App boot), the set of **open
/// session tabs**, plus the drive side of both the start and resume sagas.
///
/// **Drive mode (arm-and-launch):** `Circuit.Agent.start`/`.resume`/`.rewind`
/// run for the child process's whole lifetime, so a per-session `Task` held
/// here (`runTasks`) `dispatch`es the saga — never `kernel.call`, which is
/// reserved for tests — and separately awaits its end off
/// `ActiveRunsState.handles[id]`
/// (`awaitRunSettled`, below). The saga itself fire-and-forgets its own long
/// run (`AgentCircuit.start`'s doc comment in `Sources/Circuit/Circuit.swift`),
/// so the serial `CommandBus` is never held for the run's whole lifetime.
/// Cancelling the Task (Stop) propagates into the pending `readLine`, which
/// terminates and reaps the child. Progress still arrives via the buffer
/// (`ConversationState`), never by return value.
@Observable
@MainActor
package final class SessionsViewModel {
    /// The managed sessions live in `kernel.buffer` (single source of truth,
    /// written by the session pipelines). Reading the buffer inside these
    /// computed properties — evaluated in the SwiftUI body — registers the
    /// observation that drives re-render.
    var sessions: [SessionMeta] { kernel.buffer.read(SessionsState.self).sessions }
    var isLoading: Bool { kernel.buffer.read(SessionsState.self).isLoading }

    /// Why GUI permission prompts are unavailable this launch (`nil` = the
    /// GazzoMCP server binary resolved at boot). Seeded once by App into
    /// `PermissionsState` — the Sessions pane renders it as a persistent
    /// warning strip above the composer, so a spawn that cannot show the
    /// permission dialog is never a silent degrade.
    var permissionPromptWarning: String? {
        kernel.buffer.read(PermissionsState.self).promptToolUnavailableHint
    }

    // MARK: - Tabs

    /// The pane tree — the open-pane/tab-group structure (not a single
    /// scalar session id). Each `.leaf` owns its own `TabGroup` (VSCode
    /// editor groups) — its tab strip plus which tab is showing; `active ==
    /// nil` is that pane's **new-session mode**
    /// (an empty conversation area plus its own start composer, see
    /// `startComposers`), also the launch default. Bound to `focusedPaneID`
    /// in `init` so both share the same initial `PaneID` — see the doc
    /// comment there.
    private(set) var paneTree: PaneNode
    /// Which pane is focused — the pane a sidebar row's click, a start/resume
    /// send, or a fork lands its result into. Exactly one pane is focused at
    /// all times (never "no focus").
    private(set) var focusedPaneID: PaneID

    /// Every open tab across every pane's group, in reading order, deduped —
    /// **derived, no longer stored:** the groups are the source of truth, so
    /// the invariant "every pane's sessionID ⊆ openTabs" holds structurally.
    /// This is the watch reconciler's and vanish sweep's roster ("every
    /// session the user is juggling, anywhere"). "Opened as a tab" remains a
    /// UI notion — VM state, not buffer state; not persisted across launches.
    package var openTabs: [SessionID] {
        var seen: Set<SessionID> = []
        return paneTree.leaves.flatMap(\.1.tabs).filter { seen.insert($0).inserted }
    }

    /// A tab close awaiting the "Stop and Close" confirmation — non-`nil`
    /// drives the alert in `SessionsView`. Carries the pane too (the × that
    /// was clicked belongs to one group). Lives in the VM (not a view
    /// `@State`) because two entry points funnel into it: the tab's ×
    /// button and the Cmd+W shortcut.
    package struct PendingTabClose: Equatable {
        package let pane: PaneID
        package let id: SessionID
    }

    private(set) var pendingClose: PendingTabClose?

    /// The pending close's session id — kept as the pre-group-rework name so
    /// the alert message and tests read the same.
    package var pendingCloseID: SessionID? { pendingClose?.id }

    /// One `Task` per running session — cancelling it stops the stream loop
    /// and reaps the child. UI-local by design (see arch-presentation).
    private var runTasks: [SessionID: Task<Void, Never>] = [:]

    /// One `Task` per open tab's file watch — the
    /// `runTasks` pattern applied to `Circuit.Sessions.watchSession`'s
    /// long-running loop. Lifetime is tied to "is the tab open," never to
    /// "is it shown in the focused pane" (`focusedSessionID`) — `openTabs`
    /// already means "every tab the user is juggling," so the pane tree
    /// (multiple panes visible at once) needed no
    /// changes here.
    private var watchTasks: [SessionID: Task<Void, Never>] = [:]
    /// One `Task` per open tab's subagent-detection watch — the `watchTasks`
    /// pattern applied to `Circuit.Subagent.watchSubagents`'s long-running
    /// loop. Armed by the SAME reconciler (`reconcileWatches`) under the
    /// SAME condition as `watchTasks` (open + managed + not already
    /// watched), PLUS the `lastSubagentWatchExitReason` gate below — a
    /// brand-new session's tab opens optimistically before Claude Code
    /// writes its native jsonl, so
    /// `Infrastructure.Subagent.watchSubagents` throwing `SessionNotFoundError`
    /// in that window is a real, common case, not a theoretical one; without
    /// a gate the reconciler would re-arm a failing Task on every reconcile
    /// tick for as long as the tab stays open. No UI reads
    /// `SubagentsState.bySession`/`.runStatus` yet — arm/disarm plumbing
    /// only; the tab representation is separate.
    private var subagentWatchTasks: [SessionID: Task<Void, Never>] = [:]
    /// The last watch's exit reason per session, read from
    /// `WatchHandlesState.lastExit` in `watchDidFinish` — the reconciler's
    /// allow-list gate (`nil` or `.stopped` permits re-arming; `.vanished`/
    /// `.failed` do not, until the tab closes and reopens).
    private var lastWatchExitReason: [SessionID: WatchExitReason] = [:]
    /// `lastWatchExitReason`'s sibling for subagent watches, read from
    /// `SubagentsState.lastExit` in `subagentWatchDidFinish`. Simpler
    /// allow-list than the session-file watch's: there is no explicit
    /// unwatch/stop command for subagent watches, so there is no
    /// `.stopped` case to allow through — ANY recorded reason (`.vanished` or
    /// `.failed`) blocks re-arming until the tab closes and reopens (cleared
    /// in `endWatch`, the same lifecycle point `lastWatchExitReason` resets
    /// at).
    private var lastSubagentWatchExitReason: [SessionID: SubagentWatchExitReason] = [:]
    /// Subagent tabs — synthetic
    /// `SessionID`-space tab ids (the agentID string itself, e.g.
    /// `agent-a143aa54f69da5759`; a `~/.gazzo` managed session's id is
    /// always a UUID, so the two spaces never collide). A subagent has no
    /// `~/.gazzo` record for `SessionsState` to carry it, so this VM-local
    /// side registry is what `isSubagentTab(_:)` — every other tab-generic
    /// path (`tabTitle`, `status(of:)`, `SessionPaneView`'s composer-hiding
    /// branch) checks — is keyed off. Populated by `openSubagentTab`,
    /// cleared by `endSubagentWatch` once the subagent's last tab anywhere
    /// closes.
    private var subagentTabs: [SessionID: SubagentMeta] = [:]
    /// One `Task` per open subagent tab's transcript watch — the
    /// `watchTasks`/`subagentWatchTasks` pattern applied to
    /// `Circuit.Subagent.watchTranscript`'s long-running loop. A DIFFERENT
    /// map from `subagentWatchTasks` above (the PARENT-session detection
    /// watch) — this one watches ONE subagent's own transcript file, keyed
    /// by agentID. Armed by the SAME `reconcileWatches` loop, under its own
    /// OR-branch (`isSubagentTab(id)` in place of "open + managed").
    private var subagentTranscriptWatchTasks: [SessionID: Task<Void, Never>] = [:]
    /// `subagentTranscriptWatchTasks`'s exit-reason gate, read from
    /// `WatchHandlesState.lastExit` (shared with
    /// managed-session file watches — an agentID never collides with a real
    /// session UUID) in `subagentTranscriptWatchDidFinish`. Same allow-list
    /// as `lastWatchExitReason`: `nil`/`.stopped` permits re-arming.
    private var lastSubagentTranscriptWatchExitReason: [SessionID: WatchExitReason] = [:]
    /// Dedupe gate for `Circuit.Subagent.loadConversation` dispatches — the
    /// `conversationLoadRequested` pattern applied to
    /// subagent tabs.
    private var subagentLoadRequested: Set<SessionID> = []
    /// Set by `cancelAllWatches()` (quit teardown) BEFORE cancelling any
    /// Task, so a cancelled watch's own `watchDidFinish` → `reconcileWatches`
    /// call cannot re-arm a fresh watch while the app is tearing down.
    private var isShuttingDown = false

    /// Every id that has ever appeared in `SessionsState.sessions` this
    /// launch — the orphan-tab guard's memory. A tab whose session vanished
    /// from the managed list (deleted by another path than the row's Delete
    /// action — e.g. an external `~/.gazzo` writer) must close, but a *freshly
    /// started* session legitimately has an open tab before its record lands
    /// in the state (the saga persists asynchronously) — "was managed once
    /// and isn't anymore" separates the two.
    private var everManagedIDs: Set<SessionID> = []

    /// Session ids for which `Circuit.Sessions.loadConversation` has already
    /// been dispatched this launch — a fire-and-forget dispatch has no
    /// completion signal, so re-firing on every row re-render must be deduped
    /// locally (the arch-presentation idempotency pattern). Shared by the
    /// tab-open hydrate (`openSession`/`openSessionInBackground`, which
    /// triggers hydration when a session is opened as a tab) and the
    /// row-appearance hydrate (`ensureConversationLoaded`, called from each
    /// row's `.onAppear` so every row can derive its title from the session's
    /// first user instruction, not only the open ones).
    private var conversationLoadRequested: Set<SessionID> = []

    /// One resume-scoped `ComposerViewModel` per managed session, built
    /// lazily on first open and cached (rather than rebuilt every time
    /// `SessionsView` re-renders) so a session's in-progress draft text
    /// survives switching tabs — and, deliberately, **surviving a tab close**
    /// too: closing a tab only closes the view, so reopening the session
    /// restores its unsent draft. UI-local by design.
    private var resumeComposers: [SessionID: ComposerViewModel] = [:]

    /// One start-scoped `ComposerViewModel` per "+" (new-session) pane — the
    /// `resumeComposers` pattern applied to the pane tree: every "+" leaf
    /// gets its own independent draft (ending the pre-pane-tree world where
    /// `GazzoApp`/`RootView`/`SessionsDetail` shared one `ComposerViewModel`
    /// instance across the whole app). Keyed by `PaneID` rather than
    /// `SessionID` because a "+" pane has no session yet — its lifetime is
    /// the pane's own. Cleanup rule (deliberately asymmetric with
    /// `resumeComposers`): `collapsePane(_:)` removes a pane from the tree
    /// entirely, so its entry is dropped there; a pane merely *degrading* to
    /// "+" (the non-focused branch of `closeTab`) keeps its paneID and thus
    /// its entry, exactly like a resume composer surviving its tab's close.
    private var startComposers: [PaneID: ComposerViewModel] = [:]

    private let kernel: Kernel

    package init(kernel: Kernel) {
        self.kernel = kernel
        let rootID = PaneID()
        self.paneTree = .leaf(rootID, .empty)
        self.focusedPaneID = rootID
    }

    /// The focused pane's tab group — `nil` only if the invariant
    /// "`focusedPaneID` always names a live leaf" was somehow broken.
    private var focusedGroup: TabGroup? {
        paneTree.group(of: focusedPaneID)
    }

    /// What the focused pane currently shows (its group's active tab; `nil`
    /// = its "+" mode). Views and tests should read this wherever the
    /// pre-pane-tree code meant "the one visible session" (the old
    /// `activeTabID`'s role).
    package var focusedSessionID: SessionID? {
        focusedGroup?.active ?? nil
    }

    /// `SubagentsState.runStatus[agentID]` mapped onto `RunStatus`'s two
    /// live-relevant cases — `.running` → `.streaming` (blue
    /// dot), `.done` → `.done(nil)` (green dot, no usage to show). Owning the
    /// mapping here (rather than in the tab View) keeps `sessionTab`'s
    /// `tabStatusDot(model.status(of:))` call unmodified.
    func status(of id: SessionID) -> RunStatus? {
        if let meta = subagentTabs[id] {
            switch kernel.buffer.read(SubagentsState.self).runStatus[meta.agentID] {
            case .running: return .streaming
            case .done: return .done(nil)
            case nil: return nil
            }
        }
        return kernel.buffer.read(ConversationState.self).status[id]
    }

    /// The effective keymap (Enter vs Cmd+Enter sends), the
    /// same resolution `composer(for:)` already does inline when building a
    /// resume composer's `keymap` closure — exposed here so the conversation
    /// pane's inline fork editor (`TurnRow`) can consult it too, via
    /// `ConversationView(keymapSource:)`.
    package var keymap: ComposerKeymap {
        ComposerKeymap(settings: kernel.buffer.read(SettingsState.self).settings)
    }

    /// Resolves `meta.model` (a raw alias string) to a display name via the
    /// effective catalog. An alias that cannot be resolved (right after
    /// settings load, a stale record of a hidden builtin, a deleted user
    /// model, etc.) is returned as-is — the same "raw value if it can't be
    /// converted" policy as the Composer picker's `label(for:)` Custom
    /// fallback.
    package func modelDisplayName(for meta: SessionMeta) -> String? {
        guard let model = meta.model else { return nil }
        let lineup = ModelCatalog.effective(kernel.buffer.read(SettingsState.self).settings)
        return ModelCatalog.resolve(cliValue: model, in: lineup)?.displayName ?? model
    }

    // MARK: - Bulk selection

    /// Whether the sidebar list is in checkbox-selection mode — UI-local (same
    /// tier as `openTabs`/`paneTree`): selecting rows for a bulk action has
    /// no buffer consequence until the delete actually fires.
    package var isSelecting: Bool = false
    /// The rows currently checked, while `isSelecting`. Cleared whenever
    /// selection mode ends (`endSelecting`) or the bulk delete fires
    /// (`deleteSelected`).
    package var selectedIDs: Set<SessionID> = []

    /// Enter selection mode seeded with one row. A long-press-to-select
    /// gesture was the design's first choice for this entry point, but a
    /// real-device check found it conflicts with `List(selection:)`'s own
    /// mouseDown handling (see `SessionsSidebar.selectButton`'s doc comment),
    /// so the shipped UI enters exclusively via the "Select…" button
    /// (`beginSelecting()` below, unseeded). Kept — and unit-tested — as its
    /// own entry point in case a future row-level affordance (a hover
    /// checkbox, a swipe) wants to seed the mode with the row it started on.
    package func beginSelecting(seeding id: SessionID) {
        isSelecting = true
        selectedIDs = [id]
    }

    /// Enter selection mode with nothing pre-checked — the "Select…" button's
    /// action, and the only entry point actually wired into `SessionsView`.
    package func beginSelecting() {
        isSelecting = true
    }

    /// Leave selection mode — the "Cancel" action and the bulk delete's own
    /// cleanup both funnel through this.
    package func endSelecting() {
        isSelecting = false
        selectedIDs.removeAll()
    }

    /// Toggle one row's checked state.
    package func toggleSelection(_ id: SessionID) {
        if !selectedIDs.insert(id).inserted { selectedIDs.remove(id) }
    }

    /// The ids eligible for bulk selection — a session currently `.streaming`
    /// is excluded (it cannot be deleted; offering to check it would just
    /// make "Select All" + delete silently skip it with no explanation at
    /// selection time). This is a snapshot read at the moment it's evaluated
    /// (`selectAll`'s call site) — `deleteSelected` re-checks status again
    /// right before dispatching, since a row can start streaming in the
    /// window between checking it and confirming the delete.
    package var selectableIDs: [SessionID] {
        sessions.filter { status(of: $0.id) != .streaming }.map(\.id)
    }

    /// Whether every currently-selectable row is checked — drives the
    /// "Select All" / "Deselect All" toggle label.
    package var isAllSelected: Bool {
        let selectable = selectableIDs
        return !selectable.isEmpty && Set(selectable).isSubset(of: selectedIDs)
    }

    /// Check every selectable row.
    package func selectAll() {
        selectedIDs = Set(selectableIDs)
    }

    /// Uncheck every row.
    package func deselectAll() {
        selectedIDs.removeAll()
    }

    /// The bulk-delete confirmation's verdict: re-filter against the CURRENT
    /// status (not the possibly-stale snapshot the checkboxes were set from —
    /// a selected row may have started streaming in the window between
    /// checking it and confirming), leave selection mode, then delete each
    /// surviving id through the existing single-session path (its cleanup +
    /// dispatch); the `CommandBus` serializes the resulting dispatches.
    package func deleteSelected() {
        let ids = selectedIDs.filter { status(of: $0) != .streaming }
        endSelecting()
        for id in ids { deleteSession(id) }
    }

    // MARK: - Tab lifecycle

    /// Open a session as a tab in the **focused pane's group** (the sidebar
    /// row's selection action). Already a tab there → just activate it.
    /// Opening a tab is what triggers lazy hydration.
    func openSession(_ id: SessionID) {
        openSession(id, into: focusedPaneID)
    }

    /// Open a session as a tab in a specific pane's group, **and focus that
    /// pane** — the pane that sent the prompt takes ownership of the
    /// new/resumed session. Used by
    /// `startSession(_:from:)` and `rewindSession(...)`, whose originating
    /// pane is known up front (the composer/fork edit that sent closed over
    /// its own `PaneID`).
    func openSession(_ id: SessionID, into pane: PaneID) {
        guard paneTree.group(of: pane) != nil else { return }
        paneTree = paneTree.updatingGroup(pane) { group in
            var group = group
            if !group.tabs.contains(id) { group.tabs.append(id) }
            group.active = id
            return group
        }
        focusedPaneID = pane
        loadConversationIfNeeded(id)
        reconcileWatches()
    }

    /// Open a session as a tab **without stealing focus** — the
    /// permission-badge conduit: a pending `ask_permission` request for a
    /// session with no open tab anywhere opens one in the focused pane's
    /// group (appended, never activated), so its badge has somewhere visible
    /// to hang. Only for managed ids — an unattributed request has no
    /// session tab to open.
    func openSessionInBackground(_ id: SessionID) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        guard !openTabs.contains(id) else { return }
        paneTree = paneTree.updatingGroup(focusedPaneID) { group in
            var group = group
            group.tabs.append(id)
            return group
        }
        loadConversationIfNeeded(id)
        reconcileWatches()
    }

    /// Open one detected subagent as a read-only tab (the manual
    /// entry point — the parent tab's "Subagent N" badge). `meta` is
    /// what the badge already observes off `SubagentsState.bySession[parentID]`;
    /// this method only registers it into the VM-local `subagentTabs` side
    /// registry — a subagent has no `~/.gazzo` record for `SessionsState` to
    /// carry it the way a managed session's tab does. Mirrors `openSession`'s
    /// shape, but does NOT arm `subagentTranscriptWatchTasks` directly — that
    /// stays `reconcileWatches`'s own OR-branch, so the "who arms this watch"
    /// invariant keeps exactly one owner regardless of entry point (the same
    /// reasoning `reconcileWatches`'s own doc states for "called on every
    /// event… rather than only at specific lifecycle points").
    package func openSubagentTab(_ meta: SubagentMeta, into pane: PaneID) {
        openSubagentTab(meta, into: pane, activate: true)
        focusedPaneID = pane
    }

    /// The shared funnel for opening one
    /// subagent tab into a specific pane: registry + `loadSubagentConversation`
    /// dispatch (dedup'd) + `reconcileWatches()` — the same obligations apply
    /// regardless of where the tab lands or whether it becomes
    /// the group's showing tab. `activate` decides only that; **this method
    /// never touches `focusedPaneID`** — the auto-placement rules
    /// (`autoOpenSubagentTab`) must never move it (see that method's doc), so
    /// focus-changing is left to a caller that deliberately wants it (the
    /// manual entry point above, which is now a thin wrapper over this).
    package func openSubagentTab(_ meta: SubagentMeta, into pane: PaneID, activate: Bool) {
        guard paneTree.group(of: pane) != nil else { return }
        subagentTabs[meta.agentID] = meta
        paneTree = paneTree.updatingGroup(pane) { group in
            var group = group
            if !group.tabs.contains(meta.agentID) { group.tabs.append(meta.agentID) }
            if activate { group.active = meta.agentID }
            return group
        }
        loadSubagentConversationIfNeeded(meta.agentID)
        reconcileWatches()
    }

    /// `openSubagentTab(_:into:)` against the focused pane.
    package func openSubagentTab(_ meta: SubagentMeta) {
        openSubagentTab(meta, into: focusedPaneID)
    }

    /// Whether `id` names an open subagent tab — the
    /// membership test `tabTitle`/`status(of:)`/`SessionPaneView`'s
    /// composer-hiding branch all check.
    package func isSubagentTab(_ id: SessionID) -> Bool {
        subagentTabs[id] != nil
    }

    /// The registered `SubagentMeta` for an open subagent tab, if any — what
    /// `SessionPaneView` reads to render the read-only header
    /// (agentType/description/spawnDepth).
    package func subagentMeta(for id: SessionID) -> SubagentMeta? {
        subagentTabs[id]
    }

    /// Every subagent detected under one PARENT session — read observably
    /// from `SubagentsState.bySession[id]` for the parent tab's "Subagent
    /// N" badge.
    package func subagents(for id: SessionID) -> [SubagentMeta] {
        kernel.buffer.read(SubagentsState.self).bySession[id] ?? []
    }

    /// `Circuit.Subagent.loadConversation`'s dedupe gate — the
    /// `loadConversationIfNeeded` pattern applied to subagent tabs.
    private func loadSubagentConversationIfNeeded(_ agentID: SessionID) {
        guard subagentLoadRequested.insert(agentID).inserted else { return }
        kernel.dispatch(Callable.Circuit.Subagent.loadConversation, agentID)
    }

    // MARK: - Auto-placement

    /// Every detected subagent, across every parent session, in one stable
    /// derivation order: `SubagentsState.bySession`
    /// (a `Dictionary` — unordered) sorted by `SessionID`, each session's own
    /// array concatenated in ITS existing (detection) order. Without this,
    /// `subagentIDs`'s `.onChange` equality check would flap on dictionary
    /// iteration order alone even when nothing actually changed.
    private var subagentMetasInOrder: [SubagentMeta] {
        let bySession = kernel.buffer.read(SubagentsState.self).bySession
        return bySession.keys.sorted().flatMap { bySession[$0] ?? [] }
    }

    /// `RootView`'s `.onChange(of:)` conduit — every detected
    /// agentID, in `subagentMetasInOrder`'s order. Mirrors
    /// `pendingPromptSessionIDs`: this only exposes the CURRENT value for
    /// `.onChange` to observe — novelty filtering is `autoOpenSubagentTab`'s
    /// once-only guard's job, not this property's.
    package var subagentIDs: [String] {
        subagentMetasInOrder.map(\.agentID)
    }

    /// Drag-in-flight queue — membership only, no order (the
    /// eventual drain re-derives order from `subagentMetasInOrder`). A `Set`
    /// so re-detecting an already-queued agentID is a no-op. Touched ONLY by
    /// `autoPlaceSubagents` (insert) and `drainPendingAutoPlacements`
    /// (drain+clear) — in particular NEVER `autoPlacementAttempted` (see that
    /// property's doc for why conflating the two would break the drain).
    private var pendingAutoPlacements: Set<String> = []

    /// Once-only guard for `autoOpenSubagentTab`, keyed by agentID — the
    /// `conversationLoadRequested`/`subagentLoadRequested` idiom applied to
    /// auto-placement. **The ONLY inserter is `autoOpenSubagentTab` itself.**
    /// Both `autoPlaceSubagents()`'s direct calls and
    /// `drainPendingAutoPlacements()`'s drain calls funnel through it, so
    /// "attempted" means the same thing regardless of entry path, and a
    /// manually-closed auto-opened tab never revives: the agentID stays
    /// marked attempted forever, even when the attempt itself no-opped (e.g.
    /// the completion filter below).
    private var autoPlacementAttempted: Set<String> = []

    /// The whole pane-tree area's last-known size — cached
    /// from `SessionsDetail.detail`'s `GeometryReader`, the only place that
    /// measures it, so `placeIntoSingleGroup`'s rule-3 split (triggered from a
    /// buffer observation, not a drag/gesture that already carries a fresh
    /// `availableSize`) has one to feed `canSplit`/`splitting`.
    private var lastKnownAvailableSize: CGSize?

    /// `SessionsDetail.detail`'s `GeometryReader` conduit — see
    /// `lastKnownAvailableSize`'s doc. Called with `initial: true` so the
    /// very first layout pass seeds this before any subagent could possibly
    /// be detected — without it the first auto-split would see `nil` and fall
    /// back to rule 4's append-only, a silent one-time regression.
    package func noteDetailAreaSize(_ size: CGSize) {
        lastKnownAvailableSize = size
    }

    /// The scan `RootView`'s `.onChange(of: subagentIDs)`/`.onAppear` call —
    /// mirrors `openTabsForPendingPrompts`'s shape: re-visit every currently
    /// known subagent every time, relying on `autoOpenSubagentTab`'s
    /// once-only guard (and this method's own `pendingAutoPlacements` queuing)
    /// to make repeat scans of an already-handled id free. Queuing during a
    /// drag is checked HERE, not inside `autoOpenSubagentTab` — see
    /// `pendingAutoPlacements`'s doc for why the queue must never touch
    /// `autoPlacementAttempted`.
    package func autoPlaceSubagents() {
        for meta in subagentMetasInOrder {
            if draggingSessionID != nil {
                pendingAutoPlacements.insert(meta.agentID)
            } else {
                autoOpenSubagentTab(meta)
            }
        }
    }

    /// Drains `pendingAutoPlacements` — called from `endSessionDrag()`'s tail,
    /// the single point every drag actually ends through (`onDrop` or the
    /// 10Hz `dragEndMonitor`). Applies `subagentMetasInOrder`'s stable order
    /// (never the `Set`'s own unordered iteration), then clears the queue.
    /// Each queued id reaches
    /// `autoOpenSubagentTab` for what is genuinely its first attempt —
    /// nothing touched `autoPlacementAttempted` while it sat queued.
    private func drainPendingAutoPlacements() {
        guard !pendingAutoPlacements.isEmpty else { return }
        let queued = pendingAutoPlacements
        pendingAutoPlacements.removeAll()
        for meta in subagentMetasInOrder where queued.contains(meta.agentID) {
            autoOpenSubagentTab(meta)
        }
    }

    /// The auto-placement funnel — THE only inserter of
    /// `autoPlacementAttempted`, so every entry path (direct scan, drain)
    /// gets first-time-only semantics for free. Order matters: the
    /// attempted-insert runs first (so a `.done` subagent below is marked
    /// attempted too, never retried), and the completion filter lives HERE —
    /// not at the scan/queue sites — so a subagent that finishes mid-drag is
    /// still caught at drain time.
    package func autoOpenSubagentTab(_ meta: SubagentMeta) {
        guard autoPlacementAttempted.insert(meta.agentID).inserted else { return }
        guard kernel.buffer.read(SubagentsState.self).runStatus[meta.agentID] != .done else { return }
        placeSubagentTab(meta)
    }

    /// Placement rules 1-4. Every branch funnels
    /// through `openSubagentTab(_:into:activate:)` — never `split`/
    /// `splitDrop`, both of which move `focusedPaneID` — so the registry/
    /// load/reconcile side effects fire identically to the manual badge path,
    /// and `focusedPaneID` never moves.
    private func placeSubagentTab(_ meta: SubagentMeta) {
        let leaves = paneTree.leaves
        let holderIndices = leaves.indices.filter { leaves[$0].1.tabs.contains(meta.parentSessionID) }
        // Rule 1: the focused pane if it holds the parent, else reading
        // order's first holder. No holder (the parent's tabs are all
        // closed) — no-op, the manual badge is the fallback.
        guard let basisIndex = holderIndices.first(where: { leaves[$0].0 == focusedPaneID }) ?? holderIndices.first
        else { return }

        guard leaves.count >= 2 else {
            placeIntoSingleGroup(meta, pane: leaves[basisIndex].0)
            return
        }

        // Rule 2: the next leaf after basis, wrapping, advancing past the
        // focused pane (never silently replace what the user is looking at)
        // up to `leaves.count - 1` times.
        var offset = 1
        var candidateIndex = (basisIndex + offset) % leaves.count
        while leaves[candidateIndex].0 == focusedPaneID, offset < leaves.count - 1 {
            offset += 1
            candidateIndex = (basisIndex + offset) % leaves.count
        }
        if leaves[candidateIndex].0 != focusedPaneID {
            openSubagentTab(meta, into: leaves[candidateIndex].0, activate: true)
        } else {
            // Every non-basis candidate is the focused pane (only possible
            // with exactly 2 groups) — append to basis without activating: a
            // DIFFERENT doctrine than the one above (don't silently replace
            // the PARENT session's own view with a child tab either).
            openSubagentTab(meta, into: leaves[basisIndex].0, activate: false)
        }
    }

    /// Rule 3/4: split `pane` into a fresh group showing only this subagent
    /// tab when the guard allows it; append to `pane` without activating
    /// (rule 4's fallback) when it does not — `pane`'s sole leaf is always
    /// `focusedPaneID` here (the tree's own invariant), so this is the same
    /// "don't replace what's showing" doctrine as rule 2's exhausted branch.
    private func placeIntoSingleGroup(_ meta: SubagentMeta, pane: PaneID) {
        if let availableSize = lastKnownAvailableSize,
           paneTree.canSplit(pane, edge: .right, availableSize: availableSize),
           let (tree, newPaneID) = paneTree.splitting(pane, edge: .right) {
            paneTree = tree
            openSubagentTab(meta, into: newPaneID, activate: true)
        } else {
            openSubagentTab(meta, into: pane, activate: false)
        }
    }

    /// Show one of `pane`'s own tabs (`nil` = its "+" new-session mode) and
    /// focus the pane — a pane's tab strip click. An id that is not a member
    /// of the pane's group is ignored — opening into a group is
    /// `openSession`'s job.
    func activateTab(_ id: SessionID?, in pane: PaneID) {
        guard let group = paneTree.group(of: pane) else { return }
        if let id, !group.tabs.contains(id) { return }
        paneTree = paneTree.updatingGroup(pane) { group in
            var group = group
            group.active = id
            return group
        }
        focusedPaneID = pane
    }

    /// `activateTab(_:in:)` against the focused pane — the pre-group-rework
    /// signature, kept for the cycling shortcuts and tests.
    func activateTab(_ id: SessionID?) {
        activateTab(id, in: focusedPaneID)
    }

    /// Show the focused pane's "+" new-session mode: an empty conversation
    /// area + that pane's own start composer (the pinned "New Session"
    /// button's action).
    func beginNewSession() {
        activateTab(nil, in: focusedPaneID)
    }

    /// Request closing one pane's tab (that strip's × button). Closing is
    /// *view-only* — never a session delete, and never an implicit stop:
    /// **when the session is mid-prompt (`.streaming` with a live run Task)
    /// AND this is its last tab anywhere, the close must be confirmed as
    /// "Stop and Close"** (user-specified behavior) — the alert is driven by
    /// `pendingClose`; `confirmStopAndCloseTab`/`cancelCloseTab` resolve it.
    /// The same session open in another pane's group keeps a live view, so
    /// closing this one is unconditional (nothing stops). A `.streaming`
    /// status *without* a live Task (a relic run from before a relaunch) has
    /// nothing to stop, so it closes straight away too.
    func requestCloseTab(_ id: SessionID, in pane: PaneID) {
        guard paneTree.group(of: pane)?.tabs.contains(id) == true else { return }
        let openElsewhere = paneTree.leaves.contains { $0.0 != pane && $0.1.tabs.contains(id) }
        if canStop(id) && !openElsewhere {
            pendingClose = PendingTabClose(pane: pane, id: id)
        } else {
            closeTab(id, in: pane)
        }
    }

    /// `requestCloseTab(_:in:)` against the focused pane — the
    /// pre-group-rework signature, kept for tests and single-strip callers.
    func requestCloseTab(_ id: SessionID) {
        requestCloseTab(id, in: focusedPaneID)
    }

    /// Close the focused pane's active tab (same confirmation path as the
    /// tab's × button). On a pane showing its "+" mode there is nothing to
    /// close. `handleCmdW()` below is the entry point the view's Cmd+W
    /// button actually calls; this stays as the close-a-tab half of that
    /// dispatch (kept as its own method so it stays directly testable).
    func requestCloseActiveTab() {
        guard let id = focusedSessionID else { return }
        requestCloseTab(id, in: focusedPaneID)
    }

    /// Cmd+W's dispatch, per-pane tab groups edition: Cmd+W always means
    /// "close the focused pane's active tab" (VSCode's ⌘W-closes-the-editor;
    /// the group folding itself away when its last tab closes lives in
    /// `closeTab`, not here). Only when the focused pane shows its "+" mode
    /// (no active tab to close) does Cmd+W fall back to collapsing the pane
    /// itself — folding an empty "+" pane away — and only in a multi-pane
    /// tree (single pane + "+": nothing to close at all, the view disables
    /// the shortcut).
    func handleCmdW() {
        if focusedSessionID != nil {
            requestCloseActiveTab()
        } else if paneTree.leaves.count > 1 {
            collapsePane(focusedPaneID)
        }
    }

    /// The alert's "Stop and Close" verdict: stop the run (dispatch the stop
    /// saga — it settles `.stopped`, SIGTERMs and reaps the child), then
    /// close the tab in the pane whose × (or Cmd+W) asked.
    func confirmStopAndCloseTab() {
        guard let pending = pendingClose else { return }
        pendingClose = nil
        stopSession(pending.id)
        closeTab(pending.id, in: pending.pane)
    }

    /// The alert's "Cancel" verdict: the tab stays open, the run keeps
    /// streaming.
    func cancelCloseTab() {
        pendingClose = nil
    }

    /// Remove one tab from one pane's group. The group-local neighbor
    /// fallback is the SAME rule the pre-group single strip used (the tab
    /// that slid into the closed tab's slot, else the new last tab, else the
    /// "+" mode — index computed BEFORE removal, load-bearing UX) — it just
    /// applies within this group now, and only when the closed tab was the
    /// group's active one. **A group whose last tab closes folds its pane
    /// out of the tree** (once every tab in an area is gone, that area's
    /// split undoes itself — the user-specified group-collapse rule), except
    /// the sole root pane, which degrades to its "+" mode instead (there is
    /// no split left to undo).
    /// The watch ends only when the session's last tab anywhere closed —
    /// `openTabs` is the cross-group union, so the check reads it after the
    /// group mutation.
    private func closeTab(_ id: SessionID, in pane: PaneID) {
        guard var group = paneTree.group(of: pane),
              let index = group.tabs.firstIndex(of: id) else { return }
        group.tabs.remove(at: index)
        if group.active == id {
            group.active = group.tabs.indices.contains(index) ? group.tabs[index] : group.tabs.last
        }
        paneTree = paneTree.updatingGroup(pane) { _ in group }
        if group.tabs.isEmpty, paneTree.leaves.count > 1 {
            collapsePane(pane)
        }
        guard !openTabs.contains(id) else { return }
        if isSubagentTab(id) {
            endSubagentWatch(for: id)
        } else {
            endWatch(for: id)
        }
    }

    /// Remove `id` from EVERY pane's group — the vanish sweep's and
    /// `deleteSession`'s funnel (the session itself is going away, so no
    /// per-pane × semantics apply). Pane ids are snapshotted first: a
    /// `closeTab` may collapse an emptied pane mid-walk, and `closeTab`'s own
    /// membership guard makes a stale id harmless.
    private func closeTabEverywhere(_ id: SessionID) {
        let panes = paneTree.leaves.filter { $0.1.tabs.contains(id) }.map(\.0)
        for pane in panes { closeTab(id, in: pane) }
    }

    /// End `id`'s file watch and clear its exit-reason
    /// memory — the single funnel every tab-close path (`closeTab` itself,
    /// so `confirmStopAndCloseTab`/`closeTabsForVanishedSessions`/
    /// `deleteSession` all get it for free) goes through. Reads the CURRENT
    /// handle out of the buffer at this exact moment (ABA-safe — the
    /// dispatch payload carries it verbatim, never re-resolved once the
    /// command actually runs); a no-op when no handle is currently recorded
    /// for `id`. Clearing `lastWatchExitReason` here (regardless of whether
    /// a handle existed) is what lets a reopen start from a clean slate —
    /// `reconcileWatches`'s allow-list treats `nil` the same as `.stopped`.
    /// Also clears `lastSubagentWatchExitReason` at the same
    /// lifecycle point — the ONLY way a failed/vanished subagent watch
    /// becomes armable again, since there is no explicit unwatch command for
    /// it to piggyback a reset onto.
    private func endWatch(for id: SessionID) {
        lastWatchExitReason[id] = nil
        lastSubagentWatchExitReason[id] = nil
        guard let handle = kernel.buffer.read(WatchHandlesState.self).handles[id] else { return }
        kernel.dispatch(Callable.Circuit.Sessions.unwatchSession, UnwatchSessionPayload(id: id, handle: handle))
    }

    /// The subagent-tab counterpart to `endWatch` — called
    /// from the SAME `closeTab` funnel once a subagent's last tab anywhere
    /// closes. Reuses `endWatch(for:)` verbatim for the
    /// `WatchHandlesState`/`Circuit.Sessions.unwatchSession` half: a subagent
    /// transcript watch was armed through the SAME
    /// `Infrastructure.History.watch` device a managed session's watch uses
    /// (`watchTranscriptPipe`'s own doc), so the SAME ABA-guarded unwatch
    /// command tears it down correctly — no separate "cancel the Task
    /// directly" path is needed here, unlike the PARENT-detection watch
    /// (`subagentWatchTasks`), which has no such command to piggyback on.
    /// The remaining subagent-only state (`subagentTabs`,
    /// `subagentLoadRequested`, `lastSubagentTranscriptWatchExitReason`) is
    /// VM-local and dropped directly; `ConversationState`'s buffer-side
    /// cleanup is not (arch-presentation's "never write `kernel.buffer`"), so
    /// it goes through `Circuit.Subagent.releaseConversation` — the same
    /// dispatch-only-cleanup shape `pruneMentionState` already establishes.
    private func endSubagentWatch(for id: SessionID) {
        endWatch(for: id)
        lastSubagentTranscriptWatchExitReason[id] = nil
        subagentTabs[id] = nil
        subagentLoadRequested.remove(id)
        kernel.dispatch(Callable.Circuit.Subagent.releaseConversation, id)
    }

    /// Cmd+Shift+] — activate the focused pane's next tab, wrapping through
    /// its "+" (the cycling shortcuts act on the focused group's own strip).
    func activateNextTab() {
        cycleTab(by: 1)
    }

    /// Cmd+Shift+[ — activate the focused pane's previous tab, wrapping
    /// through its "+".
    func activatePreviousTab() {
        cycleTab(by: -1)
    }

    private func cycleTab(by delta: Int) {
        guard let group = focusedGroup else { return }
        // The group's strip in visual order: its session tabs, then its fixed
        // trailing "+" (`nil`).
        let positions: [SessionID?] = group.tabs.map(Optional.some) + [nil]
        guard positions.count > 1 else { return }
        let current = positions.firstIndex(of: group.active) ?? positions.count - 1
        let next = positions[(current + delta + positions.count) % positions.count]
        activateTab(next, in: focusedPaneID)
    }

    /// Ctrl+Tab — activate the focused pane's next *session* tab (Chrome
    /// semantics: wraps tail↔head, never lands on the "+").
    func activateNextSessionTab() {
        cycleSessionTab(by: 1)
    }

    /// Ctrl+Shift+Tab — activate the focused pane's previous *session* tab.
    func activatePreviousSessionTab() {
        cycleSessionTab(by: -1)
    }

    /// `cycleTab(by:)`'s sessions-only sibling — deliberately a separate
    /// function, not a flag on `cycleTab`: the Cmd+Shift+]/[ strip walk
    /// includes the "+" position, this one never does.
    private func cycleSessionTab(by delta: Int) {
        guard let group = focusedGroup,
              !group.tabs.isEmpty,
              !(group.active != nil && group.tabs.count == 1)
        else { return }
        let next: SessionID
        if let active = group.active, let current = group.tabs.firstIndex(of: active) {
            next = group.tabs[(current + delta + group.tabs.count) % group.tabs.count]
        } else {
            // "+" mode showing: enter the strip at the near end.
            next = delta > 0 ? group.tabs.first! : group.tabs.last!
        }
        activateTab(next, in: focusedPaneID)
    }

    // MARK: - Pending prompt badges (permission + choice)

    /// How many `ask_permission` requests are waiting on this session —
    /// rendered as the badge on its tab and its sidebar row. Read observably
    /// from `PermissionsState` (written by the `Circuit.Permissions`
    /// pipelines off the FS-watched queue).
    func pendingPermissionCount(for id: SessionID) -> Int {
        kernel.buffer.read(PermissionsState.self).pending
            .count(where: { $0.sessionID == id })
    }

    /// How many `ask_choice` questions are waiting on this session — the
    /// choice twin of `pendingPermissionCount`, read observably from
    /// `ChoicesState`, rendered as its own badge (question bubble) so the two
    /// kinds of blockage stay tellable apart at a glance.
    func pendingChoiceCount(for id: SessionID) -> Int {
        kernel.buffer.read(ChoicesState.self).pending
            .count(where: { $0.sessionID == id })
    }

    /// The managed sessions that currently have pending prompts (permission
    /// requests or choice questions) — what the view's `.onChange` watches to
    /// auto-open background tabs (`openTabsForPendingPrompts`). Order follows
    /// the queues (permissions first, oldest first); duplicates collapsed.
    var pendingPromptSessionIDs: [SessionID] {
        var seen: Set<SessionID> = []
        let permissions = kernel.buffer.read(PermissionsState.self).pending.compactMap(\.sessionID)
        let choices = kernel.buffer.read(ChoicesState.self).pending.compactMap(\.sessionID)
        return (permissions + choices).filter { seen.insert($0).inserted }
    }

    /// Ensure every session with a pending prompt has an open tab (in the
    /// background — a prompt must never *steal* the tab focus, only earn a
    /// badge). The tab is where the request gets answered: its inline
    /// `PermissionInlinePrompt` / `ChoiceInlinePrompt` card, below the
    /// transcript.
    func openTabsForPendingPrompts() {
        for id in pendingPromptSessionIDs {
            openSessionInBackground(id)
        }
    }

    // MARK: - Orphan tabs (a session deleted behind the tab's back)

    /// The managed list's ids in order — what the view's `.onChange` watches
    /// to run the orphan-tab sweep below (the same observation conduit as
    /// `pendingPromptSessionIDs`).
    var managedSessionIDs: [SessionID] { sessions.map(\.id) }

    /// Close any tab whose session was managed once and has since vanished
    /// from `SessionsState.sessions` — the row's own Delete action already
    /// closes its tab directly (`deleteSession`), so this catches every
    /// *other* removal path (an external `~/.gazzo` writer, a future
    /// re-hydrate). Two ids are exempt: one that was **never** managed this
    /// launch (a freshly started session's tab legitimately precedes its
    /// record landing in the state), and one with a live run Task (its
    /// stream loop is still writing — the state change is not the whole
    /// story, and closing would bypass the "Stop and Close" confirmation).
    func closeTabsForVanishedSessions() {
        let current = Set(managedSessionIDs)
        everManagedIDs.formUnion(current)
        for id in openTabs where !current.contains(id)
            && everManagedIDs.contains(id)
            && runTasks[id] == nil {
            closeTabEverywhere(id)
            if pendingClose?.id == id { pendingClose = nil }
            pruneMentionState(forClosing: id)
            resumeComposers[id] = nil
            conversationLoadRequested.remove(id)
        }
        // A newly-persisted managed record may make a previously-unmanaged
        // open tab (start's optimistic tab, opened before its SessionMeta
        // landed) eligible for a watch for the first time — reconcile on
        // every managed-catalog change, not just vanish sweeps.
        reconcileWatches()
    }

    /// Drop a closed resume composer's `FileMentionState` slot — called just
    /// before dropping the `ComposerViewModel` itself, at both places that
    /// permanently discard one (`closeTabsForVanishedSessions` above,
    /// `deleteSession` below). Without this, `resultsByOwner` would keep
    /// growing forever: nothing else ever removes an entry once
    /// `Circuit.FileMention.search` writes it (only `.loading`/`.success`/
    /// `.failed` overwrite the SAME key), so a long-lived app session that
    /// resumes and closes many sessions would accumulate one stale slot per
    /// closed tab, unbounded. The start (non-resume) composer's owner id is
    /// deliberately never pruned — it lives for the app's whole lifetime, so
    /// its slot is meant to persist for as long as the app runs.
    ///
    /// Only this VM knows when a resume composer's lifecycle has actually
    /// ended (it owns `resumeComposers`), and `FileMentionState.resultsByOwner`'s
    /// owner-keying exists precisely so no Circuit pipeline needs to know
    /// about composer lifecycles at all — this is just the fire-and-forget
    /// `dispatch` naming which owner to drop. The membrane stays intact:
    /// `Circuit.FileMention.release` is the one place that actually writes
    /// `kernel.buffer` for this cleanup.
    private func pruneMentionState(forClosing id: SessionID) {
        guard let ownerID = resumeComposers[id]?.mentionOwnerID else { return }
        kernel.dispatch(Callable.Circuit.FileMention.release, FileMentionReleasePayload(ownerID: ownerID))
    }

    // MARK: - Hydration

    /// Hydrate one managed session's persisted conversation, at most once per
    /// launch. Only for ids already in the managed list: a freshly minted
    /// start id isn't persisted yet when `startSession` opens its tab (the
    /// saga saves the record asynchronously) — dispatching for it would only
    /// raise a spurious resolve error, and its live (optimistic-turn-seeded)
    /// stream loop owns the conversation anyway. Two callers: tab opening
    /// (`openSession`/`openSessionInBackground`) and row appearance
    /// (`ensureConversationLoaded`, below) — both go through this one dedupe
    /// gate.
    private func loadConversationIfNeeded(_ id: SessionID) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        guard conversationLoadRequested.insert(id).inserted else { return }
        kernel.dispatch(Callable.Circuit.Sessions.loadConversation, LoadConversationPayload(id: id))
    }

    /// Row-appearance-triggered hydration: every managed row needs its
    /// conversation loaded — not just the open ones — so its title can fall
    /// back to the first user instruction when it has no `name`. Called from
    /// `SessionRow`'s `.onAppear`; harmless to call for a row that already
    /// has turns (dedupe gate above; the pipeline's own hydration verdict is
    /// idempotent besides).
    func ensureConversationLoaded(_ id: SessionID) {
        loadConversationIfNeeded(id)
    }

    /// The session's first user turn's text, if its conversation has been
    /// hydrated (optimistically on send, or via `loadConversation`) —
    /// `ConversationState` read observably, same idiom as `status(of:)`.
    private func firstUserInstruction(for id: SessionID) -> String? {
        kernel.buffer.read(ConversationState.self).turns[id]?
            .first { $0.role == .user }?
            .text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The session row's title: `SessionMeta.name` (the frozen schema's own
    /// field) when set, else the first user instruction once its
    /// conversation is hydrated, else the id (the fallback) until
    /// hydration settles. Deriving this from `ConversationState` — rather
    /// than adding a field to `SessionMeta` — keeps the on-disk schema
    /// unchanged.
    func title(for meta: SessionMeta) -> String {
        if let name = meta.name, !name.isEmpty { return name }
        if let instruction = firstUserInstruction(for: meta.id), !instruction.isEmpty { return instruction }
        return meta.id
    }

    /// A tab's title, tolerant of the not-yet-persisted window: a freshly
    /// started session has an open tab before its `SessionMeta` record lands
    /// in `SessionsState` (the saga persists asynchronously), so fall back to
    /// the optimistic first user turn, then a placeholder — never render a
    /// raw UUID flash where a moment later a title appears.
    func tabTitle(for id: SessionID) -> String {
        // SubagentMeta.description (agentType when blank) —
        // never the first-user-instruction fallback below, which would
        // surface the Task tool's own prompt text instead of the tab's
        // identity.
        if let meta = subagentTabs[id] {
            return meta.description.isEmpty ? meta.agentType : meta.description
        }
        if let meta = sessions.first(where: { $0.id == id }) { return title(for: meta) }
        if let instruction = firstUserInstruction(for: id), !instruction.isEmpty { return instruction }
        return "New Session"
    }

    // MARK: - Runs

    /// Whether the session has a live, stoppable run. The truth is
    /// `ActiveRunsState` (the spawn stage published a handle there; the
    /// releases clear it) — status alone is not enough: a relic `.streaming`
    /// from before a relaunch has no handle and cannot be stopped.
    func canStop(_ id: SessionID) -> Bool {
        kernel.buffer.read(ActiveRunsState.self).handles[id] != nil && status(of: id) == .streaming
    }

    /// Start a new agent session from a submission that originated in a
    /// specific pane's own start composer (`startComposer(for:)`'s `onSend`)
    /// — "the pane that sent the prompt takes ownership of the new session":
    /// `openSession(_:into:)` lands the new session in `pane` and focuses
    /// it, regardless of which pane happened to
    /// be focused before the send. Blank prompts are already filtered out by
    /// `ComposerViewModel.submit`, but the guard stays here too — never trust
    /// a closure's caller not to change. Mints the session id up front —
    /// identity before dispatch — so the pane can open its tab and observe
    /// the conversation without a return value.
    ///
    /// This is the resume seam's start-side implementation: `ComposerView`
    /// only knows it collected a `ComposerSubmission` and handed it to
    /// `onSend`; this is where "the new-session tab → new session" becomes
    /// concrete. The submission's `directive.modelOverride` is always the
    /// picker's current selection (never `nil` — see `ComposerViewModel`)
    /// and for a brand-new session *is* the payload's model ("the picked
    /// model IS the payload model") — so it is lifted into
    /// `model:` here and the forwarded directive keeps only the cwd policy.
    package func startSession(_ submission: ComposerSubmission, from pane: PaneID) {
        guard !submission.prompt.isEmpty else { return }
        let sessionID = UUID().uuidString
        // The settings prompt tab's new-session defaults: the `.stay`
        // baseline cwd must be the same resolution the composer chip shows
        // (`defaultWorkingDirectory`, stale paths degrading to the dynamic
        // cwd), and the model fallback the same `ModelCatalog.defaultModel`
        // the picker defaults to — though the composer always sends a
        // non-nil `modelOverride`, so that branch is defensive only.
        let settings = kernel.buffer.read(SettingsState.self).settings
        let payload = StartAgentPayload(
            sessionID: sessionID,
            prompt: submission.prompt,
            name: submission.name,
            labels: [],
            model: submission.directive.modelOverride ?? ModelCatalog.defaultModel(settings),
            cwd: defaultWorkingDirectory(settings),
            options: submission.options,
            directive: ComposerDirective(cwdPolicy: submission.directive.cwdPolicy)
        )
        openSession(sessionID, into: pane)
        let kernel = kernel
        runTasks[sessionID] = Task {
            // Failures surface via ConversationState.status (.failed/.stopped)
            // — the saga's catch writes it before rethrowing. dispatch arms
            // the saga (never blocks the serial CommandBus for the run's
            // whole lifetime); awaitRunSettled observes its end off
            // ActiveRunsState — see that function's doc comment.
            kernel.dispatch(Callable.Circuit.Agent.start, payload)
            await awaitRunSettled(kernel: kernel, sessionID: sessionID)
            self.runDidFinish(sessionID)
        }
    }

    /// The resume-scoped composer for one managed session — built once per
    /// id and cached (see `resumeComposers`). `collectsLaunchOptions: false`
    /// skips the start-only inputs (an existing session isn't renamed by
    /// resuming it, and its persisted launch options are re-applied by
    /// Circuit, not re-collected); `allowsArbitraryCwd: false` keeps the
    /// candidate menu from offering a directory Claude Code's `--resume`
    /// would just fail against (see that property's doc comment).
    /// `modelCatalog`/`toolCatalog`/`keymap` derive their effective values
    /// from the `SettingsState` buffer per read, so the settings tabs' edits
    /// reach this cached composer too. `defaultTools` reads the resolved
    /// `SessionMeta.launchOptions`' own allowed/disallowed lists live from
    /// `SessionsState` (the `defaultModel` pattern below applied to tools) —
    /// this is only the resume tools popover's *pre-fill*: the persisted
    /// options are still what `Compute.Agent.resumePlan` re-applies on every
    /// resume; editing the popover only produces a call-scoped
    /// `ComposerDirective.toolsOverride` that evaporates after one send (see
    /// `ComposerViewModel.resumeToolsOverride`), never a rewrite of
    /// `meta.launchOptions` itself.
    /// `defaultModel` reads the session's current model live from
    /// `SessionsState` so the chip reflects the effective model persisted by
    /// each resume (resume writes the effective model back — see
    /// `AgentCompute.resumePlan`). `defaultCwd` is a constant from the
    /// session's stored cwd (cwd is immutable after session start). Both
    /// fall back to the `meta` values captured at construction if the session
    /// is no longer in the buffer. `onSend` targets
    /// `resumeSession(id:_:from:)`, reading `focusedPaneID` at send time
    /// (see that method's doc comment for why this composer cannot capture a
    /// single fixed pane).
    package func composer(for meta: SessionMeta) -> ComposerViewModel {
        if let existing = resumeComposers[meta.id] { return existing }
        let kernel = kernel
        let metaID = meta.id
        let fallbackModel = meta.model.map(ModelID.from(cliValue:)) ?? .haiku
        let defaultCwd = meta.cwd
        let fallbackTools = (meta.launchOptions?.allowedTools ?? [], meta.launchOptions?.disallowedTools ?? [])
        let vm = ComposerViewModel(
            defaultModel: { [kernel] in
                let stored = kernel.buffer.read(SessionsState.self).sessions
                    .first { $0.id == metaID }?.model
                return stored.map(ModelID.from(cliValue:)) ?? fallbackModel
            },
            defaultCwd: { defaultCwd },
            collectsLaunchOptions: false,
            allowsArbitraryCwd: false,
            toolCatalog: { ToolCatalog.effective(userTools: kernel.buffer.read(SettingsState.self).settings.userTools) },
            defaultTools: { [kernel] in
                guard let session = kernel.buffer.read(SessionsState.self).sessions.first(where: { $0.id == metaID }) else {
                    return fallbackTools
                }
                return (session.launchOptions?.allowedTools ?? [], session.launchOptions?.disallowedTools ?? [])
            },
            modelCatalog: { ModelCatalog.effective(kernel.buffer.read(SettingsState.self).settings) },
            keymap: { ComposerKeymap(settings: kernel.buffer.read(SettingsState.self).settings) },
            mentionSearchTrigger: { ownerID, cwd, query in
                await triggerFileMentionSearch(kernel: kernel, ownerID: ownerID, cwd: cwd, query: query)
            },
            mentionResultSource: { ownerID in
                kernel.buffer.read(FileMentionState.self).resultsByOwner[ownerID]
            },
            onSend: { [weak self] submission in
                guard let self else { return }
                self.resumeSession(id: meta.id, submission, from: self.focusedPaneID)
            }
        )
        resumeComposers[meta.id] = vm
        return vm
    }

    /// The "+" pane's own start composer — built once per `PaneID` and cached
    /// (see `startComposers`), the same lazy build-and-cache, provider-closure
    /// construction pattern as `composer(for:)`'s resume twin — every
    /// provider re-derives its value
    /// from `SettingsState`/`FileMentionState` fresh per read, so the
    /// settings tabs' edits reach every open "+" pane, not just the first.
    /// `onSend` closes over `pane` so `startSession(_:from:)` lands the new
    /// session — and focus — in the pane that actually sent it, per the
    /// "the pane that sent the prompt takes ownership" rule.
    package func startComposer(for pane: PaneID) -> ComposerViewModel {
        if let existing = startComposers[pane] { return existing }
        let kernel = kernel
        let vm = ComposerViewModel(
            defaultModel: { [kernel] in ModelCatalog.defaultModel(kernel.buffer.read(SettingsState.self).settings) },
            defaultCwd: { [kernel] in defaultWorkingDirectory(kernel.buffer.read(SettingsState.self).settings) },
            toolCatalog: { [kernel] in
                ToolCatalog.effective(userTools: kernel.buffer.read(SettingsState.self).settings.userTools)
            },
            defaultTools: { [kernel] in
                let settings = kernel.buffer.read(SettingsState.self).settings
                return (settings.defaultAllowedTools, settings.defaultDisallowedTools)
            },
            modelCatalog: { [kernel] in ModelCatalog.effective(kernel.buffer.read(SettingsState.self).settings) },
            keymap: { [kernel] in ComposerKeymap(settings: kernel.buffer.read(SettingsState.self).settings) },
            savedDirectories: { [kernel] in kernel.buffer.read(SettingsState.self).settings.savedDirectories },
            mentionSearchTrigger: { [kernel] ownerID, cwd, query in
                await triggerFileMentionSearch(kernel: kernel, ownerID: ownerID, cwd: cwd, query: query)
            },
            mentionResultSource: { [kernel] ownerID in
                kernel.buffer.read(FileMentionState.self).resultsByOwner[ownerID]
            },
            onSend: { [weak self] submission in self?.startSession(submission, from: pane) }
        )
        startComposers[pane] = vm
        return vm
    }

    /// Resume one managed session from a composer submission that originated
    /// in `pane`. `submission.directive` is forwarded as-is (unlike
    /// `startSession`, which lifts the picker's pick into `model:` and strips
    /// it from the directive) — Circuit's `resumeAgent`/
    /// `AgentCompute.effectiveModel`/`resumeCwdVerdict` own the model/cwd
    /// resolution against the resolved `SessionMeta`, so Presentation does
    /// not need to duplicate that logic here.
    ///
    /// Unlike `startSession`/`rewindSession`, this does **not** call
    /// `openSession(_:into:)` — resuming needs no new pane (every pane
    /// already showing this session already follows the same
    /// `ConversationState`/`ComposerViewModel`; see `composer(for:)`, cached
    /// by `SessionID` and therefore potentially rendered from more than one
    /// pane at once). It only moves focus to the sending pane and keeps the
    /// existing tab-membership/hydration/watch
    /// bookkeeping `openSession` would otherwise have done.
    package func resumeSession(id: SessionID, _ submission: ComposerSubmission, from pane: PaneID) {
        guard !submission.prompt.isEmpty else { return }
        let payload = ResumeAgentPayload(
            id: id,
            instruction: submission.prompt,
            directive: submission.directive,
            appendLabels: []
        )
        // The sending pane's group normally already holds this session (the
        // resume composer renders under its conversation) — the membership
        // ensure is defensive, for whatever edge case it does not.
        paneTree = paneTree.updatingGroup(pane) { group in
            var group = group
            if !group.tabs.contains(id) { group.tabs.append(id) }
            return group
        }
        focusedPaneID = pane
        loadConversationIfNeeded(id)
        reconcileWatches()
        let kernel = kernel
        runTasks[id] = Task {
            kernel.dispatch(Callable.Circuit.Agent.resume, payload)
            await awaitRunSettled(kernel: kernel, sessionID: id)
            self.runDidFinish(id)
        }
    }

    /// Branch a new session off `sourceID`, rewound to just before the
    /// edited user turn (the conversation row's "Edit and Fork" affordance,
    /// wired from `SessionPaneView`'s embedded `ConversationView`'s
    /// `onForkTurn`, which closes over its own `paneID`) — rewind exposed
    /// as a turn-level gesture. Same drive shape as `startSession(_:from:)`:
    /// mint the NEW session's id up front (identity before dispatch), land
    /// it (and focus) in `pane` via `openSession(_:into:)`, dispatch
    /// `Circuit.Agent.rewind` and await its settle (`awaitRunSettled`) from a
    /// per-session Task keyed by the new id. The anchor (which history the
    /// fork inherits) is
    /// Circuit's decision — Presentation only names the turn.
    package func rewindSession(sourceID: SessionID, turnID: UUID, instruction: String, pane: PaneID) {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let newSessionID = UUID().uuidString
        let payload = RewindAgentPayload(
            sourceID: sourceID,
            newSessionID: newSessionID,
            editedTurnID: turnID,
            instruction: trimmed
        )
        openSession(newSessionID, into: pane)
        let kernel = kernel
        runTasks[newSessionID] = Task {
            // Failures surface via ConversationState.status under the new id
            // (the saga's catch writes it before rethrowing) — same dispatch
            // + awaitRunSettled shape as start/resume.
            kernel.dispatch(Callable.Circuit.Agent.rewind, payload)
            await awaitRunSettled(kernel: kernel, sessionID: newSessionID)
            self.runDidFinish(newSessionID)
        }
    }

    // MARK: - Pane tree mutations

    /// Split `pane` into two along `edge`'s axis, but only if the result
    /// would still fit `availableSize` (typically the detail column's
    /// current frame) at the fixed 320×200 leaf floor, and the tree would
    /// still have at most `PaneNode.maxPaneCount` (4) leaves — returns
    /// whether the split actually happened. On success, **focuses the newly
    /// created pane** (judgment call — the design states this explicitly
    /// only for `collapsePane`'s promoted sibling; for split there is no
    /// unambiguous "the" other candidate — the pane a drag-drop gesture
    /// or a keyboard split aims at is, by construction, the
    /// one the user is about to use next, so landing focus there mirrors
    /// collapse's own "focus the pane you can still see/act on" reasoning).
    package func split(_ pane: PaneID, edge: DropEdge, availableSize: CGSize) -> Bool {
        guard paneTree.canSplit(pane, edge: edge, availableSize: availableSize) else { return false }
        guard let (tree, newPaneID) = paneTree.splitting(pane, edge: edge) else { return false }
        paneTree = tree
        focusedPaneID = newPaneID
        return true
    }

    /// An edge-zone drop (a tab drag-and-drop split, per-pane tab groups
    /// edition): split `pane` along `edge`, the freshly created pane opening
    /// as a one-tab group showing `dropped`. `source` is the group the drag
    /// started from (`nil` = a sidebar-row drag): a **tab** drag MOVES the
    /// tab, VSCode-style — it leaves `source`'s group afterward, and a
    /// source group thereby emptied folds its pane away (`closeTab`'s own
    /// collapse rule); a **sidebar** drag opens a new view, the sidebar row
    /// staying where it is. `availableSize` re-validates the guard at the
    /// moment of drop (not trusting whatever gated the zone's visibility at
    /// drag-start, since the window may have resized in between — hence the
    /// two-separate-checks requirement). Note the pane-count guard
    /// is checked against the tree BEFORE the move's source-side removal —
    /// dragging the sole tab out of a group at `maxPaneCount` panes is
    /// refused even though the net count would fit; accepted simplification.
    ///
    /// The removal runs AFTER the split (both are pure tree ops; the split
    /// needs `source` still present) and before the focus move, so a
    /// collapse-triggered focus reassignment can never override the "focus
    /// follows the drop" rule. Dragging a group's sole tab onto its own edge
    /// zone would split-then-collapse back to an identical single pane — a
    /// visual flicker for a no-op, so it is refused up front instead.
    package func splitDrop(
        _ dropped: SessionID, from source: PaneID?,
        onto pane: PaneID, edge: DropEdge, availableSize: CGSize
    ) -> Bool {
        guard paneTree.canSplit(pane, edge: edge, availableSize: availableSize) else { return false }
        if source == pane, paneTree.group(of: pane)?.tabs == [dropped] { return false }
        guard let (tree, newPaneID) = paneTree.splitting(pane, edge: edge) else { return false }
        paneTree = tree.updatingGroup(newPaneID) { _ in TabGroup(tabs: [dropped], active: dropped) }
        if let source { closeTab(dropped, in: source) }
        focusedPaneID = newPaneID
        loadConversationIfNeeded(dropped)
        reconcileWatches()
        return true
    }

    /// A tab-strip drop (the no-split flavor of drag-and-drop): add
    /// `dropped` to `pane`'s group — or just activate it when already a
    /// member — and focus the pane. Same move semantics as `splitDrop`: a
    /// tab drag (`source` non-nil) leaves its old group, an emptied source
    /// folds away; a sidebar drag adds without removing anything. Dropping a
    /// tab back onto its own strip (`source == pane`) degenerates to
    /// activate-and-focus.
    package func moveDrop(_ dropped: SessionID, from source: PaneID?, into pane: PaneID) {
        guard paneTree.group(of: pane) != nil else { return }
        paneTree = paneTree.updatingGroup(pane) { group in
            var group = group
            if !group.tabs.contains(dropped) { group.tabs.append(dropped) }
            group.active = dropped
            return group
        }
        if let source, source != pane { closeTab(dropped, in: source) }
        focusedPaneID = pane
        loadConversationIfNeeded(dropped)
        reconcileWatches()
    }

    // MARK: - Tab drag state

    /// The session mid-drag from a tab or sidebar row — non-nil for exactly
    /// the duration of one drag session. This **in-process flag, not the
    /// pasteboard,** is both the drop-zone overlay's mount signal (every
    /// `SessionPaneView` shows its 5 zones while this is set) and the drop
    /// payload's source of truth (a zone's `onDrop` reads it instead of
    /// decoding the `NSItemProvider`).
    ///
    /// Why not the pasteboard-typed route (a custom
    /// `UTType(exportedAs:)` + `Transferable` + a trigger `dropDestination`
    /// whose `isTargeted` mounts the zones): this app is a bundle-less SwiftPM
    /// executable, and a custom UTType never reaches the system's UTI
    /// database in that setup — verified directly: even with an Info.plist
    /// embedded via `-sectcreate __TEXT __info_plist` declaring the type,
    /// `UTType("com.s-age.gazzo.session-tab")` stays `nil` and the declared
    /// `public.data` conformance is not honored, so type matching (and with
    /// it every `isTargeted`/drop) silently fails on a real device. The drag
    /// is only ever meaningful inside this process anyway, so the id crosses
    /// from source to zone through the VM; the pasteboard carries a plain-text
    /// copy purely so AppKit has *something* to drag. Foreign-app drags can
    /// never land: while no gazzo drag is in flight the zones (the only drop
    /// targets) are hit-test-dead (`dropZonesOverlay`'s `allowsHitTesting`
    /// gate), and every `perform` guards on this id being non-nil.
    package private(set) var draggingSessionID: SessionID?

    /// The pane whose tab strip the drag started from — `nil` for a sidebar
    /// row's drag. This is what gives a drop its VSCode move-vs-open
    /// semantics (`splitDrop`/`moveDrop`'s `source`): a tab drag moves the
    /// tab out of this group, a sidebar drag copies a new view in.
    package private(set) var draggingSourcePane: PaneID?

    /// `.onDrag`'s provider closure marks the drag's *start*, but nothing
    /// marks its *end* when it misses every zone (Esc, dropped on the pane
    /// background or outside the window) — SwiftUI has no drag-ended
    /// callback. This task polls the physical left button at 10 Hz for the
    /// release; the 250 ms grace before clearing lets a zone's `onDrop`
    /// (fired by that same mouse-up) run `endSessionDrag` first, so a real
    /// drop is never raced out of its payload.
    @ObservationIgnored private var dragEndMonitor: Task<Void, Never>?

    /// Called by `.onDrag`'s provider closure — the one hook SwiftUI
    /// guarantees runs when (and only when) a drag session actually begins.
    /// `source` is the tab strip's own pane, or `nil` from the sidebar.
    package func beginSessionDrag(_ id: SessionID, from source: PaneID? = nil) {
        draggingSessionID = id
        draggingSourcePane = source
        dragEndMonitor?.cancel()
        dragEndMonitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard NSEvent.pressedMouseButtons & 0x1 == 0 else { continue }
                try? await Task.sleep(for: .milliseconds(250))
                if !Task.isCancelled { self?.endSessionDrag() }
                return
            }
        }
    }

    /// Clears the drag-in-flight state — called by whichever zone's `onDrop`
    /// consumed the drag, or by the monitor above when the drag ended on
    /// nothing.
    package func endSessionDrag() {
        dragEndMonitor?.cancel()
        dragEndMonitor = nil
        draggingSessionID = nil
        draggingSourcePane = nil
        drainPendingAutoPlacements()
    }

    /// Collapse `pane` out of the tree, promoting its sibling into the
    /// parent's position — a no-op when `pane` has no parent (a single-leaf
    /// tree; nothing to collapse). Focuses `leaves.first` of the promoted
    /// subtree (the design's own suggestion), but **only when `pane` was the
    /// focused pane** — collapsing only prunes `pane`'s own leaf and promotes
    /// its sibling subtree wholesale, so every OTHER leaf's `PaneID`
    /// (including whatever was focused) survives unchanged in the resulting
    /// tree; reassigning focus unconditionally would otherwise steal it away
    /// from a pane the user wasn't even closing. Also discards `pane`'s start
    /// composer draft, if it had one — `startComposers`' cleanup rule: a
    /// pane removed from the tree entirely (as opposed to merely degrading
    /// to "+", see `closeTab`) has reached the end of its lifetime.
    package func collapsePane(_ pane: PaneID) {
        guard let collapsed = paneTree.collapsing(pane) else { return }
        let wasFocused = focusedPaneID == pane
        paneTree = collapsed
        if wasFocused, let firstLeaf = collapsed.leaves.first?.0 {
            focusedPaneID = firstLeaf
        }
        startComposers[pane] = nil
    }

    /// Focus `pane` — a no-op if it is not (no longer) in the tree.
    package func focus(_ pane: PaneID) {
        guard paneTree.group(of: pane) != nil else { return }
        focusedPaneID = pane
    }

    /// Stop a running session — dispatch the first-class stop saga
    /// (`Circuit.Agent.stop`): it settles `.stopped` *before* SIGTERMing the
    /// child, so the loop's EOF can never mislabel the end as `.failed`. The
    /// per-session run Task is left to finish on its own (the loop observes
    /// the EOF and aborts; `runDidFinish` then drops the handle) — Task
    /// cancellation remains only as quit-time teardown (`cancelAllRuns`).
    func stopSession(_ id: SessionID) {
        kernel.dispatch(Callable.Circuit.Agent.stop, id)
    }

    /// Drop the Task handle once its run has settled (called by the run Task
    /// itself, after the saga returns). While a run streams, its watch loop
    /// (if one is armed) sits in the `.streaming` re-arm branch without
    /// actually reloading — an external write during that window latches in
    /// `SessionFileWatcher` but is never turned into a reload until the NEXT
    /// kqueue signal, which may not come if the run's own turns were the
    /// only source of change. Forcing one `loadConversation` dispatch here
    /// (only when a watch is actually armed for this id) is the missed-reload
    /// catch-up — same payload type
    /// `loadConversationIfNeeded` already dispatches.
    private func runDidFinish(_ id: SessionID) {
        runTasks[id] = nil
        if watchTasks[id] != nil {
            kernel.dispatch(Callable.Circuit.Sessions.loadConversation, LoadConversationPayload(id: id))
        }
    }

    // MARK: - Watches

    /// Level-trigger reconciler: converges `watchTasks` toward its one
    /// invariant — every id that is open, managed, not already watched, and
    /// whose last exit permits it (`nil` or `.stopped`) should have a watch
    /// Task running. Called on every event that could make the invariant
    /// false in either direction (`openTabs` changes, the managed catalog
    /// updates, a watch's own completion) rather than only at specific
    /// lifecycle points, so it can never drift out of sync with those events.
    private func reconcileWatches() {
        guard !isShuttingDown else { return }
        for id in openTabs
        where managedSessionIDs.contains(id)
            && watchTasks[id] == nil
            && (lastWatchExitReason[id] == nil || lastWatchExitReason[id] == .stopped)
        {
            let kernel = kernel
            watchTasks[id] = Task {
                kernel.dispatch(Callable.Circuit.Sessions.watchSession, id)
                await awaitWatchSettled(kernel: kernel, id: id)
                self.watchDidFinish(id)
            }
        }
        // Subagent-detection watches — the same
        // reconciler loop, the same "open + managed + not already watched"
        // condition, PLUS `lastSubagentWatchExitReason`'s gate: arm only when
        // this session has never (yet) failed — there is no `.stopped`
        // allow-through case (no explicit unwatch command exists for this
        // watch), so ANY recorded reason blocks re-arming until the tab
        // closes and reopens (`endWatch` resets it to `nil`).
        for id in openTabs
        where managedSessionIDs.contains(id)
            && subagentWatchTasks[id] == nil
            && lastSubagentWatchExitReason[id] == nil
        {
            let kernel = kernel
            subagentWatchTasks[id] = Task {
                kernel.dispatch(Callable.Circuit.Subagent.watchSubagents, id)
                await awaitSubagentWatchSettled(kernel: kernel, id: id)
                self.subagentWatchDidFinish(id)
            }
        }
        // Subagent-transcript live-tail watches — the SAME
        // reconciler loop, OR'd in alongside the two above: "open" (not
        // "managed" — a subagent has no `~/.gazzo` record) + not already
        // watched + the `WatchHandlesState`-backed allow-list this watch
        // shares with managed sessions (`nil`/`.stopped` permits re-arming).
        // `openSubagentTab` deliberately does NOT arm this directly — this
        // loop is the single owner, per its own doc above.
        for id in openTabs
        where isSubagentTab(id)
            && subagentTranscriptWatchTasks[id] == nil
            && (lastSubagentTranscriptWatchExitReason[id] == nil || lastSubagentTranscriptWatchExitReason[id] == .stopped)
        {
            let kernel = kernel
            subagentTranscriptWatchTasks[id] = Task {
                kernel.dispatch(Callable.Circuit.Subagent.watchTranscript, id)
                await awaitWatchSettled(kernel: kernel, id: id)
                self.subagentTranscriptWatchDidFinish(id)
            }
        }
    }

    /// A watch loop's completion: drop its Task handle, read WHY it ended
    /// from the buffer (Circuit's Void-return convention — the reason is
    /// never the call's return value), remember it, then re-run the
    /// reconciler (`.stopped` re-arms immediately; `.vanished`/`.failed`
    /// leave the guard closed until the tab closes and reopens).
    private func watchDidFinish(_ id: SessionID) {
        watchTasks[id] = nil
        let reason = kernel.buffer.read(WatchHandlesState.self).lastExit[id] ?? .failed
        lastWatchExitReason[id] = reason
        reconcileWatches()
    }

    /// A subagent-detection watch loop's completion: drop its Task handle,
    /// read WHY it ended from
    /// `SubagentsState.lastExit` (defaulting to `.failed` when the loop
    /// ended without ever recording a reason — the SAME fallback
    /// `watchDidFinish` applies, since a Void-returning Circuit call has no
    /// other completion signal), remember it, then re-run the reconciler.
    /// This is what keeps a brand-new session's `watchSubagents` throwing
    /// before its native jsonl exists from retrying on every reconcile
    /// tick — the recorded reason blocks re-arming until the tab closes
    /// and reopens.
    private func subagentWatchDidFinish(_ id: SessionID) {
        subagentWatchTasks[id] = nil
        let reason = kernel.buffer.read(SubagentsState.self).lastExit[id] ?? .failed
        lastSubagentWatchExitReason[id] = reason
        reconcileWatches()
    }

    /// A subagent-transcript watch loop's completion — the
    /// `watchDidFinish` shape applied to `subagentTranscriptWatchTasks`:
    /// drop the Task handle, read WHY it ended from `WatchHandlesState.lastExit`
    /// (shared with managed-session watches), remember it, re-run the
    /// reconciler (`.stopped` re-arms immediately; `.vanished`/`.failed`
    /// leave the guard closed until the tab closes and reopens).
    private func subagentTranscriptWatchDidFinish(_ id: SessionID) {
        subagentTranscriptWatchTasks[id] = nil
        let reason = kernel.buffer.read(WatchHandlesState.self).lastExit[id] ?? .failed
        lastSubagentTranscriptWatchExitReason[id] = reason
        reconcileWatches()
    }

    /// Quit-time teardown for watch loops — arch-app's fold-in, the
    /// `cancelAllRuns()` pattern applied to `watchTasks`. `isShuttingDown` is
    /// set FIRST, before any Task is cancelled, so a cancelled watch's own
    /// `watchDidFinish` → `reconcileWatches` call cannot re-arm a fresh watch
    /// mid-teardown. Also cancels every subagent-detection watch
    /// (`subagentWatchTasks`) and every subagent-transcript watch
    /// (`subagentTranscriptWatchTasks`) the same way.
    package func cancelAllWatches() {
        isShuttingDown = true
        for task in watchTasks.values { task.cancel() }
        watchTasks.removeAll()
        for task in subagentWatchTasks.values { task.cancel() }
        subagentWatchTasks.removeAll()
        for task in subagentTranscriptWatchTasks.values { task.cancel() }
        subagentTranscriptWatchTasks.removeAll()
    }

    /// Delete a managed session's record — the row's "Delete" context-menu
    /// action (Presentation runs the confirmation dialog before calling
    /// this). Short command → `dispatch`: `Circuit.Sessions.delete` refuses
    /// (and raises the error banner) while the session is `.streaming`, so
    /// this method does not duplicate that check — it only drops the
    /// UI-local state this VM held for the id (its open tab, resume composer
    /// draft, hydration dedupe marker, pending-close alert) so a tab doesn't
    /// linger on a session that is about to disappear.
    func deleteSession(_ id: SessionID) {
        closeTabEverywhere(id)
        if pendingClose?.id == id { pendingClose = nil }
        pruneMentionState(forClosing: id)
        resumeComposers[id] = nil
        conversationLoadRequested.remove(id)
        kernel.dispatch(Callable.Circuit.Sessions.delete, DeleteSessionPayload(id: id))
    }

    /// Rename a managed session's record — the row's "Rename" context-menu
    /// action (Presentation collects the new text via an inline prompt before
    /// calling this). Short command → `dispatch`: `Circuit.Sessions.rename`
    /// has no streaming guard (renaming only touches metadata), so this
    /// method has no UI-local state to drop, unlike `deleteSession`.
    func renameSession(_ id: SessionID, to name: String) {
        kernel.dispatch(Callable.Circuit.Sessions.rename, RenameSessionPayload(id: id, name: name))
    }

    /// Cancel every running session `Task` — arch-app's quit-cleanup fold-in
    /// ("cancel every running session Task so ClaudeCLIAgent reaps its child
    /// processes"). `GazzoApp`'s `AppDelegate.applicationWillTerminate` calls
    /// this; each cancellation propagates into the pending `readLine`, whose
    /// handler SIGTERMs the child and unblocks the read, so the executor's
    /// cleanup path reaps it before the app process itself exits.
    package func cancelAllRuns() {
        for task in runTasks.values { task.cancel() }
        runTasks.removeAll()
    }
}
