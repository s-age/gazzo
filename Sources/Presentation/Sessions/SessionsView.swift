import SwiftUI
import Contract
import UniformTypeIdentifiers

/// The managed-session pane, split into the two halves `RootView`'s single
/// `NavigationSplitView` composes (the pane owns no split view of its own
/// since the segmented-sidebar rework):
///
/// - `SessionsSidebar` — the sidebar half: the gazzo-managed sessions
///   (`SessionsState`, hydrated from `~/.gazzo` at boot) with the
///   "New Session" button pinned at the **bottom** — the
///   durable index of *every* managed session (rename/delete live here).
/// - `SessionsDetail` — the detail half: a **tab strip** over the open
///   sessions plus the fixed trailing "+" (new-session) tab, with the focused
///   tab's conversation + composer beneath it.
///
/// Tabs are "the sessions the user is juggling right now" — selecting a
/// sidebar row opens the session as a tab (focuses it when already open);
/// closing a tab only closes the *view* (never deletes, never implicitly
/// stops — a mid-prompt session's close must be confirmed as "Stop and
/// Close", see `SessionsViewModel.requestCloseTab`). The fixed "+" tab is a
/// permanent tab position for the new-session mode: an empty conversation
/// area + the start composer (injected `composer`,
/// wired to `SessionsViewModel.startSession` → `Circuit.Agent.start`).
/// Sending opens the freshly minted session as a focused tab, where the live
/// stream renders.
///
/// Keyboard: Cmd+W closes the focused tab (disabled on "+", so it falls
/// through to the window's Close), Cmd+Shift+[ / Cmd+Shift+] cycle the tabs
/// (macOS's standard Show Previous/Next Tab equivalents), wrapping through
/// "+". The shortcuts are hidden buttons on `SessionsDetail` — the segmented
/// pane switch removes the whole Sessions subtree from the hierarchy while
/// Spy is frontmost, so they stay inert there.
package struct SessionsSidebar: View {
    private let model: SessionsViewModel
    /// The row pending delete confirmation — `nil` means no dialog is
    /// showing. View-local UI state (same idiom as `SpyDetail`'s
    /// `showingImportSheet`): purely ephemeral, never observed elsewhere.
    /// (The tab-close confirmation is different: it lives in the VM as
    /// `pendingCloseID`, because both the × button and Cmd+W funnel into it.)
    @State private var pendingDeleteID: SessionID?
    /// The row pending a rename, plus the prompt's in-progress text — `nil`
    /// id means no alert is showing. Same view-local idiom as
    /// `pendingDeleteID`; `renameText` is seeded from the row's current
    /// title when the prompt opens.
    @State private var renamingID: SessionID?
    @State private var renameText: String = ""
    /// Bulk-delete confirmation gate — same view-local idiom as
    /// `pendingDeleteID`, but keyed off `model.selectedIDs` rather than one
    /// row.
    @State private var pendingBulkDelete = false

    package init(model: SessionsViewModel) {
        self.model = model
    }

    /// **Why this list takes no `List(selection:)` binding (see
    /// `selectButton`'s doc comment for the related long-press finding):** a
    /// plain, precisely-hit `Button` inside a row of a macOS
    /// `List(selection:)` never receives its tap — the NSTableView
    /// backing the List consumes the mouseDown for its own native row
    /// highlight first (confirmed: the checkbox stayed unchecked, "0
    /// selected" never advanced, while the row lit up with the table's own
    /// highlight). So `List` here takes **no** `selection:` binding at all —
    /// navigation is a plain `.onTapGesture` per row (guarded off while
    /// `isSelecting`), and the "this row is the open tab" highlight is a
    /// manual `.listRowBackground` keyed on `focusedSessionID`, the same
    /// `AnyShapeStyle(.selection)` idiom `SessionsDetail`'s tab strip already
    /// uses for its own active-tab tint. With no competing table-level
    /// selection, the checkbox `Button` and the row's tap gesture each get
    /// their own hits exactly where SwiftUI's ordinary hit-testing says they
    /// should.
    package var body: some View {
        VStack(spacing: 0) {
            if model.isSelecting {
                selectionHeader
                Divider()
            }
            List(model.sessions) { meta in
                SessionRow(
                    title: model.title(for: meta),
                    meta: meta,
                    modelDisplayName: model.modelDisplayName(for: meta),
                    status: model.status(of: meta.id),
                    pendingPermissionCount: model.pendingPermissionCount(for: meta.id),
                    pendingChoiceCount: model.pendingChoiceCount(for: meta.id),
                    isSelecting: model.isSelecting,
                    isSelected: model.selectedIDs.contains(meta.id),
                    onToggleSelection: { model.toggleSelection(meta.id) },
                    onTap: {
                        // A `nil`/no-op guard preserves the familiar
                        // "clicking empty space does nothing" semantics —
                        // here reinterpreted as "clicking a row while isSelecting
                        // opens nothing" so the checkbox stays the only way
                        // to change selection state. Scoped to `rowContent`
                        // ONLY (inside `SessionRow`, not out here on the
                        // whole row) — a real-device check found that a
                        // `.onTapGesture` spanning the entire row (checkbox
                        // included) wins the gesture arena over the nested
                        // checkbox `Button` even with no competing
                        // `List(selection:)`, silently swallowing every
                        // checkbox tap. Disjoint hit areas (this gesture on
                        // the label/metadata, the Button on the checkbox)
                        // sidestep the arena entirely instead of trying to
                        // out-prioritize it.
                        guard !model.isSelecting else { return }
                        model.openSession(meta.id)
                    },
                    onDragStart: { model.beginSessionDrag(meta.id) }
                )
                .listRowBackground(
                    model.focusedSessionID == meta.id
                        ? AnyView(Rectangle().fill(.selection))
                        : AnyView(Color.clear)
                )
                .onAppear {
                    // Lazy hydration for the title: only an open tab's
                    // conversation loads via openSession — every other row
                    // needs its own load-on-appearance so its title can fall
                    // back to the first user instruction (deduped in the VM;
                    // harmless to call for an already-hydrated or currently-
                    // streaming row).
                    model.ensureConversationLoaded(meta.id)
                }
                .contextMenu {
                    // Suppressed entirely while isSelecting — right-clicking
                    // a row mid-selection should not offer the single-row
                    // actions.
                    if !model.isSelecting {
                        Button {
                            renameText = model.title(for: meta)
                            renamingID = meta.id
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(meta.id, forType: .string)
                        } label: {
                            Label("Copy UUID", systemImage: "doc.on.doc")
                        }
                        Button(role: .destructive) {
                            pendingDeleteID = meta.id
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                        .disabled(model.status(of: meta.id) == .streaming)
                    }
                }
            }
            .overlay {
                if model.isLoading {
                    ProgressView()
                } else if model.sessions.isEmpty {
                    Text("No managed sessions")
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            // While isSelecting the top header already carries Cancel/Select
            // All/delete — the bottom bar (Select…/New Session) steps aside
            // rather than doubling up on affordances during a bulk action.
            if !model.isSelecting {
                HStack(spacing: 8) {
                    selectButton
                    newSessionButton
                }
            }
        }
        .navigationTitle("Sessions")
        .confirmationDialog(
            "Delete this session?",
            isPresented: Binding(
                get: { pendingDeleteID != nil },
                set: { if !$0 { pendingDeleteID = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeleteID
        ) { id in
            Button("Delete", role: .destructive) {
                model.deleteSession(id)
                pendingDeleteID = nil
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteID = nil
            }
        } message: { _ in
            Text("This cannot be undone. A running session cannot be deleted — stop it first.")
        }
        .confirmationDialog(
            "Delete \(model.selectedIDs.count) sessions?",
            isPresented: $pendingBulkDelete,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                model.deleteSelected()
                pendingBulkDelete = false
            }
            Button("Cancel", role: .cancel) {
                pendingBulkDelete = false
            }
        } message: {
            Text("This cannot be undone. Sessions currently streaming are skipped.")
        }
        .alert(
            "Rename Session",
            isPresented: Binding(
                get: { renamingID != nil },
                set: { if !$0 { renamingID = nil } }
            ),
            presenting: renamingID
        ) { id in
            TextField("Name", text: $renameText)
            Button("Rename") {
                model.renameSession(id, to: renameText)
                renamingID = nil
            }
            Button("Cancel", role: .cancel) {
                renamingID = nil
            }
        } message: { _ in
            Text("Leave it blank to revert to the auto-generated title.")
        }
    }

    /// The selection-mode header row, shown above the list only while
    /// `model.isSelecting`: Cancel on the left, the running count in the
    /// middle, Select All/Deselect All + the bulk-delete trigger on the
    /// right.
    private var selectionHeader: some View {
        HStack(spacing: 12) {
            Button("Cancel") {
                model.endSelecting()
            }
            Spacer()
            Text("\(model.selectedIDs.count) selected")
                .foregroundStyle(.secondary)
            Spacer()
            Button(model.isAllSelected ? "Deselect All" : "Select All") {
                if model.isAllSelected {
                    model.deselectAll()
                } else {
                    model.selectAll()
                }
            }
            Button {
                pendingBulkDelete = true
            } label: {
                Image(systemName: "trash")
            }
            .disabled(model.selectedIDs.isEmpty)
            .help("Delete selected sessions")
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    /// Entry point into bulk-selection mode. A plain long-press-to-select
    /// gesture on the row was tried first and confirmed broken in a
    /// real-device check:
    /// `List(selection:)` on macOS consumes the row's mouseDown for its own
    /// native highlight before SwiftUI's `onLongPressGesture` timer can fire,
    /// leaving a row highlighted with neither the tab opened nor selection
    /// mode entered — an inconsistent, unrecoverable-looking state. This
    /// button is the documented fallback, chosen instead.
    private var selectButton: some View {
        Button {
            model.beginSelecting()
        } label: {
            Label("Select…", systemImage: "checklist")
        }
        .controlSize(.large)
        .buttonStyle(.bordered)
        .help("Select sessions to delete in bulk")
    }

    /// The new-session affordance, pinned at the bottom of the list column.
    /// Rendered prominent while the focused pane shows the "+" pane
    /// (`focusedSessionID == nil`) so the mode is visible at a glance.
    @ViewBuilder
    private var newSessionButton: some View {
        let button = Button {
            model.beginNewSession()
        } label: {
            Label("New Session", systemImage: "plus")
                .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
        .help("Start a new session — send from the composer on the right")
        Group {
            if model.focusedSessionID == nil {
                button.buttonStyle(.borderedProminent)
            } else {
                button.buttonStyle(.bordered)
            }
        }
        .padding(8)
    }
}

/// The detail half: tab strip + focused tab's conversation/composer. See the
/// pane overview on `SessionsSidebar`.
package struct SessionsDetail: View {
    private let model: SessionsViewModel
    private let conversation: ConversationViewModel
    /// The permissions VM — the focused tab's inline `ask_permission` card
    /// (`PermissionInlinePrompt`) reads its per-session queue slice and
    /// drives the Deny/Allow verdict through it.
    private let permissions: PermissionsViewModel
    /// The choices VM — the focused tab's inline `ask_choice` card
    /// (`ChoiceInlinePrompt`) reads its per-session queue slice and drives
    /// the option pick through it. Shown only while the session has no
    /// pending permission card (permission priority — see `inlinePrompts`).
    private let choices: ChoicesViewModel

    package init(
        model: SessionsViewModel,
        conversation: ConversationViewModel,
        permissions: PermissionsViewModel,
        choices: ChoicesViewModel
    ) {
        self.model = model
        self.conversation = conversation
        self.permissions = permissions
        self.choices = choices
    }

    package var body: some View {
        detail
            .background(keyboardShortcuts)
        // The streaming-close confirmation (user-specified behavior): a
        // mid-prompt tab only closes via the explicit "Stop and Close"
        // verdict; "Cancel" keeps it open and streaming.
        .alert(
            "Close this running session?",
            isPresented: Binding(
                get: { model.pendingCloseID != nil },
                set: { if !$0 { model.cancelCloseTab() } }
            ),
            presenting: model.pendingCloseID
        ) { _ in
            Button("Stop and Close", role: .destructive) {
                model.confirmStopAndCloseTab()
            }
            Button("Cancel", role: .cancel) {
                model.cancelCloseTab()
            }
        } message: { _ in
            Text("This session is currently sending a prompt. Closing the tab requires stopping the run first (the session itself is not deleted).")
        }
    }

    // MARK: - Keyboard shortcuts (hidden buttons, scoped to this pane)

    /// Cmd+W / Cmd+Shift+[ / Cmd+Shift+] as hidden buttons: view-level key
    /// equivalents are resolved before the menu bar's, so Cmd+W fires here
    /// first. Its action is `model.handleCmdW()` — per-pane tab groups
    /// edition: close the focused group's active tab (a group emptied by
    /// that close folds its pane away on its own — `closeTab`'s collapse
    /// rule); on a group showing its "+" mode, fall back to collapsing the
    /// pane itself (multi-pane only). The cycling shortcuts walk the focused
    /// group's own strip. Disabled exactly when both halves are no-ops: a
    /// sole root pane showing "+" (nothing to close, no split to undo).
    /// Living inside `SessionsDetail` keeps all three inert while the Spy
    /// pane is frontmost (the segmented switch removes this subtree from
    /// the hierarchy).
    private var keyboardShortcuts: some View {
        Group {
            Button("Close Tab") { model.handleCmdW() }
                .keyboardShortcut("w", modifiers: .command)
                .disabled(model.paneTree.leaves.count == 1 && model.focusedSessionID == nil)
            Button("Next Tab") { model.activateNextTab() }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Previous Tab") { model.activatePreviousTab() }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            // Ctrl+Tab / Ctrl+Shift+Tab cycle the focused group's *session*
            // tabs only (Chrome semantics — never lands on "+"). Known risk:
            // AppKit encodes Ctrl+Shift+Tab as backtab (\u{19}) during key-
            // equivalent matching, which may not match this declaration —
            // real-device verification item; fallback would be `.onKeyPress`.
            Button("Next Session Tab") { model.activateNextSessionTab() }
                .keyboardShortcut(.tab, modifiers: [.control])
            Button("Previous Session Tab") { model.activatePreviousSessionTab() }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
        }
        .hidden()
    }

    // MARK: - The pane tree

    /// The whole detail column is `model.paneTree`, rendered recursively by
    /// `PaneTreeView` — a single-leaf tree renders as `SessionPaneView`'s
    /// "focused tab's conversation + composer" layout; a `.split` tree
    /// renders an `HSplitView`/`VSplitView` of two more `PaneTreeView`s.
    ///
    /// The `GeometryReader` here is the ONLY place `availableSize` is
    /// measured: `PaneNode.canSplit(_:edge: availableSize:)` checks the
    /// hypothetical post-split tree's `requiredSize` against the whole
    /// pane-tree area, not any one leaf's own rect — so this size is
    /// threaded down through every `PaneTreeView`/`SessionPaneView`
    /// unchanged, never re-measured per leaf. It is also the one place
    /// `model.noteDetailAreaSize(_:)` is fed, caching it for the
    /// auto-placement rule's own `canSplit` check.
    private var detail: some View {
        GeometryReader { proxy in
            PaneTreeView(
                node: model.paneTree,
                model: model,
                conversation: conversation,
                permissions: permissions,
                choices: choices,
                availableSize: proxy.size
            )
            // The auto-placement rule-3 split fires from a buffer
            // observation (RootView's `.onChange`), not a gesture that
            // already carries a fresh `availableSize` — this caches the one
            // measurement this file already takes. `initial: true` is
            // required: without it the very first auto-split would see a
            // `nil` cache and silently fall back to rule 4's append-only.
            .onChange(of: proxy.size, initial: true) {
                model.noteDetailAreaSize(proxy.size)
            }
        }
    }
}

/// One tile of the pane tree — a VSCode-style **editor group**: its own tab
/// strip on top (the group's tabs + the fixed trailing "+"), then the active
/// tab's conversation + composer (or the "+" new-session setup card when
/// `group.active == nil`). The content branching logic (managed lookup via
/// `model.sessions.first(where:)`) is keyed on "which session" from this
/// pane's own group, not a global strip.
package struct SessionPaneView: View {
    let paneID: PaneID
    let group: TabGroup
    let model: SessionsViewModel
    let conversation: ConversationViewModel
    let permissions: PermissionsViewModel
    let choices: ChoicesViewModel
    /// The whole pane-tree area's size (see `SessionsDetail.detail`'s
    /// `GeometryReader`) — NOT this leaf's own rect. Forwarded verbatim to
    /// every `canSplit`/`splitDrop` call this pane makes; substituting this
    /// pane's own frame here would silently break the size guard.
    let availableSize: CGSize

    /// Which split edge zone the drag currently hovers, if any — drives the
    /// VSCode-style layout preview (`splitPreview`): the half of the pane
    /// the dropped session WOULD occupy lights up; nothing lights up over
    /// the center (append-to-group) zone. Purely visual; the invisible hit
    /// zones' *mount* signal is `model.draggingSessionID` (set the instant
    /// any tab/row drag begins).
    @State private var targetedEdge: DropEdge?
    @State private var tabBarTargeted = false

    package init(
        paneID: PaneID,
        group: TabGroup,
        model: SessionsViewModel,
        conversation: ConversationViewModel,
        permissions: PermissionsViewModel,
        choices: ChoicesViewModel,
        availableSize: CGSize
    ) {
        self.paneID = paneID
        self.group = group
        self.model = model
        self.conversation = conversation
        self.permissions = permissions
        self.choices = choices
        self.availableSize = availableSize
    }

    package var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            paneDropZoneContent
                // The zones overlay ONLY the conversation/setup area — the
                // strip above is its own drop target (`tabBar`'s "move here,
                // no split"), and the composer footer below (`paneComposerFooter`,
                // Divider + permissionPromptWarning + ComposerView) is
                // deliberately OUTSIDE this overlay: sitting under
                // `paneContent` in one VStack with the overlay draped over
                // the whole thing would let the bottom 25% drop zone /
                // center append target steal every click and drag from the
                // composer (including its height-resize handle) underneath.
                .overlay { dropZonesOverlay }
            paneComposerFooter
        }
        // Focus follows the click, VSCode-style: clicking ANYWHERE in a pane
        // (its conversation, its composer, not just its tab strip) makes it
        // the focused group — the group a sidebar row's click and the "New
        // Session" button target. Without this, only tab-strip clicks and
        // drops ever moved focus, so the first group silently stayed the
        // target for every sidebar open. `.simultaneousGesture` (not
        // `.onTapGesture`) so the content's own buttons/text fields/scrolls
        // keep receiving their clicks untouched.
        .simultaneousGesture(TapGesture().onEnded { model.focus(paneID) })
    }

    // MARK: - This pane's tab strip

    /// The group's own tab strip: its session tabs in opening order plus the
    /// fixed trailing "+" (this pane's new-session mode). Overflow scrolls
    /// horizontally. The whole strip is also a drop target — dropping a
    /// dragged tab/row here moves it INTO this group without splitting
    /// (`moveDrop`), the no-split complement to the two edge zones below.
    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(group.tabs, id: \.self) { id in
                    sessionTab(id)
                }
                newSessionTab
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
        .background(.bar)
        .background(Color.accentColor.opacity(tabBarTargeted ? 0.25 : 0))
        .onDrop(of: [.plainText], isTargeted: $tabBarTargeted) { _ in
            guard let dropped = model.draggingSessionID else { return false }
            let source = model.draggingSourcePane
            model.endSessionDrag()
            model.moveDrop(dropped, from: source, into: paneID)
            return true
        }
    }

    /// Whether this pane is the focused group — the tab colors are the ONLY
    /// focus indicator: the focused group's active tab fills with
    /// the OS accent color, a non-focused group's active tab with the
    /// standard "selected but unfocused" adaptive gray, and every inactive
    /// tab de-emphasizes to 75% opacity.
    private var isFocusedPane: Bool { model.focusedPaneID == paneID }

    /// The active tab's fill: the system accent (follows the user's OS
    /// accent setting) in the focused group; macOS's unemphasized-selection
    /// gray (light/dark adaptive) elsewhere.
    private var activeTabFill: Color {
        isFocusedPane
            ? Color.accentColor
            : Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
    }

    private func sessionTab(_ id: SessionID) -> some View {
        let isActive = group.active == id
        return HStack(spacing: 5) {
            tabStatusDot(model.status(of: id))
            Text(model.tabTitle(for: id))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 160, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            permissionBadge(count: model.pendingPermissionCount(for: id))
            choiceBadge(count: model.pendingChoiceCount(for: id))
            subagentBadge(for: id)
            Button {
                model.requestCloseTab(id, in: paneID)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(isActive && isFocusedPane ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
            }
            .buttonStyle(.plain)
            .help("Close tab (⌘W) — the session is not deleted")
        }
        .font(.callout)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isActive ? AnyShapeStyle(activeTabFill) : AnyShapeStyle(.clear))
        )
        // White on the accent fill (macOS's own accent-selection text
        // convention); ordinary primary elsewhere — de-emphasis of inactive
        // tabs comes from the whole-tab opacity below, not a dimmer
        // foreground style.
        .foregroundStyle(isActive && isFocusedPane ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .opacity(isActive ? 1 : 0.75)
        .contentShape(RoundedRectangle(cornerRadius: 6))
        // `.onTapGesture` was tried first and found to silently defeat the
        // drag source on a real device: a plain `.onTapGesture` is a
        // non-simultaneous (exclusive) gesture that claims the mouseDown→
        // mouseUp sequence outright, so the drag's own press-then-move-
        // past-threshold recognizer never got a turn to observe the drag —
        // the drop-zone overlay never appeared because no drag session ever
        // started. `.simultaneousGesture` registers the tap non-exclusively,
        // letting the drag recognizer see the same mouseDown; if the
        // pointer clears the drag threshold before mouseUp a native drag
        // begins, otherwise only this tap's `onEnded` fires — tap-to-
        // activate and drag-to-split now coexist instead of racing.
        .simultaneousGesture(TapGesture().onEnded { model.activateTab(id, in: paneID) })
        .help(model.tabTitle(for: id))
        // This strip's drag source — the sidebar's own drag source is
        // `SessionRow.rowContent` below. The
        // provider closure is SwiftUI's only drag-*started* hook, and
        // `beginSessionDrag` (see its doc comment for why the id travels
        // in-process, not via a custom pasteboard type) is what mounts every
        // pane's drop zones; `from: paneID` is what gives the drop its
        // VSCode move-the-tab semantics. The provider itself is a plain-text
        // copy of the id — AppKit needs a pasteboard item for the drag to
        // exist at all.
        .onDrag {
            model.beginSessionDrag(id, from: paneID)
            return NSItemProvider(object: id as NSString)
        }
    }

    /// The group's fixed trailing "+" tab — this pane's new-session mode
    /// (not closable; same active/inactive dress code as the session tabs).
    private var newSessionTab: some View {
        let isActive = group.active == nil
        return HStack(spacing: 5) {
            Image(systemName: "plus")
                .font(.system(size: 10, weight: .semibold))
            if isActive {
                Text("New Session")
                    .lineLimit(1)
            }
        }
        .font(.callout)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isActive ? AnyShapeStyle(activeTabFill) : AnyShapeStyle(.clear))
        )
        .foregroundStyle(isActive && isFocusedPane ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .opacity(isActive ? 1 : 0.75)
        .contentShape(RoundedRectangle(cornerRadius: 6))
        .onTapGesture { model.activateTab(nil, in: paneID) }
        .help("New Session")
    }

    @ViewBuilder
    private func tabStatusDot(_ status: RunStatus?) -> some View {
        if let status {
            Circle().fill(status.tintColor).frame(width: 6, height: 6)
        }
    }

    /// The pending-permission badge (tab + sidebar row): an orange lock with
    /// the waiting-request count. The badge is the conduit; answering happens
    /// in the tab's inline `PermissionInlinePrompt` card.
    @ViewBuilder
    private func permissionBadge(count: Int) -> some View {
        if count > 0 {
            CountBadge(
                count: count,
                color: .orange,
                systemImage: "lock.fill",
                help: "\(count) permission request(s) waiting for confirmation"
            )
        }
    }

    /// The pending-choice badge (tab + sidebar row): a blue question bubble
    /// with the waiting-question count — visually distinct from the orange
    /// permission lock so the two kinds of blockage read apart at a glance.
    @ViewBuilder
    private func choiceBadge(count: Int) -> some View {
        if count > 0 {
            CountBadge(
                count: count,
                color: .blue,
                systemImage: "questionmark.bubble.fill",
                help: "\(count) question(s) awaiting an answer"
            )
        }
    }

    /// The "subagent N" badge — a PARENT session tab's own count of detected
    /// subagents (`SubagentsState.bySession[id]`, observable read). A
    /// subagent tab itself never has one (its own `bySession[agentID]` slot
    /// is always empty — subagent-of-subagent grandchildren flatten under
    /// the TOP parent's own `subagents/` directory). Tapping with exactly
    /// one detected subagent opens it directly; with more than one, a menu
    /// disambiguates by title (`description`/`agentType`) — `openSubagentTab`
    /// itself only ever opens ONE at a time, so `n > 1` needs a picker of
    /// some kind for the badge to stay usable as a manual verification
    /// entry point.
    @ViewBuilder
    private func subagentBadge(for id: SessionID) -> some View {
        let metas = model.subagents(for: id)
        if !metas.isEmpty {
            Menu {
                ForEach(metas) { meta in
                    Button(meta.description.isEmpty ? meta.agentType : meta.description) {
                        model.openSubagentTab(meta, into: paneID)
                    }
                }
            } label: {
                CountBadge(
                    count: metas.count,
                    color: .purple,
                    systemImage: "cpu",
                    help: "\(metas.count) subagent(s) — click to open"
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    // MARK: - Drop zones

    /// The drop-target overlay — **always mounted** on every pane's content
    /// area, deliberately NOT conditionally built on
    /// `model.draggingSessionID`. Mounting the zones only once a drag was
    /// already in flight was tried first and failed on a real device with a
    /// telltale parity: a zone view that first appears mid-drag doesn't
    /// reliably join the already-running drag session's destination
    /// resolution, so the drag that MOUNTED the zones dropped dead while
    /// the next drag (zones still mounted from last time) landed — every
    /// other drop failing. Keeping the zones in the hierarchy permanently
    /// removes that race entirely.
    ///
    /// What IS gated on the drag is `allowsHitTesting`: the zones'
    /// `contentShape(Rectangle())` makes the whole overlay hit-testable,
    /// and left permanently on it swallowed every click/scroll/drag meant
    /// for the conversation underneath — the pane was unusable outside a
    /// drag. Toggling hit testing is safe where conditional mounting was
    /// not: the zone views (and their `.onDrop` registrations) never leave
    /// the hierarchy, and `beginSessionDrag` fires in the `.onDrag`
    /// provider — the drag session's start — so the flag is already true
    /// by the time the cursor can reach any zone. `dragEndMonitor` clears
    /// it even when a drag ends on nothing, so a cancelled drag can't
    /// leave the pane blocked. While no gazzo drag is in flight the zones
    /// are hit-test-dead, so a foreign app's text drag can't even target
    /// them; every `perform` additionally refuses drops with
    /// `draggingSessionID == nil`.
    ///
    /// VSCode-style: the hit zones themselves are **invisible** — a cross
    /// of four 25% edge bands (top/bottom full-width, left/right on the
    /// middle band) around a center region. What the user sees is the
    /// `splitPreview` underneath: hovering an edge zone lights up the HALF
    /// of the pane the dropped session would occupy after the split (e.g.
    /// only the right half when splitting right); hovering the center —
    /// append to this group as a tab, no split — shows **no overlay at all** (the
    /// user-specified rule). An edge whose split the guard refuses (cap or
    /// size) degrades to another append target rather than a dead zone, so
    /// a drop near an edge never silently vanishes when the pane can't
    /// split that way.
    private var dropZonesOverlay: some View {
        GeometryReader { proxy in
            ZStack {
                splitPreview(in: proxy.size)
                VStack(spacing: 0) {
                    dropZone(edge: .top)
                        .frame(height: proxy.size.height * 0.25)
                    HStack(spacing: 0) {
                        dropZone(edge: .left)
                            .frame(width: proxy.size.width * 0.25)
                        appendDropTarget
                        dropZone(edge: .right)
                            .frame(width: proxy.size.width * 0.25)
                    }
                    dropZone(edge: .bottom)
                        .frame(height: proxy.size.height * 0.25)
                }
            }
        }
        .allowsHitTesting(model.draggingSessionID != nil)
    }

    /// The post-split layout preview (VSCode's drop shading): the half of
    /// this pane the dragged session would occupy if dropped on
    /// `targetedEdge` right now. Behind the hit zones in the ZStack and
    /// never hit-testable — feedback only. Gated on a gazzo drag actually
    /// being in flight: the always-mounted zones can be hover-targeted by a
    /// foreign app's text drag too, which must not flash a split preview it
    /// could never perform.
    @ViewBuilder
    private func splitPreview(in size: CGSize) -> some View {
        if let edge = targetedEdge, model.draggingSessionID != nil {
            Rectangle()
                .fill(Color.accentColor.opacity(0.20))
                .overlay(
                    Rectangle()
                        .strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 1.5)
                )
                .frame(
                    width: edge.axis == .horizontal ? size.width / 2 : size.width,
                    height: edge.axis == .vertical ? size.height / 2 : size.height
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment(for: edge))
                .allowsHitTesting(false)
        }
    }

    private func alignment(for edge: DropEdge) -> Alignment {
        switch edge {
        case .top: .top
        case .bottom: .bottom
        case .left: .leading
        case .right: .trailing
        }
    }

    /// One edge's invisible hit zone: a `splitDrop` target whose hover
    /// drives `splitPreview` via `targetedEdge`. When the split guard
    /// refuses this edge (pane cap / window too small) the zone degrades to
    /// an `appendDropTarget` instead — same footprint, no preview, drop
    /// still lands.
    ///
    /// `.onDrop(of: [.plainText])` (not `.dropDestination(for:)`)
    /// throughout: the drop only has to *arrive* — the payload is read
    /// synchronously from `model.draggingSessionID`/`draggingSourcePane`
    /// inside `perform`, never decoded from the providers, so no custom
    /// pasteboard type (unregistrable in this bundle-less executable — see
    /// `beginSessionDrag`) and no async `NSItemProvider` load sits on the
    /// critical path. Plain text is what the `.onDrag` sources actually put
    /// on the drag pasteboard; a foreign app's text drag can hover these
    /// always-mounted zones but its drop dies on the
    /// `draggingSessionID == nil` guard in `perform`.
    @ViewBuilder
    private func dropZone(edge: DropEdge) -> some View {
        if model.paneTree.canSplit(paneID, edge: edge, availableSize: availableSize) {
            Color.clear
                .contentShape(Rectangle())
                .onDrop(of: [.plainText], isTargeted: targetedBinding(for: edge)) { _ in
                    guard let dropped = model.draggingSessionID else { return false }
                    let source = model.draggingSourcePane
                    model.endSessionDrag()
                    return model.splitDrop(
                        dropped, from: source,
                        onto: paneID, edge: edge, availableSize: availableSize
                    )
                }
        } else {
            appendDropTarget
        }
    }

    /// The append target (the center zone, and any guard-blocked edge):
    /// open `dropped` as a tab of THIS group, no split — the same
    /// `moveDrop` the tab strip's own drop target runs, offered on the
    /// content area too because the strip is a thin, easy-to-miss target.
    /// Deliberately NO `isTargeted`/preview: appending shows no overlay
    /// (the user-specified rule — only a split previews its layout).
    private var appendDropTarget: some View {
        Color.clear
            .contentShape(Rectangle())
            .onDrop(of: [.plainText], isTargeted: nil) { _ in
                guard let dropped = model.draggingSessionID else { return false }
                let source = model.draggingSourcePane
                model.endSessionDrag()
                model.moveDrop(dropped, from: source, into: paneID)
                return true
            }
    }

    /// A per-edge lens onto `targetedEdge`, shaped for `.onDrop`'s
    /// `Binding<Bool>` — set-true claims the preview for this edge; the
    /// set-false only clears it if this edge still owns it (the old zone's
    /// exit can arrive AFTER the new zone's enter when the cursor slides
    /// between bands — an unconditional clear would flicker the preview
    /// off).
    private func targetedBinding(for edge: DropEdge) -> Binding<Bool> {
        Binding(
            get: { targetedEdge == edge },
            set: { isTargeted in
                if isTargeted {
                    targetedEdge = edge
                } else if targetedEdge == edge {
                    targetedEdge = nil
                }
            }
        )
    }

    /// The drop-zone-covered half of the pane: the conversation (or the "+"
    /// pane's setup card) — never the composer (see `paneComposerFooter`
    /// just below, and the `body` comment on why it must stay outside
    /// `dropZonesOverlay`). Kept separate so the overlay's `.overlay` can be
    /// scoped to just this half.
    @ViewBuilder
    private var paneDropZoneContent: some View {
        if let id = group.active {
            if let subagentMeta = model.subagentMeta(for: id) {
                // Read-only — no fork affordance (sidechain is out of
                // gazzo's rewind scope), no inline prompts (ask_
                // permission/ask_choice always key on the PARENT session's
                // id, so nothing ever targets a subagent tab).
                VStack(spacing: 0) {
                    subagentHeader(subagentMeta, status: model.status(of: id))
                    Divider()
                    ConversationView(model: conversation, sessionID: id, keymapSource: { model.keymap })
                }
            } else if model.sessions.first(where: { $0.id == id }) != nil {
                // Edit & Fork is offered only while the session is not
                // mid-stream: forking replays the source's jsonl, which a
                // live run is still writing (body re-evaluates on status
                // change, so the affordance reappears when the run ends).
                // `onForkTurn` closes over THIS pane's `paneID`, so the
                // fork's new session lands in (and focuses) the pane that
                // sent it, not necessarily whichever pane is focused.
                VStack(spacing: 0) {
                    ConversationView(
                        model: conversation,
                        sessionID: id,
                        keymapSource: { model.keymap },
                        onForkTurn: model.status(of: id) == .streaming ? nil : { turn, text in
                            model.rewindSession(sourceID: id, turnID: turn.id, instruction: text, pane: paneID)
                        }
                    )
                    inlinePrompts(for: id)
                }
            } else {
                // A freshly started session's pane, before the saga persisted
                // its SessionMeta record: the optimistic turns + live stream
                // already render; the resume composer appears once the record
                // lands in SessionsState (moments later). No composer here —
                // the session is streaming its very first prompt anyway. The
                // inline prompt cards *are* mounted: the child can ask
                // before the record lands (requests key on the minted id).
                VStack(spacing: 0) {
                    ConversationView(model: conversation, sessionID: id)
                    inlinePrompts(for: id)
                }
            }
        } else {
            // The "+" pane: the launch-options setup card where the
            // conversation will be, with this pane's OWN start composer
            // beneath it (`paneComposerFooter` — `startComposer(for:)` gives
            // every "+" pane its own independent draft; the pre-pane-tree
            // world shared one instance across the whole app) — same
            // structure as an open session, so the composer stays in the
            // same place when the pane's content switches.
            NewSessionSetupView(model: model.startComposer(for: paneID))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// The composer footer — Divider + `permissionPromptWarning` + the
    /// active `ComposerView` — deliberately kept OUTSIDE `dropZonesOverlay`
    /// (see `body`): mounted whenever this pane has a live composer, i.e. an
    /// active session whose `SessionMeta` has landed, or the "+" pane. The
    /// freshly-started-session branch (`SessionMeta` not landed yet) has no
    /// composer, matching `paneDropZoneContent`'s no-composer branch there.
    @ViewBuilder
    private var paneComposerFooter: some View {
        if let id = group.active, model.isSubagentTab(id) {
            // No composer — a subagent has no resume; its conversation ends
            // where its own transcript ends.
        } else if let id = group.active, let meta = model.sessions.first(where: { $0.id == id }) {
            Divider()
            permissionPromptWarning
            // Stop rides in the composer itself: while streaming the
            // paperplane's slot shows a Stop button (`onStop` non-nil
            // only while the run is actually stoppable) — no detail-
            // toolbar item, keeping the window's top-right gear-only.
            ComposerView(
                model: model.composer(for: meta),
                isBusy: model.status(of: id) == .streaming,
                stats: conversation.stats(for: id),
                onStop: model.canStop(id) ? { model.stopSession(id) } : nil
            )
        } else if group.active == nil {
            Divider()
            permissionPromptWarning
            ComposerView(model: model.startComposer(for: paneID))
        }
    }

    /// This pane's inline prompt card: the session's oldest unanswered
    /// `ask_permission` request — or, only when the session has none, its
    /// oldest `ask_choice` question — **pinned between the transcript and
    /// the composer** (not inserted into the transcript's scroll content — a
    /// blocked child's prompt must never scroll out of view).
    ///
    /// **One card at a time, permission first.** Both kinds block their
    /// asking child equally, but a pending permission is also stalling
    /// Claude Code's entire tool pipeline for that run, and its fail-closed
    /// keyboard model (initial focus on Deny) must never share Enter with a
    /// second focus-grabbing card — so the choice card waits for the
    /// session's permission queue to drain.
    ///
    /// `.id(request.id)` gives each request its own view identity, so
    /// answering — which advances `current(in:)` to the next queued request
    /// — resets the card's collapse state and focus (back on Deny for
    /// permissions; back on the first option for choices).
    @ViewBuilder
    private func inlinePrompts(for id: SessionID) -> some View {
        if let request = permissions.current(in: id) {
            Divider()
            PermissionInlinePrompt(
                model: permissions,
                request: request,
                queuedCount: permissions.queuedCount(in: id)
            )
            .id(request.id)
        } else if let question = choices.current(in: id) {
            Divider()
            ChoiceInlinePrompt(
                model: choices,
                request: question,
                queuedCount: choices.queuedCount(in: id)
            )
            .id(question.id)
        }
    }

    /// A subagent tab's read-only header: agentType + description +
    /// spawnDepth, plus the same status icon/tint
    /// `ConversationView`'s own footer uses elsewhere in this app
    /// (`RunStatusStyle`) — `status` is already `model.status(of:)`'s mapped
    /// `SubagentRunStatus` (`.running` → `.streaming`, `.done` → `.done(nil)`).
    @ViewBuilder
    private func subagentHeader(_ meta: SubagentMeta, status: RunStatus?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "cpu")
                .foregroundStyle(.purple)
            Text(meta.agentType)
                .font(.headline)
            if !meta.description.isEmpty {
                Text(meta.description)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text("spawn depth \(meta.spawnDepth)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            if let status {
                Image(systemName: status.symbolName)
                    .foregroundStyle(status.tintColor)
                Text(status == .streaming ? "Running" : "Done")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    /// The persistent "GUI permission prompts are unavailable" strip, shown
    /// above the composer in both modes whenever App's boot-time GazzoMCP
    /// resolution failed (`PermissionsState.promptToolUnavailableHint`) —
    /// sessions still start, but `ask_permission` cannot reach the dialog
    /// (the CLI auto-denies), and that must never be silent. Deliberately not
    /// dismissible: the condition only clears by building the server and
    /// relaunching, unlike the transient global error banner.
    @ViewBuilder
    private var permissionPromptWarning: some View {
        if let warning = model.permissionPromptWarning {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "lock.slash")
                    .foregroundStyle(.orange)
                Text(warning)
                    .textSelection(.enabled)
                Spacer(minLength: 0)
            }
            .font(.caption)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.orange.opacity(0.12))
        }
    }
}

/// A small recursive view over `PaneNode`: a `.leaf` renders one
/// `SessionPaneView` at the fixed 320×200 floor; a `.split` renders an
/// `HSplitView` (`.horizontal` — side-by-side) or `VSplitView` (`.vertical` —
/// stacked) of two more `PaneTreeView`s. `model` is passed as a plain
/// reference (an `@Observable` class doesn't need `@Bindable` here — nothing
/// below needs a `Binding` INTO it, matching how `SessionsSidebar`/
/// `SessionsDetail` already hold `model` as a plain `let`).
///
/// Drag-and-drop drop-zone chrome lives on `SessionPaneView` itself — this
/// view's own job is tree rendering + threading `availableSize` (the whole
/// pane-tree area, measured once by `SessionsDetail.detail`'s
/// `GeometryReader`) down to every leaf, since `PaneNode.canSplit`'s size
/// check is against that whole area, never one leaf's own rect. No
/// divider-position persistence, no pane-count-limit indicator — still out
/// of scope.
package struct PaneTreeView: View {
    let node: PaneNode
    let model: SessionsViewModel
    let conversation: ConversationViewModel
    let permissions: PermissionsViewModel
    let choices: ChoicesViewModel
    let availableSize: CGSize

    package init(
        node: PaneNode,
        model: SessionsViewModel,
        conversation: ConversationViewModel,
        permissions: PermissionsViewModel,
        choices: ChoicesViewModel,
        availableSize: CGSize
    ) {
        self.node = node
        self.model = model
        self.conversation = conversation
        self.permissions = permissions
        self.choices = choices
        self.availableSize = availableSize
    }

    package var body: some View {
        switch node {
        case .leaf(let paneID, let group):
            SessionPaneView(
                paneID: paneID, group: group,
                model: model, conversation: conversation,
                permissions: permissions, choices: choices,
                availableSize: availableSize
            )
            // No focused-pane border: which group is focused now reads from
            // the tab colors alone (`SessionPaneView.activeTabFill` — the
            // focused group's active tab is accent-filled, others gray).
            .frame(minWidth: 320, minHeight: 200)
        case .split(let axis, let a, let b):
            if axis == .horizontal {
                HSplitView {
                    PaneTreeView(node: a, model: model, conversation: conversation, permissions: permissions, choices: choices, availableSize: availableSize)
                    PaneTreeView(node: b, model: model, conversation: conversation, permissions: permissions, choices: choices, availableSize: availableSize)
                }
            } else {
                VSplitView {
                    PaneTreeView(node: a, model: model, conversation: conversation, permissions: permissions, choices: choices, availableSize: availableSize)
                    PaneTreeView(node: b, model: model, conversation: conversation, permissions: permissions, choices: choices, availableSize: availableSize)
                }
            }
        }
    }
}

// MARK: - Rows

private struct SessionRow: View {
    /// `SessionMeta.name ?? first user instruction ?? id` — computed by
    /// `SessionsViewModel.title(for:)` from `ConversationState` (the frozen
    /// `SessionMeta` schema carries no title field).
    let title: String
    let meta: SessionMeta
    /// `meta.model` resolved to a catalog display name (`SessionsViewModel
    /// .modelDisplayName(for:)`) — `nil` for a pre-model-tracking record
    /// (back-compat: the row falls back to `📁 path` alone, no `@`).
    let modelDisplayName: String?
    let status: RunStatus?
    /// Pending `ask_permission` requests waiting on this session — rendered
    /// as an orange lock badge so a permission request for a session that is
    /// not frontmost (or not even open as a tab) is visible from the sidebar.
    let pendingPermissionCount: Int
    /// Pending `ask_choice` questions waiting on this session — rendered as
    /// a blue question-bubble badge, same visibility rationale.
    let pendingChoiceCount: Int
    /// Whether the sidebar is in checkbox-selection mode — when true, a
    /// leading checkbox button replaces the row's usual leading edge.
    var isSelecting: Bool = false
    var isSelected: Bool = false
    var onToggleSelection: () -> Void = {}
    /// Open-as-tab, wired to `rowContent` ONLY — see the call site's doc
    /// comment (`SessionsSidebar.body`) for why this must stay off the
    /// checkbox's own hit area rather than spanning the whole row.
    var onTap: () -> Void = {}
    /// Fired from `.onDrag`'s provider closure the instant a drag session
    /// actually begins on this row — the sidebar's half of the drag-start
    /// signal (`SessionsViewModel.beginSessionDrag`); the tab strip wires its
    /// own directly.
    var onDragStart: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            if isSelecting {
                let isStreaming = status == .streaming
                Button(action: onToggleSelection) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 16))
                        .foregroundStyle(isStreaming ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.secondary))
                        // A bare SF Symbol's natural hit area is a few points
                        // across — a real-device check found taps landing a
                        // few points off it never registered even though the
                        // glyph was visibly under the cursor. Expanding the
                        // tappable frame (with a matching `.contentShape` so
                        // the whole frame — not just the glyph's opaque
                        // pixels — counts as "on the button") fixes that
                        // without changing how the row looks.
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isStreaming)
                .opacity(isStreaming ? 0.5 : 1)
            }
            rowContent
        }
        .padding(.vertical, 2)
    }

    private var rowContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(title)
                    .lineLimit(1)
                Spacer()
                permissionBadge
                choiceBadge
                statusBadge
            }
            HStack(spacing: 6) {
                if let modelDisplayName {
                    Text(modelDisplayName)
                    Text("@")
                        .foregroundStyle(.tertiary)
                }
                Label(meta.cwd, systemImage: "folder")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
        }
        .contentShape(Rectangle())
        // See `SessionsDetail.sessionTab`'s doc comment on the identical
        // swap: a plain `.onTapGesture` here silently starved the drag source
        // of the mouseDown it needs to detect a drag (confirmed on a real
        // device — the drop-zone overlay never appeared because no drag
        // session ever began). `.simultaneousGesture` lets both recognizers
        // watch the same press instead of the tap claiming it exclusively.
        .simultaneousGesture(TapGesture().onEnded(onTap))
        // The sidebar drag source — no source pane
        // (`beginSessionDrag(_:from: nil)` at the call site), so a drop
        // OPENS a new view of the session instead of moving a tab
        // (`splitDrop`/`moveDrop`'s copy flavor). Same shape as a tab
        // strip's `.onDrag`: the closure signals drag-start, the provider is
        // a plain-text formality.
        .onDrag {
            onDragStart()
            return NSItemProvider(object: meta.id as NSString)
        }
    }

    @ViewBuilder
    private var permissionBadge: some View {
        if pendingPermissionCount > 0 {
            CountBadge(
                count: pendingPermissionCount,
                color: .orange,
                systemImage: "lock.fill",
                help: "\(pendingPermissionCount) permission request(s) waiting for confirmation"
            )
        }
    }

    @ViewBuilder
    private var choiceBadge: some View {
        if pendingChoiceCount > 0 {
            CountBadge(
                count: pendingChoiceCount,
                color: .blue,
                systemImage: "questionmark.bubble.fill",
                help: "\(pendingChoiceCount) question(s) awaiting an answer"
            )
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        if let status {
            switch status {
            case .streaming, .done, .stopped:
                Image(systemName: status.symbolName)
                    .foregroundStyle(status.tintColor)
            case .failed(let reason):
                // The row stays compact — the full reason renders in the
                // conversation's status footer; here it is a hover tooltip.
                Image(systemName: status.symbolName)
                    .foregroundStyle(status.tintColor)
                    .help(reason ?? "Failed")
            }
        }
    }
}
