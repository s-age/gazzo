import Contract
import Testing
@testable import Presentation

// The pure trigger → action decision, exhaustively (2 send-key modes × 3
// triggers). The setting chooses *which key sends* — the non-send Enter is a
// newline, not the other send kind (the pre-fix "swap" reading).

@Test func shiftEnterIsAlwaysANewlineWhicheverKeySends() {
    #expect(ComposerKeymap(sendKey: .enter).action(for: .shiftEnter) == .newline)
    #expect(ComposerKeymap(sendKey: .commandEnter).action(for: .shiftEnter) == .newline)
}

@Test func theDefaultKeymapSendsOnEnterAndPicksOnCommandEnter() {
    let keymap = ComposerKeymap()
    #expect(keymap.sendKey == .enter)
    #expect(keymap.action(for: .enter) == .send(.stay))
    #expect(keymap.action(for: .commandEnter) == .send(.pickDirectory))
}

@Test func underCommandEnterSendPlainEnterInsertsANewline() {
    // The whole point of the mode: Cmd+Enter sends, so Enter is free to
    // break lines. The pick-directory send has no key here — a session's cwd
    // never changes after it is first set; the initial choice (new sessions
    // only) happens via the composer's cwd chip.
    let keymap = ComposerKeymap(sendKey: .commandEnter)
    #expect(keymap.action(for: .enter) == .newline)
    #expect(keymap.action(for: .commandEnter) == .send(.stay))
}

@Test func theSettingsBoolMapsToTheSendKey() {
    // false = Enter sends (default) / true = Cmd+Enter sends — the one place
    // the persisted `keymapSwapped` becomes a `ComposerSendKey`.
    var settings = GazzoSettings()
    #expect(ComposerKeymap(settings: settings).sendKey == .enter)
    settings.keymapSwapped = true
    #expect(ComposerKeymap(settings: settings).sendKey == .commandEnter)
}
