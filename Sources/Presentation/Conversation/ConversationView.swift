import SwiftUI
import Contract

/// The live turn list for one session: renders `ConversationState.turns[id]`
/// (appended line-by-line by the stream loop) with a status footer. Opens at
/// the **bottom** — the newest turns are what a returning user wants first —
/// and auto-follows the newest turn while the run is streaming.
package struct ConversationView: View {
    private let model: ConversationViewModel
    private let sessionID: SessionID
    /// Receives `(edited turn, edited text)` when the user forks from one of
    /// this session's user instructions (the row's inline edit-and-fork
    /// affordance). `nil` — the default, and what the mid-stream /
    /// not-yet-persisted call sites pass — hides the affordance on every row.
    private let onForkTurn: ((Turn, String) -> Void)?
    /// The effective send keymap, threaded down to each
    /// `TurnRow`'s inline fork editor so its Enter key obeys the same
    /// Enter-vs-Cmd+Enter setting as the composer. A closure, not a plain
    /// value: `ConversationView` itself never reads `SettingsState`, so
    /// nothing here would force a re-render on a settings change — deferring
    /// the read to the moment `TurnRow` actually handles a keypress avoids
    /// latching a stale keymap while the fork editor sits open. Defaults to
    /// the `.enter` baseline for call sites that pass no `onForkTurn` (the
    /// affordance is hidden there regardless, so no keymap is ever consulted).
    private let keymapSource: @MainActor () -> ComposerKeymap

    package init(
        model: ConversationViewModel,
        sessionID: SessionID,
        keymapSource: @escaping @MainActor () -> ComposerKeymap = { ComposerKeymap() },
        onForkTurn: ((Turn, String) -> Void)? = nil
    ) {
        self.model = model
        self.sessionID = sessionID
        self.keymapSource = keymapSource
        self.onForkTurn = onForkTurn
    }

    /// The turn that was at the top when the sentinel fired — where the
    /// viewport re-anchors after older turns are prepended (without this the
    /// prepend teleports the scroll position).
    @State private var olderAnchorID: UUID?
    /// The newest turn id at the last count change — how a count change is
    /// classified: same last turn = a prepend (older page), a new last turn
    /// = an append (live stream / re-hydration).
    @State private var lastKnownTurnID: UUID?
    /// Whether the viewport sits within `nearBottomThreshold` of the newest
    /// turn — the gate on live-append auto-follow and the visibility of the
    /// scroll-to-bottom chip. Starts `true` because the pane opens at the
    /// bottom (`.defaultScrollAnchor(.bottom)`). The inner `.id(sessionID)`
    /// does NOT reset this state on tab switch (it lives on the outer view,
    /// not the re-identified subtree) — the ScrollView's `.onAppear`, which
    /// re-fires on that rebuild, re-seeds it alongside `lastKnownTurnID`.
    @State private var isNearBottom = true
    /// How close (in points) the viewport bottom must be to the content
    /// bottom to still count as "at the bottom" — generous enough that a
    /// sub-row nudge doesn't flash the chip or drop auto-follow.
    private static let nearBottomThreshold: CGFloat = 60

    package var body: some View {
        let turns = model.turns(for: sessionID)
        VStack(spacing: 0) {
            // The Hide Thoughts/Hide Tool Use toggles live in the Sessions
            // menu and the settings display tab, not in a header row here,
            // to reclaim vertical space in split panes.
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        // The infinite scroll's top sentinel: visible only
                        // while older pages remain; scrolling it into view
                        // pages the previous window in. Re-appearance (after
                        // the prepend pushes it back out of the viewport) is
                        // what arms the next page.
                        if model.hasOlderTurns(for: sessionID) {
                            HStack(spacing: 6) {
                                Spacer()
                                ProgressView().controlSize(.small)
                                Text("Loading older history…")
                                Spacer()
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .onAppear {
                                olderAnchorID = turns.first?.id
                                model.loadOlderTurns(for: sessionID)
                            }
                        }
                        ForEach(turns) { turn in
                            TurnRow(
                                turn: turn,
                                onFork: onForkTurn.map { handler in
                                    { text in handler(turn, text) }
                                },
                                onLoadToolDetail: { toolUseID in
                                    model.loadToolDetail(for: sessionID, toolUseID: toolUseID)
                                },
                                keymapSource: keymapSource,
                                imageContext: TurnImageContext(
                                    loader: model.imageLoader,
                                    sessionID: sessionID,
                                    onRevealArtifact: { model.requestRevealArtifact($0) }
                                )
                            )
                            .id(turn.id)
                        }
                    }
                    .padding()
                }
                // Open at the latest turn: the anchor positions the initial
                // scroll at the bottom (and keeps it pinned there until the
                // user scrolls away) — this is what makes an already-hydrated
                // session open at its newest content instead of the top.
                .defaultScrollAnchor(.bottom)
                // Track whether the viewport is near the content bottom —
                // "near" is within `nearBottomThreshold`, so tiny settles
                // don't count as scrolling away.
                .onScrollGeometryChange(for: Bool.self) { geo in
                    geo.contentOffset.y + geo.containerSize.height
                        >= geo.contentSize.height + geo.contentInsets.bottom - Self.nearBottomThreshold
                } action: { _, nearBottom in
                    isNearBottom = nearBottom
                }
                .onAppear {
                    lastKnownTurnID = turns.last?.id
                    // Every appearance (including the `.id(sessionID)` rebuild
                    // on tab switch) lands at the bottom — start the gate from
                    // that same truth or a stale `false` from the previous tab
                    // would show the chip and mute auto-follow until the user
                    // happens to scroll.
                    isNearBottom = true
                }
                .onChange(of: turns.count) {
                    // A prepend keeps the newest turn — re-anchor the viewport
                    // to the turn that was at the top (no teleport). Anything
                    // else follows the newest turn — but only while the user
                    // is near the bottom: scrolled up into history, an
                    // incoming turn must not yank the viewport away from what
                    // they are reading. Two exceptions ignore the gate:
                    // the user's own composer send (a `.user` last turn —
                    // the just-sent message must become visible or the send
                    // looks like a no-op), and a wholesale re-hydration
                    // (StaleHistoryIndexError re-digest replaced every turn
                    // id — the offset now floats over unrelated content and
                    // the old ids can anchor nothing, so drop the stale
                    // prepend anchor and land at the newest turn).
                    if turns.last?.id == lastKnownTurnID, let anchor = olderAnchorID {
                        proxy.scrollTo(anchor, anchor: .top)
                        olderAnchorID = nil
                    } else if let last = turns.last {
                        let wholesaleReplace = !turns.contains { $0.id == lastKnownTurnID }
                        if wholesaleReplace { olderAnchorID = nil }
                        if isNearBottom || last.role == .user || wholesaleReplace {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                    lastKnownTurnID = turns.last?.id
                }
                // The way back after auto-follow is gated off: a chip that
                // jumps to the newest turn, shown only while the viewport is
                // away from the bottom. Lives inside the ScrollViewReader
                // scope — the jump needs `proxy`.
                .overlay(alignment: .bottom) {
                    // The animation lives on this wrapper, not the ScrollView
                    // chain — scoped there it would wrap every layout change
                    // that lands in the same transaction as the flag flip
                    // (streaming rows, prepend re-anchors) in the chip's
                    // 150ms ease.
                    ZStack {
                        if !isNearBottom {
                            Button {
                                // Optimistically re-open the gate: if the
                                // animated jump lands short (rows appended
                                // mid-flight, lazy height estimates), the very
                                // next append re-pins to the bottom instead of
                                // stranding the user a chip-tap away again.
                                isNearBottom = true
                                if let last = turns.last {
                                    withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                                }
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 13, weight: .semibold))
                                    .padding(8)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .overlay(Circle().strokeBorder(.quaternary))
                                    .shadow(radius: 2, y: 1)
                            }
                            .buttonStyle(.plain)
                            .padding(.bottom, 12)
                            .transition(.opacity.combined(with: .scale(scale: 0.8)))
                            .help("Scroll to bottom")
                            .accessibilityLabel("Scroll to bottom")
                        }
                    }
                    .animation(AnimationTokens.standard, value: isNearBottom)
                }
            }
            // Tab switches swap `sessionID` on this same structural view —
            // without an identity keyed to the session, the ScrollView keeps
            // the previous tab's scroll offset (and its released bottom
            // anchor). Re-identifying rebuilds the scroll state, so every
            // switch lands at the bottom like a fresh open.
            .id(sessionID)
            Divider()
            statusFooter
        }
    }

    @ViewBuilder
    private var statusFooter: some View {
        HStack(spacing: 6) {
            if let status = model.status(for: sessionID) {
                switch status {
                case .streaming:
                    ProgressView().controlSize(.small)
                    Text("Streaming…")
                case .done(let usage):
                    Image(systemName: status.symbolName).foregroundStyle(status.tintColor)
                    if let usage {
                        Text("Done — \(usage.inputTokens)→\(usage.outputTokens) tok")
                    } else {
                        Text("Done")
                    }
                case .failed(let reason):
                    Image(systemName: status.symbolName).foregroundStyle(status.tintColor)
                    // The diagnosis travels in the status (stderr tail, error
                    // result text, thrown error) — render it whole (wrapping,
                    // never truncated: the tail of a CLI error is usually the
                    // part that matters) and selectable, so the user can read
                    // AND copy the full reason to report it.
                    Text(reason.map { "Failed — \($0)" } ?? "Failed")
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                case .stopped:
                    Image(systemName: status.symbolName).foregroundStyle(status.tintColor)
                    Text("Stopped")
                }
            } else {
                Text("No run this launch")
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .font(.caption)
        .padding(8)
    }
}
