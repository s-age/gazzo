import SwiftUI
import Contract

/// Root window content: the global error banner (hidden while there is no
/// message) above **one** NavigationSplitView shared by both panes. The Spy
/// ↔ Sessions switch lives at the top of the *sidebar* as a segmented
/// picker; the window-top strip is reserved for the cross-catalog session
/// search. The sidebar shows the selected pane's list (Spy: native catalog /
/// Sessions: managed list + the pinned "New Session" button); the detail
/// column shows its counterpart (Spy: preview / Sessions: tab strip +
/// conversation + composer).
///
/// Window-level receptacles mounted here:
/// - The **fallback** sheets for *unattributed* `ask_permission` /
///   `ask_choice` requests (a child spawned outside gazzo's session flow has
///   no session tab, so its prompt must surface no matter which pane is
///   frontmost). Session-attributed requests inline into their session tab
///   instead (`PermissionInlinePrompt` / `ChoiceInlinePrompt` inside
///   `SessionsDetail`).
/// - The Sessions conduits (`openTabsForPendingPrompts`, the orphan-tab
///   sweep, and subagent auto-placement): the segmented switch unmounts the
///   hidden pane's views entirely, so these `.onChange` observers must live
///   here rather than on `SessionsView` — a permission request (or a newly
///   detected subagent) arriving while Spy is frontmost must still open its
///   background tab.
package struct RootView: View {
    /// The sidebar's pane switch — Sessions is the launch default.
    private enum Pane: Hashable {
        case spy
        case sessions
        case artifact
    }

    private let sessions: SessionsViewModel
    private let spy: SpyViewModel
    private let conversation: ConversationViewModel
    private let error: GlobalErrorViewModel
    private let permissions: PermissionsViewModel
    private let choices: ChoicesViewModel
    private let search: CatalogSearchViewModel
    private let artifact: ArtifactViewModel
    private let timeTravel: TimeTravelViewModel
    @State private var pane: Pane = .sessions

    package init(
        sessions: SessionsViewModel,
        spy: SpyViewModel,
        conversation: ConversationViewModel,
        error: GlobalErrorViewModel,
        permissions: PermissionsViewModel,
        choices: ChoicesViewModel,
        search: CatalogSearchViewModel,
        artifact: ArtifactViewModel,
        timeTravel: TimeTravelViewModel
    ) {
        self.sessions = sessions
        self.spy = spy
        self.conversation = conversation
        self.error = error
        self.permissions = permissions
        self.choices = choices
        self.search = search
        self.artifact = artifact
        self.timeTravel = timeTravel
    }

    package var body: some View {
        VStack(spacing: 0) {
            GlobalErrorBanner(model: error)
            NavigationSplitView {
                Group {
                    if search.isSearchActive {
                        // The unified results replace the whole sidebar
                        // (switcher included) while a search is active; Esc
                        // in the field restores the pane lists.
                        CatalogSearchResultsList(model: search) { open($0) }
                    } else {
                        VStack(spacing: 0) {
                            paneSwitcher
                            Divider()
                            switch pane {
                            case .spy:
                                SpySidebar(model: spy)
                            case .sessions:
                                SessionsSidebar(model: sessions)
                            case .artifact:
                                ArtifactSidebar(model: artifact)
                            }
                        }
                    }
                }
                .navigationSplitViewColumnWidth(min: 260, ideal: 340)
                // The in-flight overlay: while a search sweeps the history
                // root, the sidebar dims under a spinner and stops taking
                // clicks (a row activated against a list the results are
                // about to replace would act on stale rows). The search
                // field itself stays outside the sidebar — Esc keeps
                // working. `isSearching` is cleared by the pipe's final
                // effect AND the executor's catch, so the overlay cannot be
                // stranded by a failed search.
                .overlay {
                    if search.isSearching {
                        ZStack {
                            Rectangle()
                                .fill(.ultraThinMaterial)
                            ProgressView()
                                .controlSize(.large)
                        }
                        .contentShape(Rectangle())
                    }
                }
            } detail: {
                Group {
                    switch pane {
                    case .spy:
                        SpyDetail(model: spy)
                    case .sessions:
                        SessionsDetail(
                            model: sessions, conversation: conversation,
                            permissions: permissions, choices: choices
                        )
                    case .artifact:
                        ArtifactDetail(model: artifact)
                    }
                }
                // The search field lives in the window toolbar's `.principal`
                // slot, centered; the gear is the strip's only other
                // occupant (Import lives in the spy rows' context menu, Stop
                // in the composer's send slot). The default "gazzo" window
                // title is removed: the field occupies that slot instead.
                .toolbar(removing: .title)
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        searchField
                    }
                    // The settings gear — opens the standard Settings scene
                    // (same window ⌘, opens; a normal window, never pinned
                    // frontmost). `SettingsLink` is the sanctioned opener, so
                    // no VM/dispatch is involved.
                    ToolbarItem(placement: .primaryAction) {
                        SettingsLink {
                            Image(systemName: "gearshape")
                        }
                        .help("Settings (⌘,)")
                    }
                }
            }
        }
        .frame(minWidth: 720, minHeight: 440)
        // Sessions conduits — always mounted (see the header comment): a
        // pending `ask_permission` request or `ask_choice` question for a
        // session with no open tab opens one in the background (badge
        // conduit — never steals focus, never switches the pane), and a
        // session vanishing from the managed list closes its orphaned tab.
        .onChange(of: sessions.pendingPromptSessionIDs) {
            sessions.openTabsForPendingPrompts()
        }
        .onChange(of: sessions.managedSessionIDs) {
            sessions.closeTabsForVanishedSessions()
        }
        // The subagent auto-placement conduit — belongs here, not on
        // SessionsView, for the exact same reason as the two above:
        // a parent session streaming in the background while Spy is
        // frontmost must still get its child tab auto-placed.
        .onChange(of: sessions.subagentIDs) {
            sessions.autoPlaceSubagents()
        }
        // The import conduit: importing is a fire-and-forget dispatch from
        // the Spy row's context menu, so there is no return value to open the
        // resulting session with — instead this watches `SpyViewModel`'s
        // settle marker (same idiom as `pendingSelectID`), and once the
        // imported id lands in `SessionsState` switches to the Sessions pane
        // and opens it as a tab, mirroring `open(_:)`'s managed-hit branch.
        .onChange(of: spy.importedSessionID) {
            guard let id = spy.importedSessionID else { return }
            pane = .sessions
            sessions.openSession(id)
            spy.importDidSettle()
        }
        // The Artifact tile's "Open Originating Session" conduit — the same
        // one-shot settle-marker shape as the import conduit above (Presentation
        // cannot reach another pane's view model directly; RootView holds both).
        .onChange(of: artifact.pendingOpenSessionID) {
            guard let id = artifact.pendingOpenSessionID else { return }
            pane = .sessions
            sessions.openSession(id)
            artifact.openOriginSessionDidSettle()
        }
        // The inline turn image's "Show in Artifact Pane" conduit — the
        // reverse relay of the one above, same one-shot settle-marker
        // shape: selecting first, then switching, lets the
        // pane's first-appearance scan land under an already-set selection.
        .onChange(of: conversation.pendingRevealArtifactID) {
            guard let id = conversation.pendingRevealArtifactID else { return }
            artifact.select(id)
            pane = .artifact
            conversation.revealArtifactDidSettle()
        }
        .onAppear {
            sessions.openTabsForPendingPrompts()
            sessions.closeTabsForVanishedSessions()
            sessions.autoPlaceSubagents()
        }
        // Freeze the live app while a past snapshot is reflected into the
        // buffer (DEBUG time-travel, driven from the Kernel Monitor): the
        // content goes inert, and the banner — added *after* `.disabled`, so
        // it stays live — is the only way back to the present. Note only
        // *buffer-backed* state rewinds under it: the pane tree / tab strip
        // are view-model state (UI-local by the arch rule) and deliberately
        // stay at the present.
        .disabled(timeTravel.isPreviewing)
        .overlay(alignment: .top) {
            if timeTravel.isPreviewing {
                TimeTravelBanner(tag: timeTravel.previewTag, onReturn: { timeTravel.exit() })
            }
        }
        .animation(.default, value: timeTravel.isPreviewing)
        // The fallback permission sheet: item-driven off the VM's
        // `unattributedCurrent` (the oldest unanswered request with no
        // session attribution — session-attributed ones inline into their
        // tab). The setter is a no-op — the only ways a request leaves the
        // sheet are the verdict buttons (interactive dismissal is disabled
        // inside), so `unattributedCurrent` draining to nil is what actually
        // dismisses; answering just swaps the item to the next one.
        .sheet(item: Binding(get: { permissions.unattributedCurrent }, set: { _ in })) { request in
            PermissionRequestSheet(model: permissions, request: request)
        }
        // The fallback choice sheet — same receptacle policy for unattributed
        // `ask_choice` questions, gated on the permission sheet being idle
        // (one window-level sheet slot; a pending permission is stalling
        // Claude Code's whole tool pipeline, so it keeps priority — the
        // choice sheet surfaces the moment the permission queue drains).
        .sheet(item: Binding(
            get: { permissions.unattributedCurrent == nil ? choices.unattributedCurrent : nil },
            set: { _ in }
        )) { request in
            ChoiceRequestSheet(model: choices, request: request)
        }
    }

    /// The cross-catalog search field — a toolbar-resident field in the
    /// window title bar. Enter searches (managed names + jsonl content +
    /// native content, whole-root); Esc — or the × button that appears at
    /// the field's right edge while results are showing (the discoverable
    /// way out; Esc is invisible) — clears back to the pane lists. The
    /// results render in the sidebar (`CatalogSearchResultsList`).
    ///
    /// **One capsule only.** The `.principal` toolbar chrome already wraps
    /// this HStack in the OS-standard rounded capsule; a self-drawn
    /// `RoundedRectangle` background + inflating padding would stack a
    /// second, smaller capsule inside it, leaving a visible gap band
    /// top/bottom. Only a small symmetric horizontal padding remains,
    /// keeping the magnifier and × off the capsule edge without
    /// introducing a second layer (no background, no clipShape, no
    /// vertical inset).
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(
                "Search sessions — name and conversation content",
                text: Binding(get: { search.searchText }, set: { search.searchText = $0 })
            )
            .textFieldStyle(.plain)
            .onSubmit { search.runSearch() }
            .onKeyPress(.escape) {
                search.clearSearch()
                return .handled
            }
            if search.isSearchActive {
                Button {
                    search.clearSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Close search results (Esc)")
            }
        }
        .padding(.horizontal, 6)
        // Toolbar items size to fit — without bounds the field would
        // collapse to its placeholder; the range keeps it usable on a
        // narrow window and generous on a wide one.
        .frame(minWidth: 240, idealWidth: 420, maxWidth: 560)
    }

    /// Route one search hit to its home: a managed session opens as (or
    /// focuses) a Sessions tab; a native one lands in the Spy preview. The
    /// pane switches so the outcome is visible; the results list stays up
    /// for opening several hits in a row (Esc dismisses it).
    private func open(_ hit: CatalogSearchHit) {
        switch hit.source {
        case .managed:
            pane = .sessions
            sessions.openSession(hit.id)
        case .native:
            pane = .spy
            spy.select(hit.id)
        }
    }

    /// The Spy ↔ Sessions segmented switch at the top of the sidebar — the
    /// relocated tab bar. Switching only swaps which pane the two columns
    /// render; both view models stay alive, so no pane loses state by being
    /// hidden.
    private var paneSwitcher: some View {
        Picker("View", selection: $pane) {
            Label("Spy", systemImage: "eye").tag(Pane.spy)
            Label("Sessions", systemImage: "list.bullet.rectangle").tag(Pane.sessions)
            Label("Artifact", systemImage: "photo.stack").tag(Pane.artifact)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(8)
    }
}
