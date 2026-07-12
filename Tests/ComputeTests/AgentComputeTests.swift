import Foundation
import Testing
import Contract
import Compute

// MARK: - AgentCompute — the saga plans (cwd/model decisions + compositions)
//
// `startCwd`/`resumeCwdVerdict`/`effectiveModel`/`startMeta`/`resumedMeta` are
// private helpers; their guarantees are asserted through the plan Returns —
// the same observable surface the saga pipes flow. The mechanics (spawn,
// divert into the shared loop) are exercised by an integration smoke test,
// not here. What IS gazzo's to guarantee as a pure composition is: which cwd
// a run actually spawns in (start: the picked directory is authoritative;
// resume: the session's own stored cwd, always), which model, what the
// persisted record looks like after each saga, and what the ready
// `SpawnSpec` carries.

private let compute = AgentCompute()

private func startPayload(
    name: String? = nil,
    labels: [String] = [],
    model: ModelID = .haiku,
    cwd: String = "/Users/s-age/default",
    options: LaunchOptions = LaunchOptions(),
    directive: ComposerDirective = ComposerDirective()
) -> StartAgentPayload {
    StartAgentPayload(
        sessionID: "s-1", prompt: "do it", name: name, labels: labels,
        model: model, cwd: cwd, options: options, directive: directive
    )
}

private func resumePayload(
    meta: SessionMeta,
    directive: ComposerDirective = ComposerDirective(),
    appendLabels: [String] = []
) -> ResumePlanComputePayload {
    ResumePlanComputePayload(
        meta: meta, instruction: "follow up", directive: directive, appendLabels: appendLabels
    )
}

// MARK: - resumePlan cwd verdict — a resume always runs in the session's own cwd

@Test func aResumeAlwaysSpawnsInTheSessionsStoredCwd() throws {
    // `.stay` (plain Enter, no pick) resolves to the session's stored cwd —
    // NEVER the app process's own working directory (the repo dir under
    // `swift run`, DerivedData/Build/Products/Debug under Xcode).
    let meta = SessionMeta(id: "s-1", model: "opus", cwd: "/Users/s-age/project")
    let plan = try compute.resumePlan(resumePayload(meta: meta))
    #expect(plan.spec.cwd == "/Users/s-age/project")
}

@Test func switchToTheSessionsOwnCwdSucceeds() throws {
    // The only `.switchTo` a resume accepts is the session's own cwd
    // (Claude Code's --resume is itself cwd-scoped — see the port doc);
    // the restricted resume composer only ever offers it.
    let meta = SessionMeta(id: "s-1", model: "opus", cwd: "/Users/s-age/project")
    let plan = try compute.resumePlan(
        resumePayload(meta: meta, directive: ComposerDirective(cwdPolicy: .switchTo("/Users/s-age/project")))
    )
    #expect(plan.spec.cwd == "/Users/s-age/project")
}

@Test func switchToAnyOtherPathThrowsCwdMismatchEvenThoughItsAPick() {
    // A `.switchTo` naming a directory that isn't the session's own cwd
    // would hit the CLI's "No conversation found with session ID" failure —
    // reject it before spawning a doomed-to-fail process.
    let meta = SessionMeta(id: "s-1", model: "opus", cwd: "/Users/s-age/project")
    #expect(throws: CwdMismatchError.self) {
        try compute.resumePlan(
            resumePayload(meta: meta, directive: ComposerDirective(cwdPolicy: .switchTo("/Users/s-age/somewhere-else")))
        )
    }
}

@Test func cwdMismatchErrorCarriesTheSessionCwdAndTheRejectedPick() {
    let meta = SessionMeta(id: "s-1", model: "opus", cwd: "/Users/s-age/project")
    do {
        _ = try compute.resumePlan(
            resumePayload(meta: meta, directive: ComposerDirective(cwdPolicy: .switchTo("/Users/s-age/somewhere-else")))
        )
        Issue.record("expected resumePlan to throw CwdMismatchError")
    } catch let error as CwdMismatchError {
        #expect(error.sessionCwd == "/Users/s-age/project")
        #expect(error.effectiveCwd == "/Users/s-age/somewhere-else")
    } catch {
        Issue.record("unexpected error: \(error)")
    }
}

// MARK: - startPlan cwd — the picked directory is authoritative

@Test func aStartWithAnExplicitPickSpawnsInThePickedDirectory() {
    // The chip-select / Cmd+Enter / NSOpenPanel flows all send `.switchTo` —
    // the pick IS the spawn cwd AND the persisted cwd every later resume is
    // scoped to (the plan's meta carries the same resolved value).
    let plan = compute.startPlan(startPayload(
        cwd: "/Users/s-age/anywhere",
        directive: ComposerDirective(cwdPolicy: .switchTo("/Users/s-age/picked"))
    ))
    #expect(plan.spec.cwd == "/Users/s-age/picked")
    #expect(plan.meta.cwd == "/Users/s-age/picked")
}

@Test func aStartWithoutAPickSpawnsInTheComposersDefaultCwd() {
    #expect(compute.startPlan(startPayload(cwd: "/Users/s-age/default")).spec.cwd == "/Users/s-age/default")
}

// MARK: - effective model (through the plans)

@Test func aResumeWritesTheEffectiveModelBackToMeta() throws {
    let meta = SessionMeta(id: "s-1", model: "opus", cwd: "/x")
    let plan = try compute.resumePlan(
        resumePayload(meta: meta, directive: ComposerDirective(modelOverride: .haiku))
    )
    #expect(plan.spec.model == .haiku)
    // The override is persisted as the new baseline — the next resume
    // defaults to haiku unless overridden again.
    #expect(plan.meta.model == ModelID.haiku.cliValue)
}

@Test func aResumeFallsBackToTheStoredModelWhenNoOverrideIsRequested() throws {
    let plan = try compute.resumePlan(
        resumePayload(meta: SessionMeta(id: "s-1", model: "opus", cwd: "/x"))
    )
    #expect(plan.spec.model == .opus)
    // A stored value outside the three named aliases round-trips as .raw,
    // never lossily coerced (ModelID.from(cliValue:)).
    let raw = try compute.resumePlan(
        resumePayload(meta: SessionMeta(id: "s-1", model: "claude-opus-4-20250514", cwd: "/x"))
    )
    #expect(raw.spec.model == .raw("claude-opus-4-20250514"))
}

@Test func aResumeDefaultsToHaikuWhenBothModelsAreUnknown() throws {
    let plan = try compute.resumePlan(
        resumePayload(meta: SessionMeta(id: "s-1", model: nil, cwd: "/x"))
    )
    #expect(plan.spec.model == .haiku)
    // nil → haiku is intentional: haiku is the model actually used for this
    // spawn, and "record the model that was used" wins over preserving nil.
    // Old records with no stored model get canonicalized on first resume.
    #expect(plan.meta.model == ModelID.haiku.cliValue)
}

@Test func resumePlanPersistsTheStoredModelUnchangedWhenNoOverrideIsRequested() throws {
    // Without an override, resume doesn't change the value (a write-back
    // always happens, but it just writes back the same effective model that
    // was already stored).
    let plan = try compute.resumePlan(
        resumePayload(meta: SessionMeta(id: "s-1", model: "opus", cwd: "/x"))
    )
    #expect(plan.meta.model == "opus")
}

@Test func sequentialResumesEachCarryForwardThePreviousOverrideAsTheNewBaseline() throws {
    let meta = SessionMeta(id: "s-1", model: "opus", cwd: "/x")
    let firstResume = try compute.resumePlan(
        resumePayload(meta: meta, directive: ComposerDirective(modelOverride: .haiku))
    )
    // Confirms the first override (haiku) carries forward as the baseline
    // for the second resume.
    let secondResume = try compute.resumePlan(resumePayload(meta: firstResume.meta))
    #expect(secondResume.spec.model == .haiku)
    #expect(secondResume.meta.model == ModelID.haiku.cliValue)
}

@Test func aStartsOverrideWinsAndIsAlsoWhatTheRecordPersists() {
    // Both start and resume persist the *effective* model — the record's
    // model IS this run's model (start: override over the payload default;
    // resume: override over the stored baseline).
    let plan = compute.startPlan(startPayload(
        model: .opus, directive: ComposerDirective(modelOverride: .haiku)
    ))
    #expect(plan.spec.model == .haiku)
    #expect(plan.meta.model == ModelID.haiku.cliValue)
}

// MARK: - resumePlan meta — append-if-absent labels, lastResumedAt bump

@Test func resumePlanAppendsOnlyAbsentLabelsAndBumpsLastResumedAt() throws {
    let meta = SessionMeta(id: "s-1", labels: ["existing"], model: "opus", cwd: "/x")
    let plan = try compute.resumePlan(
        resumePayload(meta: meta, appendLabels: ["existing", "fresh"])
    )
    // Re-resuming with an already-present label must not pile up copies.
    #expect(plan.meta.labels == ["existing", "fresh"])
    #expect(plan.meta.lastResumedAt != nil)
    #expect(plan.meta.id == meta.id)
}

// MARK: - startPlan meta — blank name → nil, all-default options → nil

@Test func startPlanTrimsTheNameAndPersistsBlankAsNil() {
    let plan = compute.startPlan(startPayload(name: "   "))
    #expect(plan.meta.name == nil)
    // All-default options persist as nil, so records with and without the
    // setup card touched read identically on disk.
    #expect(plan.meta.launchOptions == nil)
    #expect(plan.meta.model == ModelID.haiku.cliValue)
    #expect(plan.meta.lastResumedAt != nil)
}

@Test func startPlanKeepsATrimmedNonBlankName() {
    #expect(compute.startPlan(startPayload(name: "  named  ")).meta.name == "named")
}

@Test func startPlanMetaIdMatchesThePayloadsSessionID() {
    // `Circuit.Agent.start` keys `ActiveRunsState`/`StreamCursor` off the
    // payload's own sessionID, never `plan.meta.id` — pin the equality here
    // so a future edit to `startPlan` can't silently let them diverge.
    let payload = startPayload()
    #expect(compute.startPlan(payload).meta.id == payload.sessionID)
}

// MARK: - The ready SpawnSpec + the optimistic turns

@Test func startPlanSpecCarriesTheModeThePromptAndThePayloadsOptions() {
    let options = LaunchOptions(allowedTools: ["Bash(git *)"])
    let plan = compute.startPlan(startPayload(options: options))
    #expect(plan.spec.mode == .start(sessionID: "s-1"))
    #expect(plan.spec.prompt == "do it")
    #expect(plan.spec.options == options)
    // The seed is the sender's own instruction — the own-instruction
    // visibility fix rides on the plan.
    #expect(plan.seed.map(\.role) == [.user])
    #expect(plan.seed.first?.text == "do it")
}

@Test func resumePlanSpecReAppliesTheRecordsPersistedLaunchOptions() throws {
    // The CLI flags are per-invocation — without this every resume would
    // silently drop the allowed-tools/system-prompt/… the session was
    // started with (the launchOptions regression).
    let options = LaunchOptions(allowedTools: ["Bash(git *)"], systemPrompt: "be terse")
    var meta = SessionMeta(id: "s-1", model: "opus", cwd: "/x")
    meta.launchOptions = options
    let plan = try compute.resumePlan(resumePayload(meta: meta))
    #expect(plan.spec.mode == .resume(sessionID: "s-1"))
    #expect(plan.spec.options == options)
    // The follow-up turn is the instruction, as a user turn.
    #expect(plan.followUp.role == .user)
    #expect(plan.followUp.text == "follow up")
}

@Test func resumePlanSpecDefaultsOptionsWhenTheRecordHasNone() throws {
    let plan = try compute.resumePlan(
        resumePayload(meta: SessionMeta(id: "s-1", model: "opus", cwd: "/x"))
    )
    #expect(plan.spec.options == LaunchOptions())
}

// MARK: - resumePlan tools override (re-specifying allowed-tools on resume) — call-scoped, never persisted

@Test func resumePlanWithNoToolsOverrideBehavesExactlyAsBefore() throws {
    let options = LaunchOptions(allowedTools: ["Bash(git *)"], disallowedTools: ["WebSearch"])
    var meta = SessionMeta(id: "s-1", model: "opus", cwd: "/x")
    meta.launchOptions = options
    let plan = try compute.resumePlan(resumePayload(meta: meta))
    #expect(plan.spec.options == options)
    // The persisted record itself is untouched by the (absent) override.
    #expect(plan.meta.launchOptions == options)
}

@Test func resumePlanOverridingOnlyAllowedToolsLeavesDisallowedAtThePersistedValue() throws {
    let options = LaunchOptions(allowedTools: ["Bash(git *)"], disallowedTools: ["WebSearch"])
    var meta = SessionMeta(id: "s-1", model: "opus", cwd: "/x")
    meta.launchOptions = options
    let plan = try compute.resumePlan(
        resumePayload(meta: meta, directive: ComposerDirective(toolsOverride: ToolsOverride(allowedTools: ["Edit"])))
    )
    #expect(plan.spec.options.allowedTools == ["Edit"])
    #expect(plan.spec.options.disallowedTools == ["WebSearch"])
    // The override never writes back to the persisted record.
    #expect(plan.meta.launchOptions == options)
}

@Test func resumePlanOverridingBothFieldsToEmptyClearsToolsForThisSpawnOnly() throws {
    let options = LaunchOptions(allowedTools: ["Bash(git *)"], disallowedTools: ["WebSearch"])
    var meta = SessionMeta(id: "s-1", model: "opus", cwd: "/x")
    meta.launchOptions = options
    let plan = try compute.resumePlan(
        resumePayload(
            meta: meta,
            directive: ComposerDirective(toolsOverride: ToolsOverride(allowedTools: [], disallowedTools: []))
        )
    )
    #expect(plan.spec.options.allowedTools == [])
    #expect(plan.spec.options.disallowedTools == [])
    // Still evaporates — the persisted record keeps its original tools.
    #expect(plan.meta.launchOptions == options)
}

@Test func resumePlanToolsOverrideNeverTouchesOtherLaunchOptionFields() throws {
    let options = LaunchOptions(
        allowedTools: ["Bash(git *)"],
        systemPrompt: "be terse",
        replaceSystemPrompt: true,
        addDirs: ["/extra"],
        permissionMode: .plan,
        effort: .high,
        maxBudgetUSD: 5.0
    )
    var meta = SessionMeta(id: "s-1", model: "opus", cwd: "/x")
    meta.launchOptions = options
    let plan = try compute.resumePlan(
        resumePayload(meta: meta, directive: ComposerDirective(toolsOverride: ToolsOverride(allowedTools: ["Edit"])))
    )
    #expect(plan.spec.options.systemPrompt == "be terse")
    #expect(plan.spec.options.replaceSystemPrompt == true)
    #expect(plan.spec.options.addDirs == ["/extra"])
    #expect(plan.spec.options.permissionMode == .plan)
    #expect(plan.spec.options.effort == .high)
    #expect(plan.spec.options.maxBudgetUSD == 5.0)
}
