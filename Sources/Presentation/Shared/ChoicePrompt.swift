import SwiftUI

// MARK: - The generic N-choice prompt
//
// One horizontal row of N labelled choices, operable by mouse (click = pick)
// and keyboard (←/→ or ↑/↓ move the focus, Enter confirms the focused
// choice). Extracted as a *generic* component because two features share it:
// the inline `ask_permission` verdict (Deny/Allow — `PermissionInlinePrompt`)
// and the `ask_choice` MCP tool (a question + N options). Anything
// feature-specific — option labels, ordering, which
// option gets the initial focus, what a pick *does* — stays with the caller;
// this row only renders choices and reports the picked one.

/// One selectable choice: a caller-meaningful id plus its label. The id is
/// what `ChoicePromptView.onConfirm` hands back — callers switch on it, never
/// on the display label.
package struct ChoiceOption: Identifiable, Equatable, Sendable {
    package let id: String
    package let label: String

    package init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

/// The pure focus-movement model behind `ChoicePromptView`: which of the N
/// choices the keyboard focus is on. Movement **clamps** at both ends rather
/// than wrapping — with two options (Deny/Allow) a wrap would turn "one → too
/// many" into the *opposite* verdict, which is exactly the kind of surprise a
/// fail-closed confirmation cannot afford. A separate value type (not view
/// `@State` arithmetic) so the movement rules are unit-testable without
/// SwiftUI.
package struct ChoiceFocus: Equatable, Sendable {
    /// How many choices there are (at least 1 — an empty prompt renders
    /// nothing and never consults this).
    package let count: Int
    /// The focused choice's index, always in `0..<count`.
    package private(set) var index: Int

    package init(count: Int, initialIndex: Int = 0) {
        self.count = max(count, 1)
        self.index = min(max(initialIndex, 0), self.count - 1)
    }

    /// →/↓ — one step toward the last choice, clamped there.
    package mutating func moveNext() {
        index = min(index + 1, count - 1)
    }

    /// ←/↑ — one step toward the first choice, clamped there.
    package mutating func movePrevious() {
        index = max(index - 1, 0)
    }
}

/// The N-choice row. Keyboard model:
///
/// - The row is one focusable unit; when it holds focus, ←/→ and ↑/↓ move a
///   *visual* focus between the choices (clamped, `ChoiceFocus`) and Enter
///   confirms the focused one. Exactly one choice renders prominent — the
///   focused one — so "what Enter does right now" is always visible; while
///   the row does not hold focus, no choice is prominent (Enter belongs to
///   whatever does).
/// - `autofocuses` (default `true`) grabs focus on appearance so the arrows
///   work immediately. Key events are only consumed while the row holds
///   focus — a focused text field (composer, IME composition included) keeps
///   every key to itself, so this row can never steal Enter from typing.
/// - Esc is deliberately unbound: an inline prompt has no "dismiss", and its
///   callers (fail-closed confirmations) want an explicit choice as the only
///   exit.
///
/// Mouse: clicking any choice confirms it directly, focus regardless.
/// **State identity:** the focus resets when the view's identity changes —
/// callers showing successive prompts apply `.id(promptID)` so each new
/// prompt starts back at `initialFocusIndex`.
package struct ChoicePromptView: View {
    private let options: [ChoiceOption]
    private let autofocuses: Bool
    private let onConfirm: (ChoiceOption) -> Void
    @State private var focus: ChoiceFocus
    @FocusState private var isFocused: Bool

    package init(
        options: [ChoiceOption],
        initialFocusIndex: Int = 0,
        autofocuses: Bool = true,
        onConfirm: @escaping (ChoiceOption) -> Void
    ) {
        self.options = options
        self.autofocuses = autofocuses
        self.onConfirm = onConfirm
        self._focus = State(initialValue: ChoiceFocus(count: options.count, initialIndex: initialFocusIndex))
    }

    package var body: some View {
        if !options.isEmpty {
            HStack(spacing: 8) {
                ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                    choiceButton(option, isKeyTarget: isFocused && focus.index == index)
                }
            }
            .focusable()
            // The default macOS focus ring would halo the whole row; the
            // prominent (focused) choice already shows the key target.
            .focusEffectDisabled()
            .focused($isFocused)
            .onKeyPress(.leftArrow, phases: .down) { _ in
                focus.movePrevious()
                return .handled
            }
            .onKeyPress(.upArrow, phases: .down) { _ in
                focus.movePrevious()
                return .handled
            }
            .onKeyPress(.rightArrow, phases: .down) { _ in
                focus.moveNext()
                return .handled
            }
            .onKeyPress(.downArrow, phases: .down) { _ in
                focus.moveNext()
                return .handled
            }
            .onKeyPress(.return, phases: .down) { _ in
                guard options.indices.contains(focus.index) else { return .ignored }
                onConfirm(options[focus.index])
                return .handled
            }
            .onAppear {
                if autofocuses { isFocused = true }
            }
        }
    }

    /// One choice chip. The keyboard target (row focused + this index
    /// focused) renders `.borderedProminent` — the platform's "Enter does
    /// this" affordance, kept truthful by moving *with* the focus instead of
    /// being pinned to one option.
    @ViewBuilder
    private func choiceButton(_ option: ChoiceOption, isKeyTarget: Bool) -> some View {
        let button = Button(option.label) { onConfirm(option) }
        if isKeyTarget {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}
