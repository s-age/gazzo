import Foundation
import Observation
import Contract

/// What the composer collected for one send — the seam between `ComposerView`
/// (one UI, shared by start and resume) and whatever operation the call site
/// wires up via `onSend`. `ComposerView`/`ComposerViewModel` never build a
/// `StartAgentPayload`/`ResumeAgentPayload` themselves; the call site does,
/// using whatever else it knows (a freshly minted `SessionID` for start, the
/// selected session's identity for resume).
///
/// - `directive.modelOverride` is always the picker's *current* selection
///   (never `nil`) — what "override" means differs by target: start
///   (`SessionsViewModel.startSession`) bakes it straight into
///   `StartAgentPayload.model` (a brand-new session has no prior model to
///   override — "the picked model IS the payload model") and forwards
///   `directive.modelOverride: nil` since it is already baked in; resume
///   (`SessionsViewModel.resumeSession`) forwards `directive` unchanged —
///   `Circuit.resumeEffectiveModel` resolves it against the resolved
///   `SessionMeta.model` instead, so Presentation doesn't duplicate that
///   comparison.
/// - `directive.cwdPolicy` is `.switchTo(path)` whenever the user explicitly
///   picked a directory for this send — via Cmd+Enter's pick-then-send menu
///   *or* via the cwd chip's pick-first-then-Enter flow (`pickedCwd` carries
///   the chip pick into the next plain send) — and `.stay` otherwise, exactly
///   as `Contract.ComposerDirective` models it. For resume, `path` can only
///   ever be the session's own cwd (see `ComposerViewModel.allowsArbitraryCwd`).
package struct ComposerSubmission: Equatable, Sendable {
    package let prompt: String
    /// `nil` when the name field was left blank — start folds this straight
    /// into `StartAgentPayload.name`. Always `nil` for resume: the resume
    /// composer collects no start-only inputs (`collectsLaunchOptions ==
    /// false`, see `ComposerViewModel` — an existing managed session already
    /// has whatever name it was imported/started with; resume never renames it).
    package let name: String?
    /// The setup card's optional start-time flags. Always the all-default
    /// value for resume (the card only exists on the new-session tab; the
    /// session's own persisted options are re-applied by Circuit instead).
    package let options: LaunchOptions
    package let directive: ComposerDirective
}

/// Why the directory-candidate menu was opened — what a completed pick does:
/// `.send` (the Cmd+Enter flow: picking a candidate completes the send),
/// `.select` (the cwd-chip flow: picking only retargets the *next* send —
/// the pick must survive until the user actually sends, prompt typed or not).
///
/// This distinction exists so a pick-directory-first flow never gets
/// silently swallowed: routing every pick straight to `submit` would let its
/// empty-prompt guard drop a pick made before any prompt text is typed.
package enum ComposerCwdPickIntent: Equatable, Sendable {
    case send
    case select
}

/// One entry in the Cmd+Enter directory-candidate menu.
package struct ComposerCwdCandidate: Identifiable, Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        case current
        case saved
        case recent
        case choose
    }

    package let id: String
    package let kind: Kind
    /// `nil` only for `.choose` — picking it opens `NSOpenPanel` instead of
    /// resolving to a path directly (the view owns that AppKit call; the VM
    /// stays AppKit-free).
    package let path: String?
    package let label: String
}

/// The model picker's choices: one pinned entry per effective-catalog model
/// (current + legacy, shown version-by-version — builtins minus the settings'
/// hidden ones, plus the user-defined models) plus a free-form raw entry —
/// kept because `claude --model` also accepts ids the catalog doesn't list
/// (dated snapshots, Glasswing's Mythos, future releases — and since-hidden
/// builtins a resume's `SessionMeta.model` still names).
package enum ComposerModelChoice: Hashable, Sendable {
    case model(ModelInfo)
    case custom
}

/// The composer's shared VM: UI-local state only (draft text, model choice,
/// keymap, recent-cwd memory), per arch-presentation's "composer draft text,
/// selection, keymap … stay in the VM, never the buffer." Deliberately holds
/// no `Kernel` — unlike the screen VMs (`SessionsViewModel`, `SpyViewModel`,
/// `ConversationViewModel`, each `package init(kernel: Kernel)`), the composer
/// is agnostic to *which* operation a send performs; that decision — and the
/// kernel call it takes — lives entirely behind the injected `onSend` closure.
@Observable
@MainActor
package final class ComposerViewModel {
    private static let recentCwdsCap = 5

    /// The prompt draft.
    package var prompt: String = ""
    /// The optional session name (maps to `StartAgentPayload.name`). Only
    /// rendered — by `NewSessionSetupView`, not the composer row — when
    /// `collectsLaunchOptions` (existing sessions already have whatever name
    /// they were given).
    package var name: String = ""
    /// Whether this composer collects the start-only inputs (the name field
    /// and the launch-options card, both rendered by `NewSessionSetupView`)
    /// — `true` for a brand-new session (start), `false` for an existing one
    /// (resume): hidden, so `submit` never even collects a stray value.
    package let collectsLaunchOptions: Bool

    /// The prompt field's height (`ComposerView.promptField`'s `maxHeight`),
    /// drag-resizable via the handle `ComposerView` renders above it. VM-local
    /// — not a buffer state — so each session's own `ComposerViewModel`
    /// (cached per `SessionID` in `SessionsViewModel.resumeComposers`)
    /// remembers its own height independently, with zero extra plumbing.
    /// 140 matches the pre-drag `maxHeight: 140` this replaces. Clamped here
    /// (not by `ComposerView`'s drag handler) so `maxHeight` can never end up
    /// below `promptField`'s fixed `minHeight: 36` — a `TextEditor` frame
    /// with `maxHeight < minHeight` is SwiftUI-undefined — and never balloon
    /// past 360, which would let one split pane's prompt field crowd out its
    /// own conversation view above. The `didSet` re-clamp is guarded so it
    /// only ever recurses once (the second `didSet` sees an already-clamped
    /// value and is a no-op).
    package var composerHeight: CGFloat = 140 {
        didSet {
            let clamped = min(max(composerHeight, Self.composerHeightRange.lowerBound), Self.composerHeightRange.upperBound)
            guard clamped != composerHeight else { return }
            composerHeight = clamped
        }
    }
    private static let composerHeightRange: ClosedRange<CGFloat> = 36...360

    // MARK: Launch options (start only — the new-session setup card's state)

    /// `--allowed-tools` entries, chip-shaped. Committed via `addTool`.
    /// Until the user edits the field, this *is* the injected default —
    /// `defaultTools` read fresh per access, so the settings' default
    /// selection reaches a composer built before the async settings load
    /// completed (the same race the `modelCatalog` provider dodges); the
    /// first edit materializes the current value into `allowedToolsOverride`
    /// and the field becomes ordinary local state until the post-send reset.
    package var allowedTools: [String] {
        allowedToolsOverride ?? defaultToolsSource().allowed
    }
    /// `--disallowed-tools` entries — same default-until-edited scheme.
    package var disallowedTools: [String] {
        disallowedToolsOverride ?? defaultToolsSource().disallowed
    }
    /// `nil` = "not edited yet, show the injected default"; non-`nil` = the
    /// user's own list (which may well have started as the default). Reset to
    /// `nil` after a send so the next new session's card is pre-filled again.
    private var allowedToolsOverride: [String]?
    private var disallowedToolsOverride: [String]?
    /// The system-prompt draft; blank/whitespace-only means "omit the flag".
    package var systemPromptText: String = ""
    /// `false` (default) = `--append-system-prompt`; `true` = `--system-prompt`
    /// (full replacement — destructive, so the card gates it behind a toggle).
    package var replaceSystemPrompt: Bool = false
    /// `--add-dir` entries (absolute paths, picked via `NSOpenPanel`).
    package private(set) var addDirs: [String] = []
    /// `--permission-mode`; `nil` = CLI default (flag omitted).
    package var permissionModeChoice: PermissionMode?
    /// `--effort`; `nil` = CLI default (flag omitted).
    package var effortChoice: EffortLevel?
    /// The `--max-budget-usd` draft; blank or unparsable means "omit the
    /// flag" (`launchOptions` does the parse — the field stays a free string
    /// so partial input never fights the user).
    package var maxBudgetText: String = ""
    /// Completion candidates for the tool fields, resolved fresh on every
    /// read — the `modelCatalog` seam's tools twin, and for the same reason:
    /// a settings tools-tab edit (or the boot-time settings load, which
    /// finishes *after* `GazzoApp.init` builds the new-session composer) must
    /// reach every open composer's next render, which a construction-time
    /// snapshot never would. `GazzoApp` / `SessionsViewModel` inject a
    /// closure deriving `ToolCatalog.effective(userTools:)` from the
    /// `SettingsState` buffer.
    package var toolCatalog: [String] { toolCatalogSource() }
    private let toolCatalogSource: @MainActor () -> [String]
    /// The card's pre-filled allowed/disallowed selections, read fresh while
    /// the fields are unedited (see `allowedTools`) — the settings'
    /// `defaultAllowedTools`/`defaultDisallowedTools` for the start composer,
    /// or (resume) the resolved `SessionMeta.launchOptions`' own
    /// allowed/disallowed lists, so the resume tools popover starts from what
    /// the session is actually persisted with. Either way this is only the
    /// *pre-fill* — Circuit still re-applies the session's own persisted
    /// options on every resume; editing this field only produces a call-scoped
    /// `ComposerDirective.toolsOverride` (see `resumeToolsOverride`), never a
    /// rewrite of `meta.launchOptions` itself.
    private let defaultToolsSource: @MainActor () -> (allowed: [String], disallowed: [String])
    /// The model picker's sections — the `toolCatalog` seam's model twin,
    /// resolved fresh on every read (a settings models-tab edit must reach
    /// every open composer's next render, not only composers built
    /// afterwards). The injected source keeps this VM kernel-free: `GazzoApp` /
    /// `SessionsViewModel` pass a closure deriving `ModelCatalog.effective`
    /// from the `SettingsState` buffer, whose read inside a SwiftUI body
    /// registers the observation.
    package var modelCatalog: ModelCatalog.Lineup { modelCatalogSource() }
    private let modelCatalogSource: @MainActor () -> ModelCatalog.Lineup
    /// Whether the Cmd+Enter candidate menu offers directories beyond
    /// `defaultCwd` (recents + the `.choose` `NSOpenPanel` fallback) — `true`
    /// for a brand-new session (any directory is a valid start location);
    /// `false` for resume: Claude Code's own `--resume <id>` is scoped to
    /// the session's original cwd (empirically verified — resuming from a
    /// different directory fails with `"No conversation found with session
    /// ID"`), so the only meaningful "switch" is to `defaultCwd` itself,
    /// which for a resume composer already *is* the session's stored cwd.
    /// A binary "switch to the session's directory, yes/no" prompt rather
    /// than an open picker.
    /// `Circuit.resumeCwdVerdict` is the actual enforcement boundary
    /// regardless of this flag — this only keeps the UI from offering a
    /// choice that would always fail.
    package let allowsArbitraryCwd: Bool
    /// The picker's selection — default-until-edited (`allowedTools`' scheme,
    /// applied to the model): while the user hasn't touched the picker this
    /// *is* the injected default resolved against the live catalog, so the
    /// settings' default model reaches a composer built before the async
    /// settings load completed (the same race the other providers dodge);
    /// the first pick freezes the selection into `modelChoiceOverride` and
    /// it becomes ordinary local state (a later settings edit no longer
    /// moves it).
    package var modelChoice: ComposerModelChoice {
        get { modelChoiceOverride ?? defaultModelChoice.choice }
        set { modelChoiceOverride = newValue }
    }
    /// The custom model string when `modelChoice == .custom`. While neither
    /// the picker nor this field has been edited it mirrors the default
    /// resolution's Custom landing (an id the catalog doesn't know — e.g. a
    /// resume whose `SessionMeta.model` names a since-hidden builtin — must
    /// round-trip verbatim); the first keystroke materializes it.
    package var rawModelText: String {
        get { rawModelTextOverride ?? (modelChoiceOverride == nil ? defaultModelChoice.rawText : "") }
        set { rawModelTextOverride = newValue }
    }
    /// `nil` = "not edited yet, follow the injected default" (see
    /// `modelChoice`). Deliberately *not* reset after a send — unlike the
    /// launch-options overrides, the picked model keeps serving the tab.
    private var modelChoiceOverride: ComposerModelChoice?
    private var rawModelTextOverride: String?

    /// The injected default resolved against the live catalog, per read: a
    /// stored tier alias ("opus") or a known full alias/dated id lands on its
    /// effective-catalog entry; anything the catalog doesn't know — including
    /// a builtin the settings have since hidden — lands on Custom with the id
    /// verbatim, so the resume keeps working.
    private var defaultModelChoice: (choice: ComposerModelChoice, rawText: String) {
        let model = defaultModelSource()
        if let info = ModelCatalog.resolve(cliValue: model.cliValue, in: modelCatalog) {
            return (.model(info), "")
        }
        return (.custom, model.cliValue)
    }

    /// Enter/Cmd+Enter role assignment, resolved fresh on every read — the
    /// settings prompt tab's injection point, the `modelCatalog`/`toolCatalog`
    /// provider scheme applied to the keymap:
    /// `GazzoApp` / `SessionsViewModel` inject a closure deriving
    /// `ComposerKeymap` from the `SettingsState` buffer, so a toggle flip in
    /// the settings window reaches every open composer's very next keypress
    /// — the immediacy the old live `UserDefaults` read provided, now with
    /// settings.json as the single source.
    package var keymap: ComposerKeymap { keymapSource() }
    private let keymapSource: @MainActor () -> ComposerKeymap

    /// Directories offered by the Cmd+Enter candidate menu, most-recent first.
    /// VM-local memory only (the card allows this — not persisted across
    /// launches, unlike the keymap).
    package private(set) var recentCwds: [String] = []
    /// Whether the directory-candidate menu is presented — Cmd+Enter (send
    /// intent) and the cwd chip (select intent) both set this via
    /// `beginPickingDirectory(intent:)`; a candidate pick closes it.
    package var isDirectoryMenuPresented = false
    /// What the currently/last opened menu's pick should do — see
    /// `ComposerCwdPickIntent`. `.select` until a send-intent open, so a
    /// stray `pick` can never send.
    private var pickIntent: ComposerCwdPickIntent = .select

    /// The directory the user explicitly picked for the *next* send — `nil`
    /// until a pick happens, cleared once a send completes (each new prompt
    /// starts from `defaultCwd` again). Kept even when the prompt is still
    /// empty: pick-directory-first-then-type must work (the original bug
    /// dropped the pick behind `submit`'s empty-prompt guard). Non-nil always
    /// sends `cwdPolicy: .switchTo` — even when the picked path equals
    /// `defaultCwd`, because for a resume composer "explicitly switch to the
    /// session's own cwd" is exactly what makes `resumeCwdVerdict` pass.
    package private(set) var pickedCwd: String?
    /// The effective directory the *next* send will use — the cwd chip's
    /// value: the pending pick when one exists, else `defaultCwd`.
    package var effectiveCwd: String { pickedCwd ?? defaultCwd }
    /// Whether a pick is pending for the next send — drives the cwd chip's
    /// "switched" presentation.
    package var isCwdPickPending: Bool { pickedCwd != nil }

    /// The session-default model, read fresh per access (see `modelChoice`):
    /// a constant closure for resume (the session's stored model), the
    /// settings-driven `ModelCatalog.defaultModel(_:)` resolution for the
    /// start composer.
    private let defaultModelSource: @MainActor () -> ModelID
    /// The `.stay` baseline directory, read fresh per access: a constant
    /// closure for resume (the session's own cwd), the settings-driven
    /// `defaultWorkingDirectory(_:)` resolution for the start composer —
    /// default-until-edited via `pickedCwd` (an explicit chip/menu pick
    /// freezes the next send; unpicked, the chip follows the live default).
    private let defaultCwdSource: @MainActor () -> String
    private var defaultCwd: String { defaultCwdSource() }
    /// The settings prompt tab's "Working Directories" list, read fresh per
    /// access (the `defaultCwdSource` seam's twin) — the candidate menu's
    /// `.saved` entries (everything past the first, which `defaultCwdSource`
    /// already surfaces as the `.current` baseline). Defaults to empty for
    /// call sites (resume composers, tests) that don't inject one.
    private let savedDirectoriesSource: @MainActor () -> [String]
    private let onSend: (ComposerSubmission) -> Void

    // MARK: - `@`-mention picker

    /// The active mention's query text (everything typed after the triggering
    /// `@`, up to the caret) — `nil` while no mention is open. Recomputed on
    /// every `promptDidChange()` from the prompt's trailing token (see that
    /// method): this composer approximates "the token before the caret" as
    /// "the token at the end of the text", which holds for the common case of
    /// typing forward and is the deliberate scope chosen
    /// over wiring up `NSTextView` caret tracking through SwiftUI's
    /// `TextEditor`.
    package private(set) var mentionQuery: String?
    package var isMentionActive: Bool { mentionQuery != nil }
    /// The candidate list's keyboard-navigated selection — reset to `0`
    /// whenever the query text itself changes (not on every re-search: a
    /// debounced result landing must not yank the user's arrow-key position).
    package private(set) var mentionSelectedIndex: Int = 0
    /// This composer instance's own key into the shared `FileMentionState`
    /// buffer — minted once, here, at construction (never re-minted; see the
    /// type's doc comment). Passed as `FileMentionSearchPayload.ownerID` on
    /// every search this VM issues, and back into `mentionResultSource` on
    /// every read, so two `ComposerViewModel`s (start vs. a resume tab, or two
    /// resume tabs) reading/writing the same buffer can never see each
    /// other's rows.
    package let mentionOwnerID = ComposerMentionOwnerID()
    /// The picker's candidates for the *current* `mentionQuery` — reads this
    /// VM's own slot of the shared `FileMentionState` buffer (via
    /// `mentionResultSource(mentionOwnerID)`) and discards it unless it was a
    /// `.success` built for both this query *and* this composer's current
    /// effective cwd, so a straggling debounced result can never flash stale
    /// rows, and a cwd switch mid-search (the chip's `pick(_:)`) can never
    /// show another directory's files. `[]` while no mention is open, still
    /// loading, or failed — see `isMentionSearchLoading`/`mentionSearchFailed`
    /// for those states. The owner-keying (not instance-local storage) is
    /// what makes the cross-tab bleed bug this replaced structurally
    /// impossible: every composer's slot lives behind its own
    /// `mentionOwnerID`, so one tab's search can never overwrite another's.
    package var mentionCandidates: [FileMentionMatch] {
        guard let mentionQuery else { return [] }
        guard case .success(let cwd, let query, let candidates) = currentMentionResult,
              cwd == effectiveCwd, query == mentionQuery else { return [] }
        return candidates
    }
    /// Whether a search for the *current* `mentionQuery`/`effectiveCwd` is
    /// still in flight (debounce timer running, or the triggered search not
    /// yet settled) — lets the overlay show "Searching…" instead of sitting
    /// blank, distinct from "confirmed zero matches". Tracked VM-locally
    /// (`pendingMentionSearch`, set synchronously by `scheduleMentionSearch`)
    /// rather than from the buffer's own `.loading` state, since that state
    /// only starts once `Circuit.FileMention.search` actually begins running
    /// — after the debounce sleep — while this must cover the debounce window
    /// too.
    package var isMentionSearchLoading: Bool {
        guard let mentionQuery, let pending = pendingMentionSearch else { return false }
        return pending.cwd == effectiveCwd && pending.query == mentionQuery
    }
    /// Whether the search for the *current* `mentionQuery`/`effectiveCwd`
    /// threw (a nonexistent cwd, a `git` failure surfaced as `throws`, …) —
    /// the picker's failure state, distinct from both "still loading" and
    /// "confirmed zero matches". The overlay renders an explicit message for
    /// it (see `ComposerView.mentionOverlay`).
    package var mentionSearchFailed: Bool {
        guard let mentionQuery else { return false }
        guard case .failed(let cwd, let query) = currentMentionResult else { return false }
        return cwd == effectiveCwd && query == mentionQuery
    }
    /// The query text an explicit Esc dismissed — kept closed until the
    /// trailing token changes again (typing further reopens it), so Esc
    /// doesn't get immediately re-triggered by the very next observation.
    private var dismissedMentionQuery: String?
    private var mentionSearchTask: Task<Void, Never>?
    /// Set synchronously by `scheduleMentionSearch` (before the debounce
    /// sleep even starts) and cleared once that search's triggered
    /// search settles — spans exactly the window `isMentionSearchLoading`
    /// must report as loading. A newer `scheduleMentionSearch`/`closeMention`
    /// call simply overwrites/clears it; the settling `Task` only clears it
    /// when it still matches (see that method) so a stale completion can
    /// never clobber a newer in-flight marker.
    private var pendingMentionSearch: (cwd: String, query: String)?
    /// This VM's current slot of the shared `FileMentionState` buffer —
    /// `mentionResultSource(mentionOwnerID)`, defaulting to `.idle` when
    /// nothing has ever been published under this owner yet (a fresh
    /// composer, or a call site that injects no buffer at all).
    private var currentMentionResult: MentionSearchResult {
        mentionResultSource(mentionOwnerID) ?? .idle
    }
    /// Fires `Circuit.FileMention.search` via `dispatch` + the
    /// `awaitBufferCondition` completion wait (generation-guarded) and
    /// returns once it has settled — Void, like every ordinary Circuit port: the result arrives
    /// via `FileMentionState`, read back through `mentionResultSource`, not
    /// through this closure's return value. Injected so this VM never holds a
    /// `Kernel` (see the type's doc comment); defaults to a no-op for call
    /// sites (tests, a composer nobody wires the picker for) that don't need
    /// it.
    private let mentionSearchTrigger: @MainActor (
        _ ownerID: ComposerMentionOwnerID, _ cwd: String, _ query: String
    ) async throws -> Void
    /// Reads this VM's slot of the shared `FileMentionState` buffer —
    /// `kernel.buffer.read(FileMentionState.self).resultsByOwner[ownerID]` at
    /// the real call sites (`GazzoApp`/`SessionsViewModel.composer(for:)`).
    /// `nil` means "nothing published under this owner yet," which
    /// `currentMentionResult` folds into `.idle`.
    private let mentionResultSource: @MainActor (_ ownerID: ComposerMentionOwnerID) -> MentionSearchResult?

    /// Whether `defaultCwd` differs from gazzo's current effective working
    /// directory (`usableWorkingDirectory()`). Fires for a resume composer
    /// whose `defaultCwd` is the session's own stored cwd — and for a start
    /// composer whose settings default directory points elsewhere.
    /// **Purely informational** — it drives the chip's
    /// "you are not standing there" styling and nothing else: a resume
    /// always runs in the session's own cwd (`resumeCwdVerdict` resolves
    /// `.stay` straight to it), so a mismatch here never fails a send.
    package var isCwdMismatched: Bool { defaultCwd != usableWorkingDirectory() }

    /// - Parameters:
    ///   - defaultModel: the picker's default selection, read fresh while the
    ///     picker is untouched (see `modelChoice`) — a brand-new session's
    ///     settings-resolved default (`ModelCatalog.defaultModel(_:)`), or
    ///     (resume) a constant closure over the session's stored model
    ///     (`ModelID.from(cliValue:)` — the prompt tab's default never
    ///     affects a resume).
    ///   - defaultCwd: the baseline directory the `.stay` policy (plain Enter)
    ///     resolves to, and the candidate menu's "current"/first entry, read
    ///     fresh while no explicit pick is pending — a brand-new session's
    ///     settings-resolved default (`defaultWorkingDirectory(_:)`), or
    ///     (resume) a constant closure over the session's own stored cwd
    ///     (making that candidate read as "switch to the session's cwd" per
    ///     the card, with zero extra menu-ordering logic).
    ///   - collectsLaunchOptions: `false` skips the start-only inputs — name
    ///     and the launch-options card (resume — an existing session already
    ///     has whatever name/options it was given; Circuit re-applies its
    ///     persisted options on every resume).
    ///   - toolCatalog: completion candidates for the allowed/disallowed-tools
    ///     fields, read fresh per render — the settings tools tab's injection
    ///     point (see the `toolCatalog` property). Defaults to the builtins.
    ///   - defaultTools: the new-session card's pre-filled allowed/disallowed
    ///     selections, read fresh while unedited — the settings tools tab's
    ///     `defaultAllowedTools`/`defaultDisallowedTools` (start composer
    ///     only; resume leaves the empty default). Defaults to empty.
    ///   - modelCatalog: the picker's effective lineup, read fresh per render
    ///     — the settings models tab's injection point (see the
    ///     `modelCatalog` property). Defaults to the builtin lineup.
    ///   - keymap: which key sends (Enter, or Cmd+Enter with Enter as
    ///     newline), read fresh per keypress — the settings prompt tab's
    ///     injection point (see the `keymap` property). Defaults to
    ///     Enter-sends.
    ///   - allowsArbitraryCwd: `false` restricts the candidate menu to
    ///     `defaultCwd` alone (resume — see the property's doc comment).
    ///   - savedDirectories: the settings prompt tab's "Working Directories"
    ///     list, read fresh per render (the `modelCatalog`/`toolCatalog`
    ///     seam's directory twin) — everything past the first entry
    ///     (`defaultCwd` already covers that one) becomes a `.saved` entry in
    ///     `directoryCandidates`. Defaults to empty (resume composers never
    ///     inject this — `allowsArbitraryCwd == false` returns early anyway).
    ///   - mentionSearchTrigger: fires the `@`-mention picker's search
    ///     (`triggerFileMentionSearch` — `dispatch(Callable.Circuit.FileMention.search, …)`
    ///     + `awaitBufferCondition` at the real call sites) — this VM's
    ///     `mentionOwnerID` is passed as
    ///     the first argument so the callee knows which `FileMentionState`
    ///     slot to publish into. Void — the result is read back via
    ///     `mentionResultSource`, never this closure's return value. Defaults
    ///     to a no-op.
    ///   - mentionResultSource: reads this VM's slot of the shared
    ///     `FileMentionState` buffer (`kernel.buffer.read(FileMentionState.self)
    ///     .resultsByOwner[ownerID]` at the real call sites). Defaults to
    ///     always-`nil` (folds to `.idle`).
    ///   - onSend: the seam — what to do with one collected submission. Start
    ///     mints a `SessionID` and calls `Circuit.Agent.start`; resume
    ///     targets the selected session's `Circuit.Agent.resume` instead.
    ///     `ComposerView`/`ComposerViewModel` never choose between the two.
    package init(
        defaultModel: @escaping @MainActor () -> ModelID,
        defaultCwd: @escaping @MainActor () -> String,
        collectsLaunchOptions: Bool = true,
        allowsArbitraryCwd: Bool = true,
        toolCatalog: @escaping @MainActor () -> [String] = { ToolCatalog.builtin },
        defaultTools: @escaping @MainActor () -> (allowed: [String], disallowed: [String]) = { ([], []) },
        modelCatalog: @escaping @MainActor () -> ModelCatalog.Lineup = { ModelCatalog.builtin },
        keymap: @escaping @MainActor () -> ComposerKeymap = { ComposerKeymap() },
        savedDirectories: @escaping @MainActor () -> [String] = { [] },
        mentionSearchTrigger: @escaping @MainActor (
            _ ownerID: ComposerMentionOwnerID, _ cwd: String, _ query: String
        ) async throws -> Void = { _, _, _ in },
        mentionResultSource: @escaping @MainActor (_ ownerID: ComposerMentionOwnerID) -> MentionSearchResult? = { _ in nil },
        onSend: @escaping (ComposerSubmission) -> Void
    ) {
        self.defaultModelSource = defaultModel
        self.defaultCwdSource = defaultCwd
        self.collectsLaunchOptions = collectsLaunchOptions
        self.allowsArbitraryCwd = allowsArbitraryCwd
        self.toolCatalogSource = toolCatalog
        self.defaultToolsSource = defaultTools
        self.modelCatalogSource = modelCatalog
        self.keymapSource = keymap
        self.savedDirectoriesSource = savedDirectories
        self.mentionSearchTrigger = mentionSearchTrigger
        self.mentionResultSource = mentionResultSource
        self.onSend = onSend
    }

    /// The picker's current selection as a `ModelID` — what `submit` bakes
    /// into the send's `directive.modelOverride`. Catalog picks send the
    /// pinned alias (`claude-opus-4-8`), never a floating tier alias.
    package var effectiveModel: ModelID {
        switch modelChoice {
        case .model(let info): .raw(info.alias)
        case .custom: .raw(rawModelText.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// The candidate menu's contents: current directory, then the settings'
    /// saved directories (past the first, already `defaultCwd`), then recent
    /// directories (deduped against both), then the `.choose` fallback item
    /// (the view opens `NSOpenPanel` for it) — unless `allowsArbitraryCwd ==
    /// false` (resume), in which case `defaultCwd` (the session's own cwd) is
    /// the *only* entry — a binary switch-or-don't prompt, not an open picker.
    package var directoryCandidates: [ComposerCwdCandidate] {
        let saved = savedDirectoriesSource()
        let basePath = defaultCwd

        var items = [ComposerCwdCandidate(
            id: "current:\(basePath)", kind: .current,
            path: basePath, label: basePath
        )]
        guard allowsArbitraryCwd else { return items }

        for dir in saved.dropFirst()
            where dir != basePath && FileManager.default.fileExists(atPath: dir) {
            items.append(ComposerCwdCandidate(
                id: "saved:\(dir)", kind: .saved,
                path: dir, label: dir
            ))
        }
        let savedSet = Set(saved)
        for cwd in recentCwds where !savedSet.contains(cwd) {
            items.append(ComposerCwdCandidate(
                id: "recent:\(cwd)", kind: .recent,
                path: cwd, label: cwd
            ))
        }
        items.append(ComposerCwdCandidate(id: "choose", kind: .choose, path: nil, label: "Choose…"))
        return items
    }

    /// The text field's key handler calls this with the trigger it observed;
    /// the keymap resolves it to either a newline (handled by the caller,
    /// letting the default behavior proceed) or a send kind.
    package func action(for trigger: ComposerTrigger) -> ComposerAction {
        keymap.action(for: trigger)
    }

    /// Plain-Enter-shaped send (whichever trigger the keymap currently maps
    /// to `.stay` — "send without opening the picker"): sends immediately in
    /// the effective cwd — `defaultCwd`, unless a chip pick retargeted the
    /// next send (`pickedCwd` → `cwdPolicy: .switchTo`).
    package func sendStaying() {
        submit()
    }

    /// Open the directory-candidate menu. `.send` (Cmd+Enter, the folder send
    /// button): the pick completes the send. `.select` (the cwd chip): the
    /// pick only retargets the next send — `sendStaying` then carries it.
    package func beginPickingDirectory(intent: ComposerCwdPickIntent = .send) {
        pickIntent = intent
        isDirectoryMenuPresented = true
    }

    /// A candidate menu selection (or a completed `NSOpenPanel` pick):
    /// updates the chip and remembers the directory always; sends only when
    /// the menu was opened with send intent. A select-intent pick (or a
    /// send-intent pick over a still-empty prompt) is *retained* in
    /// `pickedCwd` — never silently dropped.
    ///
    /// **Cwd-mid-mention consistency:** a select-intent pick while the `@`
    /// picker is open changes `effectiveCwd` out from under any candidates
    /// already on screen. `mentionCandidates` already refuses to show a
    /// result whose `cwd` doesn't match `effectiveCwd` (see that property),
    /// so the stale rows vanish the instant this method returns;
    /// re-issuing the search here is what refills them for the *new*
    /// directory instead of leaving the picker sitting empty. The re-issued
    /// search also resets `mentionSelectedIndex` — same as a new-token
    /// keystroke in `promptDidChange` — since the incoming candidates belong
    /// to a different directory than whatever position the user had arrowed
    /// to in the old one; without this, a stray highlighted/confirmed row
    /// could land on a file the user never actually selected.
    package func pick(_ path: String) {
        isDirectoryMenuPresented = false
        pickedCwd = path
        rememberRecentCwd(path)
        if pickIntent == .send {
            submit()
        } else if let mentionQuery {
            mentionSelectedIndex = 0
            scheduleMentionSearch(query: mentionQuery)
        }
    }

    package func cancelPicking() {
        isDirectoryMenuPresented = false
    }

    /// Blank/whitespace-only prompts are a no-op (mirrors the temporary
    /// affordance this replaces).
    package var canSend: Bool {
        !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The cwd policy the next send carries: an explicit pick — chip-select
    /// or Cmd+Enter — always sends `.switchTo(pickedCwd)` (see `pickedCwd`'s
    /// doc comment for why even a pick equal to `defaultCwd` stays explicit);
    /// no pick sends `.stay`.
    package var nextCwdPolicy: CwdPolicy {
        pickedCwd.map(CwdPolicy.switchTo) ?? .stay
    }

    // MARK: - Launch options (collected by NewSessionSetupView)

    /// Commit one tool entry into `allowedTools`/`disallowedTools` — trimmed,
    /// deduped, blank ignored. The card's token fields call this on Enter
    /// and on a completion pick alike. Any edit — add or remove — freezes
    /// the field's current value into its override (see `allowedTools`):
    /// from here on the user's list is authoritative, not the live default.
    package func addTool(_ raw: String, disallowed: Bool = false) {
        let tool = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tool.isEmpty else { return }
        if disallowed {
            var tools = disallowedTools
            guard !tools.contains(tool) else { return }
            tools.append(tool)
            disallowedToolsOverride = tools
        } else {
            var tools = allowedTools
            guard !tools.contains(tool) else { return }
            tools.append(tool)
            allowedToolsOverride = tools
        }
    }

    package func removeTool(_ tool: String, disallowed: Bool = false) {
        if disallowed {
            disallowedToolsOverride = disallowedTools.filter { $0 != tool }
        } else {
            allowedToolsOverride = allowedTools.filter { $0 != tool }
        }
    }

    /// Drives the trigger's edited-badge: whether either field has been
    /// edited (not still the unedited `nil`). The value itself reads from
    /// `allowedTools`/`disallowedTools` (the default-until-edited resolved
    /// value).
    package var hasToolsOverride: Bool {
        allowedToolsOverride != nil || disallowedToolsOverride != nil
    }

    /// The resume composer's call-scoped tools override — `nil` while
    /// `collectsLaunchOptions` (start never overrides: its tools are already
    /// baked into `submission.options`) or while neither field has been
    /// edited this send. Reads the raw overrides directly (not the
    /// default-until-edited-resolved `allowedTools`/`disallowedTools`) so an
    /// untouched field stays `nil` all the way into `ComposerDirective` —
    /// `Compute.Agent.resumePlan` merges each field independently against the
    /// persisted `meta.launchOptions`, so a buffer-derived value must never
    /// ride along for a field the user didn't actually touch.
    private var resumeToolsOverride: ToolsOverride? {
        guard !collectsLaunchOptions else { return nil }
        guard allowedToolsOverride != nil || disallowedToolsOverride != nil else { return nil }
        return ToolsOverride(allowedTools: allowedToolsOverride, disallowedTools: disallowedToolsOverride)
    }

    /// Add one `--add-dir` directory (deduped; blank ignored).
    package func addDirectory(_ path: String) {
        let dir = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dir.isEmpty, !addDirs.contains(dir) else { return }
        addDirs.append(dir)
    }

    package func removeDirectory(_ path: String) {
        addDirs.removeAll { $0 == path }
    }

    /// The card's current state as the DTO one send carries. All-default when
    /// `collectsLaunchOptions == false` (resume) — nothing is ever collected
    /// there. A blank/unparsable budget draft omits the flag rather than
    /// erroring: the field is optional by design.
    package var launchOptions: LaunchOptions {
        guard collectsLaunchOptions else { return LaunchOptions() }
        let trimmedSystemPrompt = systemPromptText.trimmingCharacters(in: .whitespacesAndNewlines)
        return LaunchOptions(
            allowedTools: allowedTools,
            disallowedTools: disallowedTools,
            systemPrompt: trimmedSystemPrompt.isEmpty ? nil : trimmedSystemPrompt,
            replaceSystemPrompt: replaceSystemPrompt,
            addDirs: addDirs,
            permissionMode: permissionModeChoice,
            effort: effortChoice,
            maxBudgetUSD: Double(maxBudgetText.trimmingCharacters(in: .whitespacesAndNewlines))
        )
    }

    private func submit() {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        onSend(ComposerSubmission(
            prompt: trimmedPrompt,
            name: collectsLaunchOptions && !trimmedName.isEmpty ? trimmedName : nil,
            options: launchOptions,
            directive: ComposerDirective(modelOverride: effectiveModel, cwdPolicy: nextCwdPolicy, toolsOverride: resumeToolsOverride)
        ))
        prompt = ""
        name = ""
        pickedCwd = nil
        resetLaunchOptions()
        closeMention()
    }

    // MARK: - `@`-mention picker

    /// Call on every edit to `prompt` (`ComposerView`'s `.onChange`). Derives
    /// the trailing `@`-token (see `Self.trailingMentionQuery`) and opens,
    /// updates, or closes the picker accordingly. A token equal to the one an
    /// explicit Esc just dismissed (`dismissedMentionQuery`) stays closed —
    /// dismissal only lifts once the user types past it.
    package func promptDidChange() {
        guard let query = Self.trailingMentionQuery(in: prompt) else {
            dismissedMentionQuery = nil
            closeMention()
            return
        }
        guard query != dismissedMentionQuery else { return }
        let isNewToken = mentionQuery != query
        mentionQuery = query
        if isNewToken { mentionSelectedIndex = 0 }
        scheduleMentionSearch(query: query)
    }

    /// Esc: close the picker without touching the prompt text, and remember
    /// the query it closed on (see `promptDidChange`).
    package func cancelMention() {
        dismissedMentionQuery = mentionQuery
        closeMention()
    }

    /// ↑/↓ while the picker is open — wraps at both ends. A no-op with no
    /// candidates (nothing to move onto).
    package func moveMentionSelection(by delta: Int) {
        let count = mentionCandidates.count
        guard isMentionActive, count > 0 else { return }
        mentionSelectedIndex = ((mentionSelectedIndex + delta) % count + count) % count
    }

    /// Whether a plain (no-modifier) Enter keypress should confirm the
    /// mention picker instead of falling through to the composer's ordinary
    /// send/newline decision. Gated on the picker being open **and** having
    /// at least one candidate, for two reasons: (1) Shift+Enter must always
    /// insert a newline (the composer's own invariant) and Cmd+Enter must
    /// always run its own flow, never get hijacked into a mention confirm
    /// merely because the picker happens to be open — modifier gating stays
    /// the caller's job (`ComposerView` already classifies the modifiers into
    /// a `ComposerTrigger`; only the *plain* `.enter` trigger should consult
    /// this property). (2) A plain Enter over a zero-candidate query must
    /// fall through to the normal send decision rather than calling
    /// `confirmMention()`, which would find nothing to insert and just close
    /// the picker — consuming the keypress with neither a send nor a
    /// newline, silently. Gating on a non-empty `mentionCandidates` here is
    /// what makes that case fall through instead.
    ///
    /// **Not** consulted by Tab (see `confirmOrCancelMention()`): unlike
    /// Enter, Tab has no other meaning inside the composer, so it always
    /// consumes the keypress while the picker is open — this property only
    /// decides *which* of the two things Tab does (confirm vs. close), never
    /// whether it should fall through to AppKit's own focus navigation.
    package var mentionHasConfirmableCandidate: Bool {
        isMentionActive && !mentionCandidates.isEmpty
    }

    /// The Return key's whole decision for a classified `trigger` — see
    /// `ComposerReturnAction`'s doc comment. `ComposerView.handleReturn` only
    /// classifies modifiers into the trigger and translates the result into a
    /// `KeyPress.Result`; this is the actual decision, kept here so it is
    /// testable without SwiftUI.
    package func returnAction(for trigger: ComposerTrigger) -> ComposerReturnAction {
        if trigger == .enter, mentionHasConfirmableCandidate {
            return .confirmMention
        }
        return .keymap(action(for: trigger))
    }

    /// Enter/Tab, or a candidate row click (`explicit`): replace the trailing
    /// `@query` span with the picked path (quoted if it contains a space) + a
    /// trailing space, and close the picker. No candidates (yet, or a
    /// zero-result query) closes the picker without touching the prompt.
    package func confirmMention(_ explicit: FileMentionMatch? = nil) {
        guard mentionQuery != nil else { return }
        let picked = explicit ?? {
            let candidates = mentionCandidates
            return candidates.indices.contains(mentionSelectedIndex) ? candidates[mentionSelectedIndex] : candidates.first
        }()
        guard let picked, let atIndex = prompt.lastIndex(of: "@") else {
            closeMention()
            return
        }
        prompt.replaceSubrange(atIndex..., with: Self.formattedMention(for: picked) + " ")
        closeMention()
    }

    /// Tab's whole decision while the picker is open (`ComposerView`'s
    /// `.onKeyPress(.tab)` gates on `isMentionActive` alone and always calls
    /// this, kept here for the same testability-without-SwiftUI reason as
    /// `returnAction`): confirm the highlighted candidate when one exists,
    /// otherwise close the picker exactly like Escape (`cancelMention()`) —
    /// never fall through to AppKit's ordinary Tab focus-navigation.
    ///
    /// **Why the key handler must not gate on `mentionHasConfirmableCandidate`
    /// itself:** doing so would let Tab over zero candidates or a
    /// still-loading search return `.ignored`, letting AppKit's default Tab
    /// handling steal focus out from under the still-open mention overlay —
    /// leaving it stranded with no keyboard affordance (arrow keys/Escape
    /// would no longer reach it once focus moved). Unlike Enter, Tab has no
    /// competing "send"/"newline" meaning to preserve, so it is always safe
    /// to consume it for as long as `isMentionActive` holds.
    package func confirmOrCancelMention() {
        if mentionHasConfirmableCandidate {
            confirmMention()
        } else {
            cancelMention()
        }
    }

    private func closeMention() {
        mentionQuery = nil
        mentionSelectedIndex = 0
        mentionSearchTask?.cancel()
        mentionSearchTask = nil
        pendingMentionSearch = nil
    }

    /// Debounced (~300ms) call of the injected `mentionSearchTrigger` —
    /// cancels any still-pending search for a previous keystroke (or a
    /// previous cwd, see `pick(_:)`) first, so only the latest query per idle
    /// window ever reaches `Circuit.FileMention.search`. `pendingMentionSearch`
    /// is set synchronously (before the debounce sleep even starts) so
    /// `isMentionSearchLoading` reports true for the whole debounce+call
    /// window; the trigger itself publishes `.loading`/`.success`/`.failed`
    /// into the shared `FileMentionState` buffer under this VM's
    /// `mentionOwnerID` (never a value this closure returns), which is what
    /// makes the old cross-tab bleed bug structurally impossible now (see
    /// `mentionOwnerID`'s doc comment) — owner-keying, not instance-local
    /// storage. The post-await cancellation check guards the debounce sleep;
    /// the completion-clearing check guards the trigger call itself — either
    /// one racing a *newer* `scheduleMentionSearch`/`closeMention` call must
    /// lose, since `Task.cancel()` doesn't interrupt an in-flight `await` on
    /// its own. The trigger's `throws` is swallowed here via `try?`
    /// deliberately: a failing search still lands in the buffer as `.failed`
    /// (see `Circuit.searchFileMentions`'s catch), which `mentionSearchFailed`
    /// exposes for the overlay — this `Task` only needs to know the round
    /// trip settled, not why.
    private func scheduleMentionSearch(query: String) {
        mentionSearchTask?.cancel()
        let cwd = effectiveCwd
        let ownerID = mentionOwnerID
        pendingMentionSearch = (cwd: cwd, query: query)
        mentionSearchTask = Task { [weak self, mentionSearchTrigger] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            try? await mentionSearchTrigger(ownerID, cwd, query)
            guard !Task.isCancelled else { return }
            if let self, let pending = self.pendingMentionSearch, pending.cwd == cwd, pending.query == query {
                self.pendingMentionSearch = nil
            }
        }
    }

    /// The mention query implied by the prompt's *trailing* `@`-token: the
    /// text after the last `@` that (a) is at the very start of the prompt or
    /// preceded by whitespace/newline (a bare `@` mid-word, e.g. an email-ish
    /// string, never triggers), and (b) contains no whitespace itself (a
    /// space after the token closes it — the confirm-or-cancel boundary).
    /// `nil` when no such open token exists. This approximates "the token
    /// before the caret" as "the token at the end of the text" — see
    /// `mentionQuery`'s doc comment for the scope this deliberately trades
    /// off (no `NSTextView` caret tracking through SwiftUI's `TextEditor`).
    static func trailingMentionQuery(in text: String) -> String? {
        guard let atIndex = text.lastIndex(of: "@") else { return nil }
        if atIndex != text.startIndex {
            let precedingIndex = text.index(before: atIndex)
            guard text[precedingIndex].isWhitespace || text[precedingIndex].isNewline else { return nil }
        }
        let candidate = text[text.index(after: atIndex)...]
        guard !candidate.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        return String(candidate)
    }

    /// `@path` — or `@"path with a space"` when the relative path contains
    /// one; a directory gets a trailing `/` so the inserted mention visibly
    /// reads as "browse into" rather than "this exact file". Always a
    /// cwd-relative path (never absolute), per the card.
    private static func formattedMention(for match: FileMentionMatch) -> String {
        var path = match.file.relativePath
        if match.file.isDirectory { path += "/" }
        return path.contains(" ") ? "@\"\(path)\"" : "@\(path)"
    }

    /// Back to all-default after a send: the new-session tab the card was
    /// filled in for has just become a live session; the next new session
    /// starts from a clean card (mirroring how prompt/name/pickedCwd reset).
    /// For the tool fields "clean" means the injected defaults again — the
    /// overrides drop to `nil`, not to `[]`, so every new session's card is
    /// consistently pre-filled from the settings.
    private func resetLaunchOptions() {
        allowedToolsOverride = nil
        disallowedToolsOverride = nil
        systemPromptText = ""
        replaceSystemPrompt = false
        addDirs = []
        permissionModeChoice = nil
        effortChoice = nil
        maxBudgetText = ""
    }

    private func rememberRecentCwd(_ path: String) {
        recentCwds.removeAll { $0 == path }
        recentCwds.insert(path, at: 0)
        if recentCwds.count > Self.recentCwdsCap {
            recentCwds.removeLast(recentCwds.count - Self.recentCwdsCap)
        }
    }
}
