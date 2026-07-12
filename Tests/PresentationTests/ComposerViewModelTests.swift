import Foundation
import Testing
import Contract
@testable import Presentation

// MARK: - Fixture
//
// `ComposerViewModel` is deliberately kernel-free — its only outward seam is
// the injected `onSend` closure — so the directory-pick → `cwdPolicy` mapping
// (the cwd-selection bug this file regression-guards) is testable without a
// kernel or a view: drive the VM's package surface, capture the submissions.

@MainActor
private final class SubmissionCapture {
    var submissions: [ComposerSubmission] = []

    func makeComposer(
        defaultCwd: String = "/default/dir",
        allowsArbitraryCwd: Bool = true,
        savedDirectories: @escaping @MainActor () -> [String] = { [] }
    ) -> ComposerViewModel {
        ComposerViewModel(
            defaultModel: { .haiku },
            defaultCwd: { defaultCwd },
            allowsArbitraryCwd: allowsArbitraryCwd,
            savedDirectories: savedDirectories,
            onSend: { [weak self] submission in self?.submissions.append(submission) }
        )
    }
}

// MARK: - The cwd-selection bug (pick first, type later, plain Enter)

@MainActor
@Test func aChipPickBeforeTypingCarriesIntoThePlainEnterSend() {
    // The exact flow this guards: click the cwd chip, pick a directory, THEN
    // type the prompt, then plain Enter. Submit's empty-prompt guard must not
    // silently drop the pick (which would start the session in the default
    // ("Debug") directory instead) — it must send `.switchTo(picked)`.
    let capture = SubmissionCapture()
    let composer = capture.makeComposer()
    composer.beginPickingDirectory(intent: .select)
    composer.pick("/picked/dir")
    #expect(capture.submissions.isEmpty) // a select-intent pick never sends
    #expect(composer.effectiveCwd == "/picked/dir") // the chip shows the pick
    #expect(composer.isCwdPickPending)

    composer.prompt = "do the thing"
    composer.sendStaying()
    #expect(capture.submissions.count == 1)
    #expect(capture.submissions.first?.directive.cwdPolicy == .switchTo("/picked/dir"))
}

@MainActor
@Test func aChipPickWithAPromptAlreadyTypedDoesNotSendUntilEnter() {
    // The dual of the previous case: with a prompt already typed, a chip
    // click's pick must not fire the send immediately (a surprise
    // submission) — select intent must only retarget.
    let capture = SubmissionCapture()
    let composer = capture.makeComposer()
    composer.prompt = "already typed"
    composer.beginPickingDirectory(intent: .select)
    composer.pick("/picked/dir")
    #expect(capture.submissions.isEmpty)
    composer.sendStaying()
    #expect(capture.submissions.count == 1)
    #expect(capture.submissions.first?.directive.cwdPolicy == .switchTo("/picked/dir"))
}

@MainActor
@Test func aSendIntentPickSubmitsImmediatelyWithSwitchTo() {
    // The Cmd+Enter flow is unchanged: menu opened with send intent, a pick
    // completes the send in the picked directory.
    let capture = SubmissionCapture()
    let composer = capture.makeComposer()
    composer.prompt = "cmd-enter flow"
    composer.beginPickingDirectory(intent: .send)
    composer.pick("/picked/dir")
    #expect(capture.submissions.count == 1)
    #expect(capture.submissions.first?.directive.cwdPolicy == .switchTo("/picked/dir"))
}

@MainActor
@Test func aSendIntentPickOverAnEmptyPromptIsRetainedNotDropped() {
    // Cmd+Enter with nothing typed: the send no-ops (blank prompt), but the
    // pick must survive for the eventual send instead of vanishing.
    let capture = SubmissionCapture()
    let composer = capture.makeComposer()
    composer.beginPickingDirectory(intent: .send)
    composer.pick("/picked/dir")
    #expect(capture.submissions.isEmpty)
    #expect(composer.isCwdPickPending)
    composer.prompt = "typed later"
    composer.sendStaying()
    #expect(capture.submissions.first?.directive.cwdPolicy == .switchTo("/picked/dir"))
}

// MARK: - Baseline mapping

@MainActor
@Test func aPlainSendWithoutAnyPickStays() {
    let capture = SubmissionCapture()
    let composer = capture.makeComposer()
    composer.prompt = "no pick"
    composer.sendStaying()
    #expect(capture.submissions.first?.directive.cwdPolicy == .stay)
}

@MainActor
@Test func thePickResetsAfterASendSoTheNextPromptStartsFromTheDefault() {
    let capture = SubmissionCapture()
    let composer = capture.makeComposer()
    composer.beginPickingDirectory(intent: .select)
    composer.pick("/picked/dir")
    composer.prompt = "first"
    composer.sendStaying()
    #expect(composer.effectiveCwd == "/default/dir")
    #expect(!composer.isCwdPickPending)
    composer.prompt = "second"
    composer.sendStaying()
    #expect(capture.submissions.last?.directive.cwdPolicy == .stay)
}

@MainActor
@Test func pickingTheDefaultDirectoryStillSendsAnExplicitSwitchTo() {
    // Load-bearing for resume: its only candidate IS the session's stored
    // cwd (== defaultCwd), and `resumeCwdVerdict` passes a mismatched resume
    // only under an explicit `.switchTo`. A pick equal to the default must
    // therefore stay explicit, never be coerced back to `.stay`.
    let capture = SubmissionCapture()
    let composer = capture.makeComposer(defaultCwd: "/session/own/cwd", allowsArbitraryCwd: false)
    composer.prompt = "resume follow-up"
    composer.beginPickingDirectory(intent: .select)
    composer.pick("/session/own/cwd")
    composer.sendStaying()
    #expect(capture.submissions.first?.directive.cwdPolicy == .switchTo("/session/own/cwd"))
}

// MARK: - Launch options (the new-session setup card)

@MainActor
@Test func theSetupCardsStateRidesAlongWithTheSendAndThenResets() {
    let capture = SubmissionCapture()
    let composer = capture.makeComposer()
    composer.addTool("Bash(git *)")
    composer.addTool("Edit")
    composer.addTool("Edit") // dedupe: committing twice keeps one chip
    composer.addTool("WebSearch", disallowed: true)
    composer.systemPromptText = "  be terse  "
    composer.addDirectory("/tmp/extra")
    composer.permissionModeChoice = .plan
    composer.effortChoice = .high
    composer.maxBudgetText = "5.5"
    composer.prompt = "start with options"
    composer.sendStaying()

    let options = capture.submissions.first?.options
    #expect(options?.allowedTools == ["Bash(git *)", "Edit"])
    #expect(options?.disallowedTools == ["WebSearch"])
    #expect(options?.systemPrompt == "be terse") // trimmed
    #expect(options?.replaceSystemPrompt == false)
    #expect(options?.addDirs == ["/tmp/extra"])
    #expect(options?.permissionMode == .plan)
    #expect(options?.effort == .high)
    #expect(options?.maxBudgetUSD == 5.5)

    // The card resets with the prompt: the next new session starts clean.
    composer.prompt = "second session"
    composer.sendStaying()
    #expect(capture.submissions.last?.options.isEmpty == true)
}

@MainActor
@Test func aBlankOrUnparsableBudgetDraftOmitsTheFlagInsteadOfErroring() {
    let capture = SubmissionCapture()
    let composer = capture.makeComposer()
    composer.maxBudgetText = "five dollars"
    composer.prompt = "budget typo"
    composer.sendStaying()
    #expect(capture.submissions.first?.options.maxBudgetUSD == nil)
}

@MainActor
@Test func aResumeComposerNeverCollectsLaunchOptions() {
    // `collectsLaunchOptions: false` (the resume construction): even if a
    // stray write lands in the card-backing fields, the submission must
    // carry the all-default options — Circuit re-applies the session's own
    // persisted options instead.
    let capture = SubmissionCapture()
    let composer = ComposerViewModel(
        defaultModel: { .haiku },
        defaultCwd: { "/session/own/cwd" },
        collectsLaunchOptions: false,
        allowsArbitraryCwd: false,
        onSend: { [weak capture] submission in capture?.submissions.append(submission) }
    )
    composer.systemPromptText = "stray"
    composer.permissionModeChoice = .plan
    composer.prompt = "follow up"
    composer.sendStaying()
    #expect(capture.submissions.first?.options.isEmpty == true)
    #expect(capture.submissions.first?.name == nil)
}

// MARK: - Default tools pre-fill (the settings tools tab's seam)

@MainActor
@Test func theStartComposerPreFillsTheDefaultToolsAndTheSendCarriesThem() {
    // The settings' default allowed/disallowed land in the card unedited and
    // ride into the submitted `LaunchOptions` — a pre-fill is a real value,
    // not display sugar.
    let capture = SubmissionCapture()
    let composer = ComposerViewModel(
        defaultModel: { .haiku },
        defaultCwd: { "/d" },
        defaultTools: { (allowed: ["Read", "Grep"], disallowed: ["WebSearch"]) },
        onSend: { [weak capture] submission in capture?.submissions.append(submission) }
    )
    #expect(composer.allowedTools == ["Read", "Grep"])
    #expect(composer.disallowedTools == ["WebSearch"])

    composer.prompt = "start with defaults"
    composer.sendStaying()
    #expect(capture.submissions.first?.options.allowedTools == ["Read", "Grep"])
    #expect(capture.submissions.first?.options.disallowedTools == ["WebSearch"])
}

@MainActor
@Test func defaultsArrivingAfterConstructionStillPreFill() {
    // The load race: `GazzoApp.init` builds the start composer before the
    // async settings load completes. The provider is read fresh per access —
    // never snapshotted at init — so the defaults must appear once the
    // settings land (here: the closure's backing value changing late).
    var defaults: (allowed: [String], disallowed: [String]) = ([], [])
    let capture = SubmissionCapture()
    let composer = ComposerViewModel(
        defaultModel: { .haiku },
        defaultCwd: { "/d" },
        defaultTools: { defaults },
        onSend: { [weak capture] submission in capture?.submissions.append(submission) }
    )
    #expect(composer.allowedTools.isEmpty) // built before the "load"

    defaults = (allowed: ["Read"], disallowed: ["Bash"])
    #expect(composer.allowedTools == ["Read"])
    #expect(composer.disallowedTools == ["Bash"])
    composer.prompt = "sent after the settings loaded"
    composer.sendStaying()
    #expect(capture.submissions.first?.options.allowedTools == ["Read"])
    #expect(capture.submissions.first?.options.disallowedTools == ["Bash"])
}

@MainActor
@Test func anEditFreezesTheFieldAndTheSendResetsItBackToTheDefaults() {
    // Default-until-edited: the first edit materializes the current value
    // into local state (later settings edits no longer reach it), and the
    // post-send reset returns to the live defaults — consistent with the
    // pre-fill, not to an empty card.
    var defaults: (allowed: [String], disallowed: [String]) = (["Read"], [])
    let capture = SubmissionCapture()
    let composer = ComposerViewModel(
        defaultModel: { .haiku },
        defaultCwd: { "/d" },
        defaultTools: { defaults },
        onSend: { [weak capture] submission in capture?.submissions.append(submission) }
    )
    composer.addTool("Edit")
    #expect(composer.allowedTools == ["Read", "Edit"]) // default + the edit
    defaults = (["Grep"], [])
    #expect(composer.allowedTools == ["Read", "Edit"]) // edited — frozen

    composer.prompt = "edited card"
    composer.sendStaying()
    #expect(capture.submissions.first?.options.allowedTools == ["Read", "Edit"])
    // The reset lands on the *current* defaults, ready for the next session.
    #expect(composer.allowedTools == ["Grep"])
}

@MainActor
@Test func removingAPreFilledDefaultIsAnEditTheSendRespects() {
    // The pre-fill is only a starting point: deleting one of its chips must
    // stick (an unedited-looking read would resurrect it).
    let capture = SubmissionCapture()
    let composer = ComposerViewModel(
        defaultModel: { .haiku },
        defaultCwd: { "/d" },
        defaultTools: { (allowed: ["Read", "Grep"], disallowed: []) },
        onSend: { [weak capture] submission in capture?.submissions.append(submission) }
    )
    composer.removeTool("Read")
    #expect(composer.allowedTools == ["Grep"])
    composer.prompt = "without Read"
    composer.sendStaying()
    #expect(capture.submissions.first?.options.allowedTools == ["Grep"])
}

@MainActor
@Test func aResumeComposersToolsPreFillNeverLeaksIntoTheSentOptions() {
    // A resume composer's `defaultTools` now pre-fills the tools popover
    // (re-specifying allowed tools at resume time) — but `collectsLaunchOptions == false`
    // still keeps `ComposerSubmission.options` all-default regardless: the
    // session's own persisted options are re-applied by Circuit, never
    // re-collected as a `LaunchOptions` value. Only an edit produces a
    // `directive.toolsOverride` — see the "Resume tools override" section
    // below.
    let capture = SubmissionCapture()
    let composer = ComposerViewModel(
        defaultModel: { .haiku },
        defaultCwd: { "/session/own/cwd" },
        collectsLaunchOptions: false,
        allowsArbitraryCwd: false,
        defaultTools: { (allowed: ["Read"], disallowed: ["Bash"]) },
        onSend: { [weak capture] submission in capture?.submissions.append(submission) }
    )
    #expect(composer.allowedTools == ["Read"]) // the popover DOES pre-fill…
    composer.prompt = "follow up"
    composer.sendStaying()
    #expect(capture.submissions.first?.options.isEmpty == true) // …but options stays empty
    #expect(capture.submissions.first?.directive.toolsOverride == nil) // …and unedited, no override rides along
}

// MARK: - Resume tools override (re-specifying allowed tools at resume time)

@MainActor
private func makeResumeComposer(
    defaultTools: @escaping @MainActor () -> (allowed: [String], disallowed: [String]) = { (["Bash(git *)"], []) },
    onSend: @escaping (ComposerSubmission) -> Void
) -> ComposerViewModel {
    ComposerViewModel(
        defaultModel: { .haiku },
        defaultCwd: { "/session/own/cwd" },
        collectsLaunchOptions: false,
        allowsArbitraryCwd: false,
        defaultTools: defaultTools,
        onSend: onSend
    )
}

@MainActor
@Test func anUntouchedResumeComposerSendsNoToolsOverrideAndNoBadge() {
    let capture = SubmissionCapture()
    let composer = makeResumeComposer(onSend: { [weak capture] in capture?.submissions.append($0) })
    #expect(!composer.hasToolsOverride)
    composer.prompt = "follow up"
    composer.sendStaying()
    #expect(capture.submissions.first?.directive.toolsOverride == nil)
}

@MainActor
@Test func editingOnlyAllowedToolsSendsAnOverrideWithOnlyThatFieldSet() {
    let capture = SubmissionCapture()
    let composer = makeResumeComposer(onSend: { [weak capture] in capture?.submissions.append($0) })
    composer.addTool("Edit")
    #expect(composer.hasToolsOverride)
    composer.prompt = "follow up"
    composer.sendStaying()
    let override = capture.submissions.first?.directive.toolsOverride
    #expect(override?.allowedTools == ["Bash(git *)", "Edit"])
    // The untouched field must stay `nil` — never the resolved (buffer-read)
    // value — so `Compute.Agent.resumePlan`'s field-by-field merge keeps the
    // persisted disallowed-tools list, not whatever this composer happened
    // to read at send time.
    #expect(override?.disallowedTools == nil)
}

@MainActor
@Test func editingBothFieldsToEmptySendsAnOverrideThatClearsBoth() {
    let capture = SubmissionCapture()
    let composer = makeResumeComposer(
        defaultTools: { (["Bash(git *)"], ["WebSearch"]) },
        onSend: { [weak capture] in capture?.submissions.append($0) }
    )
    composer.removeTool("Bash(git *)")
    composer.removeTool("WebSearch", disallowed: true)
    composer.prompt = "clear everything"
    composer.sendStaying()
    let override = capture.submissions.first?.directive.toolsOverride
    #expect(override?.allowedTools == [])
    #expect(override?.disallowedTools == [])
}

@MainActor
@Test func theToolsOverrideEvaporatesAfterOneSend() {
    let capture = SubmissionCapture()
    let composer = makeResumeComposer(onSend: { [weak capture] in capture?.submissions.append($0) })
    composer.addTool("Edit")
    composer.prompt = "first"
    composer.sendStaying()
    #expect(!composer.hasToolsOverride)
    #expect(composer.allowedTools == ["Bash(git *)"]) // back to the live default

    composer.prompt = "second"
    composer.sendStaying()
    #expect(capture.submissions.last?.directive.toolsOverride == nil)
}

// MARK: - The injected tool catalog (the settings tools tab's seam)

@MainActor
@Test func theToolCatalogSourceIsReadFreshOnEveryAccess() {
    // Same reasoning as the model-catalog provider below: a settings edit —
    // or the boot-time load itself — must reach an already-open composer's
    // completion candidates; the list must not be snapshotted at init.
    var catalog = ToolCatalog.builtin
    let composer = ComposerViewModel(
        defaultModel: { .haiku },
        defaultCwd: { "/d" },
        toolCatalog: { catalog },
        onSend: { _ in }
    )
    #expect(composer.toolCatalog == ToolCatalog.builtin)
    catalog = ToolCatalog.effective(userTools: ["mcp__gazzo__ask_permission"])
    #expect(composer.toolCatalog.last == "mcp__gazzo__ask_permission")
}

// MARK: - The injected model catalog (the settings models tab's seam)

private let userMythos = ModelInfo(
    displayName: "Mythos 5", alias: "claude-mythos-5", contextWindow: 1_000_000
)

@MainActor
@Test func theInjectedCatalogDrivesThePickerChoices() {
    // The picker renders `modelCatalog.current`/`.legacy` — inject a lineup
    // that differs from the builtin one and the choices must follow it.
    let composer = ComposerViewModel(
        defaultModel: { .raw("claude-mythos-5") },
        defaultCwd: { "/d" },
        modelCatalog: { (current: [userMythos], legacy: []) },
        onSend: { _ in }
    )
    #expect(composer.modelCatalog.current == [userMythos])
    #expect(composer.modelCatalog.legacy.isEmpty)
    // A default model the injected catalog knows lands on its pinned entry,
    // and the send carries its alias.
    #expect(composer.modelChoice == .model(userMythos))
    #expect(composer.effectiveModel == .raw("claude-mythos-5"))
}

@MainActor
@Test func aDefaultModelUnknownToTheInjectedCatalogLandsOnCustom() {
    // A builtin hidden by the settings can still be recorded in a session's
    // `SessionMeta.model` — its resume composer must land on Custom with the
    // id verbatim (never break the session's data), not resurrect the entry.
    let composer = ComposerViewModel(
        defaultModel: { .raw("claude-haiku-4-5") },
        defaultCwd: { "/d" },
        modelCatalog: { (current: [userMythos], legacy: []) },
        onSend: { _ in }
    )
    #expect(composer.modelChoice == .custom)
    #expect(composer.rawModelText == "claude-haiku-4-5")
    #expect(composer.effectiveModel == .raw("claude-haiku-4-5"))
}

@MainActor
@Test func theCatalogSourceIsReadFreshOnEveryAccess() {
    // The provider seam exists so a settings edit reaches an already-open
    // composer — the lineup must not be snapshotted at init.
    var lineup: ModelCatalog.Lineup = (current: [], legacy: [])
    let composer = ComposerViewModel(
        defaultModel: { .haiku },
        defaultCwd: { "/d" },
        modelCatalog: { lineup },
        onSend: { _ in }
    )
    #expect(composer.modelCatalog.current.isEmpty)
    lineup = (current: [userMythos], legacy: [])
    #expect(composer.modelCatalog.current == [userMythos])
}

// MARK: - The injected default model (the settings prompt tab's seam)

@MainActor
@Test func aDefaultModelArrivingAfterConstructionStillLandsThePicker() {
    // The load race: `GazzoApp.init` builds the start composer before the
    // async settings load completes. An untouched picker follows
    // the provider — so the settings' default model applies once it lands,
    // never frozen to the boot-time `.haiku`.
    var defaultModel: ModelID = .haiku
    let capture = SubmissionCapture()
    let composer = ComposerViewModel(
        defaultModel: { defaultModel },
        defaultCwd: { "/d" },
        onSend: { [weak capture] submission in capture?.submissions.append(submission) }
    )
    #expect(composer.effectiveModel == .raw("claude-haiku-4-5")) // built before the "load"

    defaultModel = .raw("claude-opus-4-8")
    composer.prompt = "sent after the settings loaded"
    composer.sendStaying()
    #expect(capture.submissions.first?.directive.modelOverride == .raw("claude-opus-4-8"))
}

@MainActor
@Test func aUserPickFreezesTheModelAgainstLaterDefaultChanges() {
    // Default-until-edited, the model flavor: the first explicit pick is the
    // user's decision — a later settings edit (or the settings load itself)
    // must not move it out from under them.
    var defaultModel: ModelID = .haiku
    let composer = ComposerViewModel(
        defaultModel: { defaultModel },
        defaultCwd: { "/d" },
        onSend: { _ in }
    )
    let opus = ModelCatalog.current.first { $0.alias == "claude-opus-4-8" }!
    composer.modelChoice = .model(opus)
    defaultModel = .raw("claude-sonnet-5")
    #expect(composer.modelChoice == .model(opus))
    #expect(composer.effectiveModel == .raw("claude-opus-4-8"))
}

@MainActor
@Test func anUnresolvedDefaultKeepsMirroringTheProviderOnTheCustomField() {
    // An id the catalog doesn't know lands on Custom with the id verbatim —
    // and, while untouched, keeps following the provider (a resume composer's
    // constant closure makes this static; the start composer's settings
    // provider may legitimately change).
    var defaultModel: ModelID = .raw("claude-unknown-1")
    let composer = ComposerViewModel(
        defaultModel: { defaultModel },
        defaultCwd: { "/d" },
        onSend: { _ in }
    )
    #expect(composer.modelChoice == .custom)
    #expect(composer.rawModelText == "claude-unknown-1")
    defaultModel = .raw("claude-unknown-2")
    #expect(composer.rawModelText == "claude-unknown-2")
    #expect(composer.effectiveModel == .raw("claude-unknown-2"))
}

// MARK: - The injected default cwd (the settings prompt tab's seam)

@MainActor
@Test func aDefaultDirectoryArrivingAfterConstructionRetargetsTheUnpickedChip() {
    // The same load race, cwd flavor: no explicit pick pending, so the chip
    // (and the `.stay` baseline) follows the provider — the settings' default
    // directory reaches a composer built before the load completed.
    var cwd = "/boot/cwd"
    let composer = ComposerViewModel(
        defaultModel: { .haiku },
        defaultCwd: { cwd },
        onSend: { _ in }
    )
    #expect(composer.effectiveCwd == "/boot/cwd")
    cwd = "/settings/default/dir"
    #expect(composer.effectiveCwd == "/settings/default/dir")
}

@MainActor
@Test func anExplicitPickFreezesTheCwdAgainstLaterDefaultChanges() {
    // `pickedCwd` is the cwd's default-until-edited override: once the user
    // picked a directory for the next send, a settings edit must not retarget
    // it — and the post-send reset returns to the live default.
    var cwd = "/boot/cwd"
    let capture = SubmissionCapture()
    let composer = ComposerViewModel(
        defaultModel: { .haiku },
        defaultCwd: { cwd },
        onSend: { [weak capture] submission in capture?.submissions.append(submission) }
    )
    composer.beginPickingDirectory(intent: .select)
    composer.pick("/picked/dir")
    cwd = "/settings/default/dir"
    #expect(composer.effectiveCwd == "/picked/dir")

    composer.prompt = "send in the picked dir"
    composer.sendStaying()
    #expect(capture.submissions.first?.directive.cwdPolicy == .switchTo("/picked/dir"))
    #expect(composer.effectiveCwd == "/settings/default/dir") // reset → live default
}

// MARK: - The injected keymap (the settings prompt tab's seam)

@MainActor
@Test func aSendKeyFlipReachesTheComposersVeryNextKeypress() {
    // The provider replaces the old live UserDefaults read with the same
    // immediacy: the settings picker's save must retarget the send key for an
    // already-open composer without rebuilding it.
    var sendKey = ComposerSendKey.enter
    let composer = ComposerViewModel(
        defaultModel: { .haiku },
        defaultCwd: { "/d" },
        keymap: { ComposerKeymap(sendKey: sendKey) },
        onSend: { _ in }
    )
    #expect(composer.action(for: .enter) == .send(.stay))
    #expect(composer.action(for: .commandEnter) == .send(.pickDirectory))

    sendKey = .commandEnter
    #expect(composer.action(for: .enter) == .newline) // Enter is now free to break lines
    #expect(composer.action(for: .commandEnter) == .send(.stay))
    #expect(composer.action(for: .shiftEnter) == .newline) // fixed either way
}

// MARK: - The saved-directories candidate menu (the settings prompt tab's seam)
//
// `savedDirectories` mirrors `GazzoSettings.savedDirectories`: the first entry
// is already `defaultCwd` (surfaced as `.current`), so only entries past the
// first ever become `.saved` candidates — and, unlike `.current`'s implicit
// check via `defaultWorkingDirectory(_:)`, each of those is independently
// existence-checked here (the asymmetry the card's design calls out).

@MainActor
private func makeTempDirectory() -> String {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-tests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.path
}

@MainActor
@Test func savedDirectoriesLandBetweenCurrentAndRecentInTheCandidateMenu() {
    let capture = SubmissionCapture()
    let savedDir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(atPath: savedDir) }
    let composer = capture.makeComposer(
        defaultCwd: "/default/dir",
        savedDirectories: { ["/default/dir", savedDir] }
    )
    composer.beginPickingDirectory(intent: .select)
    composer.pick("/recent/dir") // records a recent entry via a select-intent pick

    let kinds = composer.directoryCandidates.map(\.kind)
    #expect(kinds == [.current, .saved, .recent, .choose])
}

@MainActor
@Test func savedDirectoriesPresentInRecentsAreNotDuplicated() {
    let capture = SubmissionCapture()
    let savedDir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(atPath: savedDir) }
    let composer = capture.makeComposer(
        defaultCwd: "/default/dir",
        savedDirectories: { ["/default/dir", savedDir] }
    )
    // Chip-pick the same directory the settings already saved — it must not
    // also show up as a `.recent` entry.
    composer.beginPickingDirectory(intent: .select)
    composer.pick(savedDir)

    let candidates = composer.directoryCandidates
    #expect(candidates.filter { $0.path == savedDir }.count == 1)
    #expect(candidates.first { $0.path == savedDir }?.kind == .saved)
}

@MainActor
@Test func aNonexistentSavedDirectoryPastTheFirstEntryIsExcluded() {
    // `.current` (the first entry) is implicitly checked by
    // `defaultWorkingDirectory(_:)` upstream; the 2nd+ saved entries get
    // their own existence check here too — a vanished directory must not
    // still clutter the menu.
    let capture = SubmissionCapture()
    let composer = capture.makeComposer(
        defaultCwd: "/default/dir",
        savedDirectories: { ["/default/dir", "/no/such/directory/gazzo-tests-\(UUID().uuidString)"] }
    )
    #expect(composer.directoryCandidates.map(\.kind) == [.current, .choose])
}

@MainActor
@Test func resumeComposersNeverOfferSavedOrRecentDirectories() {
    // `allowsArbitraryCwd == false` early-returns before saved/recent are ever
    // considered — existing resume behavior stays exactly as before.
    let capture = SubmissionCapture()
    let savedDir = makeTempDirectory()
    defer { try? FileManager.default.removeItem(atPath: savedDir) }
    let composer = capture.makeComposer(
        defaultCwd: "/session/own/cwd",
        allowsArbitraryCwd: false,
        savedDirectories: { ["/session/own/cwd", savedDir] }
    )
    #expect(composer.directoryCandidates.map(\.kind) == [.current])
}

// MARK: - The `@`-mention picker
//
// `Circuit.FileMention.search` is Void-returning and publishes into the
// shared `FileMentionState` buffer, keyed by `ComposerMentionOwnerID` — one
// id per `ComposerViewModel` instance, minted at construction — rather than
// a single global slot or a value-returning `kernel.call`. `FakeMentionBuffer`
// below stands in for that buffer: it mimics the real
// `Circuit.searchFileMentions` executor's `.loading`-then-`.success`/`.failed`
// write sequence, keyed the same way, so these regression tests can drive
// the VM directly (no kernel needed — the VM stays kernel-free either way)
// while still exercising the real owner-keying that makes the cross-tab
// bleed bug structurally impossible.

private let mentionFileA = FileMentionMatch(file: WorkspaceFile(relativePath: "a.swift", isDirectory: false), score: 1)
private let mentionFileB = FileMentionMatch(file: WorkspaceFile(relativePath: "b.swift", isDirectory: false), score: 1)

/// Past the picker's ~300ms debounce, generously.
private let pastMentionDebounce: UInt64 = 500_000_000

/// A fake `FileMentionState` — a single in-memory dictionary a test can share
/// across multiple `ComposerViewModel`s (mirroring the real app's one
/// app-wide buffer) or use privately for a single composer.
@MainActor
private final class FakeMentionBuffer {
    var resultsByOwner: [ComposerMentionOwnerID: MentionSearchResult] = [:]
}

/// Builds the `(mentionSearchTrigger, mentionResultSource)` closure pair
/// `ComposerViewModel.init` takes, backed by `buffer` — standing in for the
/// real `kernel.call(Callable.Circuit.FileMention.search, …)` /
/// `kernel.buffer.read(FileMentionState.self)` pair `GazzoApp`/
/// `SessionsViewModel.composer(for:)` inject. `resolve` plays the part of
/// `Infrastructure.Files` + `Compute.FileMention.score`. Passing the SAME
/// `FakeMentionBuffer` into two of these calls (for two different
/// `ComposerViewModel`s) reproduces the real design's single shared buffer
/// with per-owner isolation — the fixture the cross-composer-bleed
/// regression test needs.
private func makeMentionSearch(
    buffer: FakeMentionBuffer,
    resolve: @escaping @MainActor (_ cwd: String, _ query: String) async throws -> [FileMentionMatch]
) -> (
    trigger: @MainActor (ComposerMentionOwnerID, String, String) async throws -> Void,
    source: @MainActor (ComposerMentionOwnerID) -> MentionSearchResult?
) {
    let trigger: @MainActor (ComposerMentionOwnerID, String, String) async throws -> Void = { owner, cwd, query in
        buffer.resultsByOwner[owner] = .loading(cwd: cwd, query: query)
        do {
            let candidates = try await resolve(cwd, query)
            buffer.resultsByOwner[owner] = .success(cwd: cwd, query: query, candidates: candidates)
        } catch {
            buffer.resultsByOwner[owner] = .failed(cwd: cwd, query: query)
            throw error
        }
    }
    let source: @MainActor (ComposerMentionOwnerID) -> MentionSearchResult? = { owner in
        buffer.resultsByOwner[owner]
    }
    return (trigger, source)
}

@MainActor
@Test func mentionSearchResultsNeverBleedBetweenTwoComposerInstances() async throws {
    // `FileMentionState` is keyed by `ComposerMentionOwnerID`, so two
    // composers sharing the SAME buffer (simulating tab A and tab B against
    // the real app's one buffer) and searching concurrently can never see
    // each other's candidates — a background tab's search cannot overwrite a
    // foreground tab's results, by construction rather than by luck.
    let sharedBuffer = FakeMentionBuffer()
    let searchA = makeMentionSearch(buffer: sharedBuffer) { _, _ in [mentionFileA] }
    let searchB = makeMentionSearch(buffer: sharedBuffer) { _, _ in [mentionFileB] }
    let composerA = ComposerViewModel(
        defaultModel: { .haiku }, defaultCwd: { "/repo/a" },
        mentionSearchTrigger: searchA.trigger, mentionResultSource: searchA.source,
        onSend: { _ in }
    )
    let composerB = ComposerViewModel(
        defaultModel: { .haiku }, defaultCwd: { "/repo/b" },
        mentionSearchTrigger: searchB.trigger, mentionResultSource: searchB.source,
        onSend: { _ in }
    )
    composerA.prompt = "@x"
    composerA.promptDidChange()
    composerB.prompt = "@x"
    composerB.promptDidChange()
    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(composerA.mentionCandidates == [mentionFileA])
    #expect(composerB.mentionCandidates == [mentionFileB])
    // Both wrote into the SAME shared buffer, under their own distinct owner
    // ids — proof this is owner-keying, not instance-local storage.
    #expect(sharedBuffer.resultsByOwner.count == 2)
    #expect(sharedBuffer.resultsByOwner[composerA.mentionOwnerID] != sharedBuffer.resultsByOwner[composerB.mentionOwnerID])
}

@MainActor
@Test func aCwdChipPickInvalidatesAnAlreadyShownMentionResult() async throws {
    // `mentionCandidates` compares the stored result's cwd against
    // `effectiveCwd`, so switching directories via the chip while the picker
    // is open hides the stale candidates the instant `pick` returns — before
    // the re-issued search for the new directory even completes.
    let search = makeMentionSearch(buffer: FakeMentionBuffer()) { cwd, _ in
        cwd == "/repo/a" ? [mentionFileA] : [mentionFileB]
    }
    let composer = ComposerViewModel(
        defaultModel: { .haiku }, defaultCwd: { "/repo/a" },
        mentionSearchTrigger: search.trigger, mentionResultSource: search.source,
        onSend: { _ in }
    )
    composer.prompt = "@x"
    composer.promptDidChange()
    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(composer.mentionCandidates == [mentionFileA])

    composer.beginPickingDirectory(intent: .select)
    composer.pick("/repo/b")
    #expect(composer.mentionCandidates.isEmpty) // stale /repo/a result hidden immediately

    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(composer.mentionCandidates == [mentionFileB]) // refilled for the new cwd
}

@MainActor
@Test func shiftEnterAndCommandEnterAlwaysFallThroughEvenWithAConfirmableMention() async throws {
    // Shift+Enter (always a newline, the composer's documented invariant)
    // and Cmd+Enter must never be hijacked into confirming the mention just
    // because the picker happens to be open — only the plain `.enter`
    // trigger may confirm.
    let search = makeMentionSearch(buffer: FakeMentionBuffer()) { _, _ in [mentionFileA] }
    let composer = ComposerViewModel(
        defaultModel: { .haiku }, defaultCwd: { "/d" },
        mentionSearchTrigger: search.trigger, mentionResultSource: search.source,
        onSend: { _ in }
    )
    composer.prompt = "@a"
    composer.promptDidChange()
    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(composer.mentionHasConfirmableCandidate)

    #expect(composer.returnAction(for: .shiftEnter) == .keymap(.newline))
    #expect(composer.returnAction(for: .commandEnter) == .keymap(.send(.pickDirectory)))
    #expect(composer.returnAction(for: .enter) == .confirmMention) // only the plain trigger
}

@MainActor
@Test func aPlainEnterWithZeroMentionCandidatesFallsThroughToTheOrdinarySend() async throws {
    // A plain Enter over a zero-result query must not call
    // `confirmMention()` (which would find nothing to insert and just close
    // the picker, consuming the keypress with neither a send nor a newline)
    // — it must fall through to the ordinary send/newline decision instead.
    let search = makeMentionSearch(buffer: FakeMentionBuffer()) { _, _ in [] }
    let composer = ComposerViewModel(
        defaultModel: { .haiku }, defaultCwd: { "/d" },
        mentionSearchTrigger: search.trigger, mentionResultSource: search.source,
        onSend: { _ in }
    )
    composer.prompt = "@nomatch"
    composer.promptDidChange()
    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(composer.isMentionActive)
    #expect(!composer.mentionHasConfirmableCandidate)
    #expect(composer.returnAction(for: .enter) == .keymap(.send(.stay))) // falls through to send
}

@MainActor
@Test func tabOnlyConfirmsAMentionWhenACandidateExists() async throws {
    // The Tab-confirms feature request: gated the same way as plain Enter
    // (`ComposerView`'s `.onKeyPress(.tab)` consults this same property) so a
    // zero-result query leaves Tab free for its ordinary focus-navigation
    // role instead of eating the keypress.
    let search = makeMentionSearch(buffer: FakeMentionBuffer()) { _, query in query == "a" ? [mentionFileA] : [] }
    let composer = ComposerViewModel(
        defaultModel: { .haiku }, defaultCwd: { "/d" },
        mentionSearchTrigger: search.trigger, mentionResultSource: search.source,
        onSend: { _ in }
    )
    composer.prompt = "@nomatch"
    composer.promptDidChange()
    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(!composer.mentionHasConfirmableCandidate)

    composer.prompt = "@a"
    composer.promptDidChange()
    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(composer.mentionHasConfirmableCandidate)
}

// MARK: - The Tab key (Tab must always close the picker, never fall through
// to AppKit's focus navigation)
//
// Unlike Enter, Tab has no other meaning inside the composer, so
// `confirmOrCancelMention()` always resolves the picker one way or the other
// for as long as `isMentionActive` holds — `ComposerView`'s handler gates on
// `isMentionActive` alone (not `mentionHasConfirmableCandidate`, which Enter
// consults) and unconditionally calls it. Otherwise Tab over zero candidates
// (or a still-loading search) would fall through to AppKit's ordinary focus
// navigation while the mention overlay is still visibly open, stranding it
// with no keyboard affordance — arrow keys and Escape would no longer reach
// the now-unfocused text view.

@MainActor
@Test func confirmOrCancelMentionClosesThePickerWithoutConfirmingWhenNoCandidateExists() async throws {
    let search = makeMentionSearch(buffer: FakeMentionBuffer()) { _, _ in [] }
    let composer = ComposerViewModel(
        defaultModel: { .haiku }, defaultCwd: { "/d" },
        mentionSearchTrigger: search.trigger, mentionResultSource: search.source,
        onSend: { _ in }
    )
    composer.prompt = "@nomatch"
    composer.promptDidChange()
    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(composer.isMentionActive)
    #expect(!composer.mentionHasConfirmableCandidate)

    composer.confirmOrCancelMention()

    // Closed (Escape's own behavior), not confirmed: the prompt text is
    // untouched — no candidate was inserted.
    #expect(!composer.isMentionActive)
    #expect(composer.prompt == "@nomatch")
}

@MainActor
@Test func confirmOrCancelMentionClosesThePickerWhileTheSearchIsStillLoading() async throws {
    // The other case: Tab pressed *during* the debounce window (before any
    // result — success or failure — has landed) must still close the picker
    // rather than sit ignored.
    let search = makeMentionSearch(buffer: FakeMentionBuffer()) { _, _ in [mentionFileA] }
    let composer = ComposerViewModel(
        defaultModel: { .haiku }, defaultCwd: { "/d" },
        mentionSearchTrigger: search.trigger, mentionResultSource: search.source,
        onSend: { _ in }
    )
    composer.prompt = "@a"
    composer.promptDidChange()
    // No sleep — still inside the ~300ms debounce, before the trigger fires.
    #expect(composer.isMentionActive)
    #expect(composer.isMentionSearchLoading)
    #expect(!composer.mentionHasConfirmableCandidate)

    composer.confirmOrCancelMention()
    #expect(!composer.isMentionActive)
    #expect(composer.prompt == "@a")
}

@MainActor
@Test func confirmOrCancelMentionConfirmsTheHighlightedCandidateWhenOneExists() async throws {
    // The other branch: a confirmable candidate must still be inserted by
    // Tab, exactly as it already is by plain Enter/a row click.
    let search = makeMentionSearch(buffer: FakeMentionBuffer()) { _, _ in [mentionFileA] }
    let composer = ComposerViewModel(
        defaultModel: { .haiku }, defaultCwd: { "/d" },
        mentionSearchTrigger: search.trigger, mentionResultSource: search.source,
        onSend: { _ in }
    )
    composer.prompt = "@a"
    composer.promptDidChange()
    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(composer.mentionHasConfirmableCandidate)

    composer.confirmOrCancelMention()
    #expect(composer.prompt == "@a.swift ")
    #expect(!composer.isMentionActive)
}

@MainActor
@Test func aCwdSwitchMidMentionResetsTheSelectedIndex() async throws {
    // A cwd chip switch while the picker is open re-issues the search (see
    // `aCwdChipPickInvalidatesAnAlreadyShownMentionResult` above) and must
    // also reset `mentionSelectedIndex` synchronously with the pick, not only
    // once the re-issued search resolves — otherwise, if the new directory's
    // candidate list is shorter (or just different), a stale index left over
    // from the OLD directory's arrow-key navigation could point at — and, on
    // Enter, confirm — a file the user never actually selected.
    let search = makeMentionSearch(buffer: FakeMentionBuffer()) { cwd, _ in
        cwd == "/repo/a" ? [mentionFileA, mentionFileB] : [mentionFileB]
    }
    let composer = ComposerViewModel(
        defaultModel: { .haiku }, defaultCwd: { "/repo/a" },
        mentionSearchTrigger: search.trigger, mentionResultSource: search.source,
        onSend: { _ in }
    )
    composer.prompt = "@x"
    composer.promptDidChange()
    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(composer.mentionCandidates == [mentionFileA, mentionFileB])

    composer.moveMentionSelection(by: 1)
    #expect(composer.mentionSelectedIndex == 1)

    composer.beginPickingDirectory(intent: .select)
    composer.pick("/repo/b")
    // Reset happens immediately — before the re-issued search even resolves.
    #expect(composer.mentionSelectedIndex == 0)

    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(composer.mentionCandidates == [mentionFileB])
    #expect(composer.mentionSelectedIndex == 0)
}

// MARK: - A failed search is distinguishable from "loading" and "zero matches"
//
// The trigger's `throws` is captured into `FileMentionState`'s `.failed`
// case by the (real or fake) executor before re-throwing — never swallowed
// silently — so a failing search (a cwd that no longer exists, a `git`
// invocation error) is distinguishable from "still debouncing" and from
// "confirmed zero matches" via `isMentionSearchLoading`/`mentionSearchFailed`,
// letting the overlay render an explicit failure message instead of sitting
// silently blank forever.

private struct MentionSearchFailure: Error {}

@MainActor
@Test func aFailedSearchIsExposedAsMentionSearchFailedNotSilentlySwallowed() async throws {
    let search = makeMentionSearch(buffer: FakeMentionBuffer()) { _, _ in throw MentionSearchFailure() }
    let composer = ComposerViewModel(
        defaultModel: { .haiku }, defaultCwd: { "/d" },
        mentionSearchTrigger: search.trigger, mentionResultSource: search.source,
        onSend: { _ in }
    )
    composer.prompt = "@x"
    composer.promptDidChange()

    // Still within the debounce window: loading, not yet failed —
    // `isMentionSearchLoading` is tracked VM-locally precisely so this holds
    // even before the trigger's `kernel.call` (here, the fake) has fired.
    #expect(composer.isMentionSearchLoading)
    #expect(!composer.mentionSearchFailed)
    #expect(composer.mentionCandidates.isEmpty)

    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(!composer.isMentionSearchLoading)
    #expect(composer.mentionSearchFailed)
    #expect(composer.mentionCandidates.isEmpty)
    // A failed search never offers a confirmable row — Enter must fall
    // through to the ordinary send/newline decision, same as zero matches.
    #expect(!composer.mentionHasConfirmableCandidate)
}

@MainActor
@Test func aSuccessfulRetryAfterAFailureClearsTheFailedState() async throws {
    // The failure must not stick around once the user types further and a
    // later query succeeds — the buffer's result is scoped per (cwd, query),
    // so a new query naturally supersedes the old failed one.
    var shouldFail = true
    let search = makeMentionSearch(buffer: FakeMentionBuffer()) { _, _ in
        if shouldFail { throw MentionSearchFailure() }
        return [mentionFileA]
    }
    let composer = ComposerViewModel(
        defaultModel: { .haiku }, defaultCwd: { "/d" },
        mentionSearchTrigger: search.trigger, mentionResultSource: search.source,
        onSend: { _ in }
    )
    composer.prompt = "@x"
    composer.promptDidChange()
    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(composer.mentionSearchFailed)

    shouldFail = false
    composer.prompt = "@xa"
    composer.promptDidChange()
    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(!composer.mentionSearchFailed)
    #expect(composer.mentionCandidates == [mentionFileA])
}

@MainActor
@Test func confirmingAMentionReplacesTheTrailingTokenAndClosesThePicker() async throws {
    // Baseline happy path for the picker: typing `@a`, waiting for the (fake)
    // search to publish into the buffer, and confirming inserts the
    // formatted mention + a trailing space and closes the picker.
    let search = makeMentionSearch(buffer: FakeMentionBuffer()) { _, _ in [mentionFileA] }
    let composer = ComposerViewModel(
        defaultModel: { .haiku }, defaultCwd: { "/d" },
        mentionSearchTrigger: search.trigger, mentionResultSource: search.source,
        onSend: { _ in }
    )
    composer.prompt = "@a"
    composer.promptDidChange()
    try await Task.sleep(nanoseconds: pastMentionDebounce)
    #expect(composer.mentionCandidates == [mentionFileA])

    composer.confirmMention()
    #expect(composer.prompt == "@a.swift ")
    #expect(!composer.isMentionActive)
}
