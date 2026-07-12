import Contract
import Foundation

/// The composer's key-triggered send decision, factored out pure so the
/// mapping is a single small function instead of scattered `if`s inside the
/// view (see arch-presentation "Composer conventions").
///
/// Covered by `Tests/PresentationTests/ComposerKeymapTests.swift`, which
/// holds pure tests over `ComposerViewModel`'s submission mapping.

/// The three key events the composer's prompt field distinguishes.
package enum ComposerTrigger: Equatable, Sendable {
    /// Plain `Return`, no modifiers.
    case enter
    /// `Shift+Return` — always inserts a newline, never a send trigger,
    /// whichever send key `ComposerKeymap` is set to (see below).
    case shiftEnter
    /// `Cmd+Return`.
    case commandEnter
}

/// What a trigger resolves to for the text field's key handler: either let the
/// default newline insertion happen, or fire a send of the given kind.
package enum ComposerAction: Equatable, Sendable {
    case newline
    case send(ComposerSendKind)
}

/// The two send kinds the keymap can assign to Enter / Cmd+Enter. Mirrors
/// `Contract.CwdPolicy` one level up: `.pickDirectory` still needs a candidate
/// (the directory menu) before it becomes a concrete `CwdPolicy.switchTo`.
package enum ComposerSendKind: Equatable, Sendable {
    case stay
    case pickDirectory
}

/// The Return key's *whole* decision — `ComposerViewModel.returnAction(for:)`
/// folds the `@`-mention confirm gate on top of the plain `ComposerKeymap`
/// decision above, so `ComposerView.handleReturn` has nothing left to decide
/// beyond classifying modifiers into a `ComposerTrigger` and translating the
/// result into a `KeyPress.Result`. Pulled out (rather than left as an `if`
/// inside the view) so the fused decision is unit-testable without a SwiftUI
/// `KeyPress` — see `ComposerViewModelTests`'s mention-picker section.
package enum ComposerReturnAction: Equatable, Sendable {
    /// Confirm the `@`-mention picker's current selection — only ever
    /// returned for the plain `.enter` trigger with a non-empty candidate
    /// list (see `ComposerViewModel.mentionHasConfirmableCandidate`).
    case confirmMention
    /// Fall through to the ordinary keymap decision — every other trigger
    /// (Shift+Enter, Cmd+Enter) always lands here even mid-mention, and so
    /// does a plain Enter over a zero-candidate query.
    case keymap(ComposerAction)
}

/// Which key is *the* send key — the Slack-vs-editor habit choice, not a
/// function swap. Persisted as `GazzoSettings.keymapSwapped` (`false` =
/// `.enter`, `true` = `.commandEnter`; the field name predates this enum and
/// the pre-settings `UserDefaults` key lives on only in
/// `GazzoSettings.legacyKeymapDefaultsKey` for the store's one-shot
/// migration) and read into `ComposerViewModel.keymap` through an injected
/// provider, never a buffer state on its own.
package enum ComposerSendKey: Equatable, Sendable {
    /// Enter sends; a newline needs `Shift+Enter` (Slack-style, the default).
    /// `Cmd+Enter` keeps its historical role: pick-directory-then-send.
    case enter
    /// `Cmd+Enter` sends; plain Enter inserts a newline. The
    /// pick-directory send loses its key — a session's cwd never changes
    /// after it is first set, and that initial choice (new sessions only)
    /// stays reachable through the composer's cwd chip.
    case commandEnter
}

/// Maps the prompt field's key events to composer actions for the configured
/// send key. The non-send Enter resolves to `.newline`; `Shift+Enter` always
/// inserts a newline in either mode (harmless redundancy under
/// `.commandEnter`, load-bearing under `.enter`).
package struct ComposerKeymap: Equatable, Sendable {
    package var sendKey: ComposerSendKey

    package init(sendKey: ComposerSendKey = .enter) {
        self.sendKey = sendKey
    }

    /// The one place the persisted bool becomes a send key (both keymap
    /// providers — GazzoApp's and the resume composer's — go through here).
    package init(settings: GazzoSettings) {
        self.init(sendKey: settings.keymapSwapped ? .commandEnter : .enter)
    }

    /// The pure decision: given the trigger the text field observed, what
    /// should happen. Covered exhaustively (2 modes × 3 triggers) by
    /// `ComposerKeymapTests`.
    package func action(for trigger: ComposerTrigger) -> ComposerAction {
        switch (trigger, sendKey) {
        case (.shiftEnter, _):
            return .newline
        case (.enter, .enter):
            return .send(.stay)
        case (.commandEnter, .enter):
            return .send(.pickDirectory)
        case (.enter, .commandEnter):
            return .newline
        case (.commandEnter, .commandEnter):
            return .send(.stay)
        }
    }
}
