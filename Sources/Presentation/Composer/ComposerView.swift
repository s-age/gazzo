import SwiftUI
import AppKit
import Contract

/// The start/resume-shared prompt composer.
///
/// **The resume seam:** this view and `ComposerViewModel` never decide what a
/// send *does* — they only collect a `ComposerSubmission` (prompt, optional
/// name, `ComposerDirective`) and hand it to the VM's injected
/// `onSend` closure. The call site owns the decision:
/// `SessionsViewModel.startComposer(for:)` builds each "+" pane's own start
/// composer, whose `onSend` calls `startSession(_:from:)`, minting a
/// `SessionID` and calling `Circuit.Agent.start`;
/// `SessionsViewModel.composer(for:)` builds each managed session's resume
/// composer (`defaultModel`/`defaultCwd` from that session's `SessionMeta`,
/// `collectsLaunchOptions: false`), whose `onSend` calls
/// `resumeSession(id:_:from:)`, calling `Circuit.Agent.resume` with the
/// selected session's id instead. This view is unchanged either way — only
/// the VM's construction differs.
package struct ComposerView: View {
    private let model: ComposerViewModel
    /// Disables the composer's inputs (prompt field, model picker, the send
    /// button). `false` for the list-top "new session" composer
    /// (starting a brand-new session has no natural "busy" state of its own —
    /// gazzo runs N sessions in parallel by design); `true` for a resume
    /// composer whose target session is currently `.streaming` (you cannot
    /// resume a session that is already running) — `SessionsView` wires this
    /// to `model.status(of: id) == .streaming`. The Stop button that replaces
    /// the paperplane while busy stays *enabled* — it is the way out of busy.
    private let isBusy: Bool
    /// Stops the running turn. Non-`nil` only while the run is actually stoppable
    /// (`SessionsViewModel.canStop`); while `isBusy` with a closure present,
    /// the paperplane send button swaps to a Stop button wired to it.
    private let onStop: (() -> Void)?
    /// The session gauge shown in the controls row (API calls / tool uses /
    /// context-window donut). `nil` — the start composer's default — hides
    /// it: a brand-new session has no conversation to measure. The resume
    /// call site derives it per body evaluation
    /// (`ConversationViewModel.stats(for:)`), so it live-updates mid-stream.
    private let stats: ConversationStats?

    /// The height (`model.composerHeight`) the drag that is currently in
    /// progress started from — `nil` when no drag is active. Captured once,
    /// on the drag's first `onChanged`, rather than re-read every callback:
    /// `DragGesture.translation` is always the *cumulative* offset from the
    /// gesture's start, so re-adding `translation.height` on every callback
    /// (`composerHeight += translation.height`) would compound every event
    /// into runaway growth/shrink. Recomputing `base - translation.height`
    /// from a fixed base on every callback is idempotent instead.
    @State private var dragBaseHeight: CGFloat?
    /// Whether the pointer is currently over the handle — drives its resting
    /// tint (a plain `onHover` bool would also work for that alone, but see
    /// `isCursorPushed` for why hover state and cursor-push state are tracked
    /// separately).
    @State private var isHandleHovering = false
    /// Whether this view currently holds an `NSCursor.resizeUpDown` push —
    /// tracked so hover and drag, which both want the resize cursor, never
    /// double-push (unbalanced pushes leak the cursor stack) and so a drag
    /// that carries the pointer outside the handle's own hit-test bounds
    /// keeps the resize cursor until the drag actually ends (plain
    /// `onHover`'s pop-on-exit alone would otherwise flip the cursor back the
    /// instant the pointer leaves the thin handle band mid-drag).
    @State private var isCursorPushed = false

    package init(
        model: ComposerViewModel,
        isBusy: Bool = false,
        stats: ConversationStats? = nil,
        onStop: (() -> Void)? = nil
    ) {
        self.model = model
        self.isBusy = isBusy
        self.stats = stats
        self.onStop = onStop
    }

    /// Layout (top to bottom): the prompt input, then one controls row
    /// **below** it — model picker, cwd chip, and the send/stop button. The
    /// start-only inputs (name, launch options) render in
    /// `NewSessionSetupView` — the new-session tab's setup card — not here.
    /// `.disabled(isBusy)` sits on the inputs, not the whole VStack — a
    /// disabled ancestor would take the Stop button down with everything
    /// else, and Stop must stay live mid-stream (it is the way out of busy).
    package var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            composerHeightHandle
            promptField
                .disabled(isBusy)
            HStack(spacing: 8) {
                Group {
                    modelPicker
                    cwdChip
                    if !model.collectsLaunchOptions {
                        ResumeToolsPopover(model: model)
                    }
                }
                .disabled(isBusy)
                Spacer()
                if let stats {
                    ComposerUsageGauge(stats: stats)
                    Spacer()
                }
                sendOrStopButton
            }
        }
        .padding(8)
    }

    // MARK: - Height handle (per-pane drag resize)

    /// A thin drag-resizable band sitting directly above `promptField`,
    /// inside this view — distinct from `SessionsView`'s pane-split
    /// `Divider()`, which resizes the split *pane*, not the prompt field
    /// inside it. Keeping this self-contained in `ComposerView` (rather than
    /// e.g. `SessionsView` reaching into the composer) means every composer
    /// — the "+" new-session tab included — gets the handle for free, with
    /// no extra wiring at the call sites.
    private var composerHeightHandle: some View {
        Rectangle()
            .fill(.clear)
            .frame(height: 7)
            .overlay {
                RoundedRectangle(cornerRadius: 2)
                    .fill(isHandleHovering || dragBaseHeight != nil ? Color.secondary.opacity(0.5) : Color.secondary.opacity(0.2))
                    .frame(width: 36, height: 3)
            }
            .contentShape(Rectangle())
            .onHover { hovering in
                isHandleHovering = hovering
                if hovering {
                    pushResizeCursor()
                } else if dragBaseHeight == nil {
                    popResizeCursor()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if dragBaseHeight == nil {
                            dragBaseHeight = model.composerHeight
                            pushResizeCursor()
                        }
                        guard let dragBaseHeight else { return }
                        // The handle sits at the field's *top* edge, so an
                        // upward drag (negative translation) must grow the
                        // field — hence the subtraction, not addition.
                        model.composerHeight = dragBaseHeight - value.translation.height
                    }
                    .onEnded { _ in
                        dragBaseHeight = nil
                        if !isHandleHovering {
                            popResizeCursor()
                        }
                    }
            )
            .help("Drag to resize the prompt field")
    }

    /// Pushes `NSCursor.resizeUpDown` exactly once regardless of how many
    /// overlapping callers (hover, then drag) ask for it — see
    /// `isCursorPushed`'s doc comment for why an unguarded push here would
    /// leak the AppKit cursor stack.
    private func pushResizeCursor() {
        guard !isCursorPushed else { return }
        NSCursor.resizeUpDown.push()
        isCursorPushed = true
    }

    private func popResizeCursor() {
        guard isCursorPushed else { return }
        NSCursor.pop()
        isCursorPushed = false
    }

    // MARK: - Prompt

    private var promptBinding: Binding<String> {
        Binding(get: { model.prompt }, set: { model.prompt = $0 })
    }

    private var promptField: some View {
        TextEditor(text: promptBinding)
            .font(.body)
            .frame(minHeight: 36, maxHeight: model.composerHeight)
            .overlay(alignment: .topLeading) {
                if model.prompt.isEmpty {
                    Text("New session prompt — Enter/Cmd+Enter to send (see the cwd chip), Shift+Enter for a newline. Type @ to mention a file.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6).strokeBorder(.separator)
            }
            .overlay(alignment: .bottomLeading) {
                if model.isMentionActive {
                    mentionOverlay
                        .offset(y: 4)
                }
            }
            .onKeyPress(.return, phases: .down) { press in
                handleReturn(modifiers: press.modifiers)
            }
            .onKeyPress(.tab, phases: .down) { _ in
                guard model.isMentionActive else { return .ignored }
                model.confirmOrCancelMention()
                return .handled
            }
            .onKeyPress(.escape, phases: .down) { _ in
                guard model.isMentionActive else { return .ignored }
                model.cancelMention()
                return .handled
            }
            .onKeyPress(.upArrow, phases: .down) { _ in
                guard model.isMentionActive else { return .ignored }
                model.moveMentionSelection(by: -1)
                return .handled
            }
            .onKeyPress(.downArrow, phases: .down) { _ in
                guard model.isMentionActive else { return .ignored }
                model.moveMentionSelection(by: 1)
                return .handled
            }
            .onChange(of: model.prompt) { _, _ in
                model.promptDidChange()
            }
    }

    // MARK: - `@`-mention overlay

    /// A floating candidate list under the prompt field — file/directory
    /// icon, cwd-relative path, keyboard-selection highlight. Three
    /// non-candidate states render their own single-line message instead of
    /// silently going blank: a search still in flight ("Searching…"), a
    /// search that threw ("Search failed" — see
    /// `ComposerViewModel.scheduleMentionSearch`'s swallowed `try?`), and a
    /// confirmed zero-result query ("No matching files"). Without this
    /// three-way split the user could never tell "still working" from "your
    /// search broke" from "there really are no matches".
    private var mentionOverlay: some View {
        let candidates = model.mentionCandidates
        return VStack(alignment: .leading, spacing: 0) {
            if model.mentionSearchFailed {
                Text("Search failed")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(8)
            } else if model.isMentionSearchLoading {
                Text("Searching…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
            } else if candidates.isEmpty {
                Text("No matching files")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
            } else {
                ForEach(Array(candidates.enumerated()), id: \.element.id) { index, match in
                    Button {
                        model.confirmMention(match)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: match.file.isDirectory ? "folder" : "doc")
                                .foregroundStyle(.secondary)
                            Text(match.file.relativePath)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            index == model.mentionSelectedIndex
                                ? Color.accentColor.opacity(0.18) : .clear,
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(4)
        .frame(minWidth: 220, maxWidth: 360, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator))
        .shadow(radius: 6, y: 2)
    }

    /// Whether the focused text view currently holds marked (uncommitted IME
    /// composition) text. `TextEditor` is `NSTextView`-backed on macOS —
    /// while it has focus the key window's first responder *is* that text
    /// view — so `hasMarkedText()` is exactly "the user is mid-conversion"
    /// (e.g. Japanese romaji input awaiting its Enter confirmation).
    private var isIMEComposing: Bool {
        guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView else { return false }
        return textView.hasMarkedText()
    }

    /// The keymap's pure decision (`ComposerKeymap.action(for:)`), applied to
    /// the modifiers this key event carried. `.newline` returns `.ignored` so
    /// the `TextEditor`'s own default handling inserts it; `.send` fires the
    /// matching VM action and consumes the event so no newline is inserted.
    ///
    /// **IME guard:** while the text view has marked text, Enter (any
    /// modifiers — Cmd+Enter included) must reach the IME untouched: it
    /// confirms the in-progress conversion, never sends. Returning `.ignored`
    /// forwards the event to the `NSTextView`, whose `interpretKeyEvents`
    /// hands it to the input method. The `ComposerKeymap` decision layer is
    /// untouched — this is purely "is a decision applicable right now".
    ///
    /// **Mention-confirm guard:** the trigger is classified *before* asking
    /// `model.returnAction(for:)` what to do, and only the plain `.enter`
    /// trigger (no Cmd, no Shift) ever confirms a mention — Shift+Enter must
    /// always insert a newline (the composer's own invariant) and Cmd+Enter
    /// must always run its pick-directory-then-send flow, in or out of a
    /// mention. A plain Enter over a zero-result query falls through to the
    /// ordinary send/newline decision too, rather than silently consuming the
    /// keypress — see `ComposerViewModel.mentionHasConfirmableCandidate`'s
    /// doc comment for both bugs this closes. The fused decision itself lives
    /// in the VM (`returnAction(for:)`) so it's unit-testable without a
    /// SwiftUI `KeyPress`; this method only classifies modifiers and
    /// translates the result.
    private func handleReturn(modifiers: EventModifiers) -> KeyPress.Result {
        if isIMEComposing { return .ignored }
        let trigger: ComposerTrigger
        if modifiers.contains(.command) {
            trigger = .commandEnter
        } else if modifiers.contains(.shift) {
            trigger = .shiftEnter
        } else {
            trigger = .enter
        }
        switch model.returnAction(for: trigger) {
        case .confirmMention:
            model.confirmMention()
            return .handled
        case .keymap(.newline):
            return .ignored
        case .keymap(.send(.stay)):
            model.sendStaying()
            return .handled
        case .keymap(.send(.pickDirectory)):
            model.beginPickingDirectory()
            return .handled
        }
    }

    // MARK: - Model picker (per-prompt)

    /// Catalog-driven, version-by-version: a section per lineup tier
    /// (current, then legacy), each entry pinning one model of the VM's
    /// injected **effective** catalog (builtins minus the settings' hidden
    /// ones, plus the user-defined models — re-read per render, so a settings
    /// edit shows up immediately). Custom stays the escape hatch for ids the
    /// catalog doesn't list.
    private var modelPicker: some View {
        HStack(spacing: 6) {
            Menu {
                Section("Current Models") {
                    ForEach(model.modelCatalog.current) { info in
                        Button(info.displayName) { model.modelChoice = .model(info) }
                    }
                }
                Section("Legacy") {
                    ForEach(model.modelCatalog.legacy) { info in
                        Button(info.displayName) { model.modelChoice = .model(info) }
                    }
                }
                Divider()
                Button("Custom…") { model.modelChoice = .custom }
            } label: {
                Label(label(for: model.modelChoice), systemImage: "cpu")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(pickerHelp)
            if model.modelChoice == .custom {
                TextField("model id", text: rawModelBinding)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 120)
            }
        }
    }

    private var rawModelBinding: Binding<String> {
        Binding(get: { model.rawModelText }, set: { model.rawModelText = $0 })
    }

    private func label(for choice: ComposerModelChoice) -> String {
        switch choice {
        case .model(let info): info.displayName
        case .custom: model.rawModelText.isEmpty ? "Custom…" : model.rawModelText
        }
    }

    private var pickerHelp: String {
        switch model.modelChoice {
        case .model(let info):
            "Model for this prompt only — \(info.alias) (context \(info.contextWindow.formatted()) tok)"
        case .custom:
            "Model for this prompt only — any `claude --model` value"
        }
    }

    // MARK: - Directory chip + candidate menu

    /// Three states: a pending directory pick (`isCwdPickPending`, takes
    /// priority — it is the *next* send's actual destination, whether it came
    /// from Cmd+Enter or from clicking this chip), a resume session whose
    /// stored cwd doesn't match where gazzo currently stands
    /// (`isCwdMismatched` — informational only: the resume still runs in the
    /// session's own cwd, see `resumeCwdVerdict`), or the ordinary case.
    private var cwdChipStyle: (systemImage: String, color: Color, help: String) {
        if model.isCwdPickPending {
            return ("arrow.triangle.swap", .accentColor, "\(model.effectiveCwd) — the next send will run in this directory")
        } else if model.isCwdMismatched {
            // Folder icon like the ordinary case — this is a directory chip,
            // not an alert; the orange tint + tooltip carry the mismatch info.
            return (
                "folder", .orange,
                "\(model.effectiveCwd) — differs from where you're currently working. "
                    + "The session resumes in its own directory (shown here) regardless."
            )
        } else {
            return ("folder", .secondary, model.effectiveCwd)
        }
    }

    private var cwdChip: some View {
        let style = cwdChipStyle
        return Button {
            // Select intent: the pick retargets the next send (it does NOT
            // send) — enabling the "choose a directory first, then type,
            // then Enter" flow.
            model.beginPickingDirectory(intent: .select)
        } label: {
            Label(model.effectiveCwd, systemImage: style.systemImage)
                .font(.caption)
                .foregroundStyle(style.color)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 260, alignment: .leading)
        .help(style.help)
        .popover(isPresented: Binding(get: { model.isDirectoryMenuPresented }, set: { model.isDirectoryMenuPresented = $0 })) {
            directoryCandidateMenu
        }
    }

    private var directoryCandidateMenu: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.directoryCandidates) { candidate in
                Button {
                    select(candidate)
                } label: {
                    HStack {
                        Image(systemName: iconName(for: candidate.kind))
                        Text(candidate.label)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(6)
            }
        }
        .frame(minWidth: 320)
        .padding(4)
    }

    private func select(_ candidate: ComposerCwdCandidate) {
        switch candidate.kind {
        case .current, .saved, .recent:
            if let path = candidate.path { model.pick(path) }
        case .choose:
            model.cancelPicking()
            presentOpenPanel()
        }
    }

    /// The candidate row's leading icon: `.saved` (a settings-registered
    /// directory) gets `folder.bookmark` to stand apart from `.recent`'s
    /// plain `folder` — same chip styling otherwise, per the card.
    private func iconName(for kind: ComposerCwdCandidate.Kind) -> String {
        switch kind {
        case .choose: "folder.badge.plus"
        case .saved: "folder.bookmark"
        case .current, .recent: "folder"
        }
    }

    /// The candidate menu's fallback item — a modal `NSOpenPanel` restricted
    /// to directories (the card's preferred shape: "the user preferred a
    /// candidate-menu over bare NSOpenPanel; NSOpenPanel is the fallback item
    /// inside the menu").
    private func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.directoryURL = URL(fileURLWithPath: model.effectiveCwd, isDirectory: true)
        if panel.runModal() == .OK, let url = panel.url {
            model.pick(url.path)
        }
    }

    // MARK: - Send affordance (mouse alternative to the send key)

    /// One fixed button: paperplane = send. The old folder
    /// (pick-directory-then-send) button is gone — a session's cwd never
    /// changes after it is first set, so a send-time directory affordance was
    /// misleading; the initial choice (new sessions only) stays on the cwd
    /// chip.
    /// Deliberately no `.keyboardShortcut` here: the keys are already fully
    /// handled by `promptField`'s `onKeyPress`, and adding a duplicate
    /// shortcut risks a double-send while the prompt field has focus.
    ///
    /// While the session is streaming (`isBusy`) and the run is stoppable
    /// (`onStop` present), the slot shows a Stop button instead — same
    /// position, opposite meaning, never both. Stop is the one control
    /// exempt from the busy disable.
    @ViewBuilder
    private var sendOrStopButton: some View {
        if isBusy, let onStop {
            Button(role: .destructive, action: onStop) {
                Image(systemName: "stop.fill")
            }
            .help("Stop this run (terminates the claude process)")
        } else {
            Button {
                model.sendStaying()
            } label: {
                Image(systemName: "paperplane.fill")
            }
            .help(model.keymap.sendKey == .enter ? "Enter" : "Cmd+Enter")
            .disabled(isBusy || !model.canSend)
        }
    }
}
