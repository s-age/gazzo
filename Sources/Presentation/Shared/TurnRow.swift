import SwiftUI
import AppKit
import Contract

/// One conversation turn — shared by the spy preview and the live
/// conversation renderer: role/timestamp header, the text, then a chip
/// per tool invocation. (Per-turn token counts are deliberately not shown —
/// the composer's `ComposerUsageGauge` renders the session-level picture
/// instead.) Assistant turns render leading, full width; user
/// turns render as a trailing card (mirrors the tool-call card in
/// `PermissionRequestSheet`) so a session reads like agent-tool output on
/// the left and the user's own instructions on the right.
///
/// Per-turn affordances, hover-revealed under the content:
/// - assistant turns: Copy — the response text onto the pasteboard.
/// - user turns: Edit & Fork — only when the call site injects `onFork`
///   (the live conversation of a non-streaming managed session; the spy
///   preview and the mid-stream view pass none). Tapping swaps the card for
///   an inline editor; submitting hands the edited text to `onFork`, which
///   branches a NEW session rewound to just before this instruction
///   (`Circuit.Agent.rewind` — the source session is never touched).
struct TurnRow: View {
    let turn: Turn
    /// Receives the edited instruction when the user forks from this turn.
    /// `nil` hides the Edit affordance entirely (assistant turns ignore it).
    var onFork: ((String) -> Void)? = nil
    /// Receives a `toolUseID` when one of this turn's tool accordions needs
    /// its lazy body/result decoded (windowed hydration strips payloads to
    /// byte-range refs). `nil` — the spy preview, whose turns arrive
    /// materialized — leaves ref-less rows as plain chips.
    var onLoadToolDetail: ((String) -> Void)? = nil
    /// The effective send keymap, injected by `ConversationView` so the
    /// inline fork editor's Enter key obeys the same Enter-vs-Cmd+Enter
    /// setting as the composer (`handleForkReturn` below). Defaults to the
    /// `.enter` baseline for call sites (previews, tests) that inject
    /// nothing.
    var keymapSource: @MainActor () -> ComposerKeymap = { ComposerKeymap() }
    /// What renders this turn's inline images — the loader, the session
    /// whose index resolves `.base64` refs, and the optional
    /// Artifact-pane relay. `nil` (a call site with no loader) hides images
    /// entirely: a ref could never be materialized without one.
    var imageContext: TurnImageContext? = nil

    @State private var isHovering = false
    @State private var didCopy = false
    @State private var isEditing = false
    @State private var draft = ""
    /// The global Hide Tool Use setting (see `ToolUseDisplay`) — read here,
    /// on the shared row, so the live conversation and the spy preview obey
    /// the one toggle alike.
    @AppStorage(ToolUseDisplay.hideDefaultsKey) private var hideToolUses = true
    /// The global Hide Thoughts setting (see `ThoughtDisplay`) — same
    /// one-key-many-consumers arrangement as `hideToolUses`.
    @AppStorage(ThoughtDisplay.hideDefaultsKey) private var hideThoughts = true

    /// Whether anything of this turn survives the current hide toggles —
    /// text always shows; tool uses and thoughts only when opted in. Images
    /// show whenever a context can render them, **regardless of Hide Tool
    /// Use**: a generated image is conversation content, not tool chatter —
    /// so an image-only turn must not collapse under that toggle.
    private var hasVisibleContent: Bool {
        !turn.text.isEmpty
            || (!hideToolUses && !turn.toolUses.isEmpty)
            || (!hideThoughts && !turn.thinking.isEmpty)
            || (imageContext != nil && !turn.images.isEmpty)
    }

    var body: some View {
        // An assistant turn whose every block is hidden (tool_use-only under
        // Hide Tool Use, thinking-only under Hide Thoughts) has nothing left
        // — collapse the whole row (header included) instead of leaving an
        // orphan "Assistant 6:52:02" line. EmptyView takes no part in the
        // stack's layout, so consecutive hidden turns add no gaps.
        if turn.role == .assistant, !hasVisibleContent {
            EmptyView()
        } else {
            roleLayout
        }
    }

    @ViewBuilder
    private var roleLayout: some View {
        // `.contentShape(Rectangle())` before `.onHover` is load-bearing: the
        // hover-revealed action bar sits BELOW the content, and without an
        // explicit hit shape the pointer falls through the transparent gaps
        // on the way down (the stack spacing; the bar itself once it is at
        // opacity 0) — hover flips off mid-travel, the bar fades out, and a
        // now-invisible bar can never be reached. The rectangle makes the
        // whole card — content, gaps, and the action-bar strip — one
        // continuous hover target.
        switch turn.role {
        case .user:
            HStack {
                Spacer(minLength: 24)
                Group {
                    if isEditing {
                        editor
                    } else {
                        VStack(alignment: .trailing, spacing: 4) {
                            content
                            actionBar
                        }
                    }
                }
                .padding(8)
                .cardBackground(cornerRadius: Radius.card)
                .contentShape(Rectangle())
                .onHover { isHovering = $0 }
                .frame(maxWidth: 480, alignment: .trailing)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant:
            VStack(alignment: .leading, spacing: 4) {
                content
                actionBar
            }
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(turn.role == .user ? "User" : "Assistant")
                    .font(.caption.bold())
                    .foregroundStyle(turn.role == .user ? Color.accentColor : .secondary)
                if let timestamp = turn.timestamp {
                    Text(timestamp, format: .dateTime.hour().minute().second())
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            if !hideThoughts {
                ForEach(Array(turn.thinking.enumerated()), id: \.offset) { _, thought in
                    ThoughtRow(text: thought)
                }
            }
            if !turn.text.isEmpty {
                Text(turn.text)
                    .font(.body)
                    .textSelection(.enabled)
            }
            // Deliberately OUTSIDE the Hide Tool Use gate below: the images a
            // tool returned (generate_image results) read as conversation
            // content, so they stay visible while the tool chips hide.
            if let imageContext, !turn.images.isEmpty {
                TurnImagesRow(images: turn.images, context: imageContext)
            }
            if !hideToolUses {
                ForEach(Array(turn.toolUses.enumerated()), id: \.offset) { _, tool in
                    ToolUseRow(
                        tool: tool,
                        onLoadDetail: tool.toolUseID.flatMap { toolUseID in
                            onLoadToolDetail.map { handler in
                                { handler(toolUseID) }
                            }
                        }
                    )
                }
            }
        }
    }

    // MARK: - Hover actions

    /// The under-content action row. Hover-revealed by opacity (not
    /// conditional insertion) so the row's height never jumps under the
    /// pointer; a fixed reserved strip only where an action actually exists.
    @ViewBuilder
    private var actionBar: some View {
        HStack(spacing: 10) {
            if turn.role == .assistant, !turn.text.isEmpty {
                copyButton
            }
            if turn.role == .user, onFork != nil {
                editButton
            }
        }
        .opacity(isHovering || didCopy ? 1 : 0)
        .animation(AnimationTokens.quick, value: isHovering)
    }

    private var copyButton: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(turn.text, forType: .string)
            didCopy = true
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                didCopy = false
            }
        } label: {
            Label(didCopy ? "Copied" : "Copy",
                  systemImage: didCopy ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(didCopy ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
        .help("Copy this response")
    }

    private var editButton: some View {
        Button {
            draft = turn.text
            isEditing = true
        } label: {
            Label("Edit & Fork", systemImage: "arrow.triangle.branch")
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(.secondary)
        .help("Rewrite this instruction and start a new session forked from here (the original session is unchanged)")
    }

    // MARK: - Inline fork editor

    /// Whether the current draft can be sent (mirrors the composer's
    /// blank-prompt guard).
    private var canSubmitDraft: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                Text("Fork from here — starts a new session with the edited instruction")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            TextEditor(text: $draft)
                .font(.body)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 60, maxHeight: 160)
                .fixedSize(horizontal: false, vertical: true)
                .onKeyPress(.return, phases: .down) { press in
                    handleForkReturn(modifiers: press.modifiers)
                }
            HStack {
                Spacer()
                Button("Cancel") {
                    isEditing = false
                }
                .controlSize(.small)
                Button {
                    let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    isEditing = false
                    onFork?(trimmed)
                } label: {
                    Label("Fork & Send", systemImage: "paperplane.fill")
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmitDraft)
                .help("The original session is untouched — a new session opens carrying the history up to this point")
            }
        }
    }

    /// Whether the fork editor's `TextEditor` is mid IME composition (a
    /// Japanese/Chinese/Korean input session) — Enter there confirms the
    /// candidate, it must never also fire a send. Same check as
    /// `ComposerView.isIMEComposing`, duplicated here rather than shared: no
    /// helper for this exists elsewhere in the codebase, and `TurnRow`
    /// already imports AppKit for this one property.
    private var isIMEComposing: Bool {
        guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView else { return false }
        return textView.hasMarkedText()
    }

    /// The fork editor's `.onKeyPress(.return)` handler — mirrors
    /// `ComposerView.handleReturn`: classify the modifiers into a
    /// `ComposerTrigger`, then let `keymapSource().action(for:)` decide
    /// newline vs send. Unlike the composer there is no `@`-mention gate and
    /// no cwd-policy branching on send — a fork always sends the trimmed
    /// draft to `onFork` the same way the "Fork & Send" button does.
    private func handleForkReturn(modifiers: EventModifiers) -> KeyPress.Result {
        if isIMEComposing { return .ignored }
        let trigger: ComposerTrigger
        if modifiers.contains(.command) {
            trigger = .commandEnter
        } else if modifiers.contains(.shift) {
            trigger = .shiftEnter
        } else {
            trigger = .enter
        }
        switch keymapSource().action(for: trigger) {
        case .newline:
            return .ignored
        case .send:
            let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return .handled }
            isEditing = false
            onFork?(trimmed)
            return .handled
        }
    }
}
