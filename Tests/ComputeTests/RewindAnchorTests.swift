import Foundation
import Testing
import Contract
import Compute

// MARK: - Compute.Agent.rewindPlan — the fork-point rule
//
// The anchor decision folded into the plan: rewinding an edited user turn
// means "keep everything strictly before it" — the anchor is the last
// assistant turn preceding it, observable on the plan as the spec's `.fork`
// mode (whose `resumeAt` uuid is what `--resume-session-at` addresses,
// inclusive) and the seed prefix (up to and including the anchor, plus the
// edited instruction as the optimistic user turn). The degenerate cases are
// typed errors — never a silent whole-history fork — and the anchor-less
// first-instruction edit degenerates to a plain `.start` under the new id.

private let compute = AgentCompute()

private let source = SessionMeta(id: "s", model: "opus", cwd: "/src")

private func userTurn(_ text: String) -> Turn {
    Turn(role: .user, text: text)
}

private func assistantTurn(_ text: String, uuid: String? = nil) -> Turn {
    Turn(role: .assistant, text: text, sourceUUID: uuid)
}

private func plan(_ turns: [Turn], editedTurnID: UUID) throws -> RewindPlan {
    try compute.rewindPlan(RewindPlanComputePayload(
        source: source, turns: turns, newSessionID: "fork",
        editedTurnID: editedTurnID, instruction: "edited instruction"
    ))
}

@Test func editingAFollowUpAnchorsAtThePrecedingAssistantTurn() throws {
    let turns = [
        userTurn("first ask"),
        assistantTurn("first answer", uuid: "uuid-1"),
        userTurn("follow-up being edited"),
        assistantTurn("follow-up answer", uuid: "uuid-2"),
    ]
    let plan = try plan(turns, editedTurnID: turns[2].id)
    #expect(plan.spec.mode == .fork(sourceSessionID: "s", sessionID: "fork", resumeAt: "uuid-1"))
    // The seed inherits up to and including the anchor, then re-asks the
    // edited instruction as the optimistic user turn.
    #expect(plan.seed.count == 3)
    #expect(Array(plan.seed.prefix(2)) == Array(turns.prefix(2)))
    #expect(plan.seed.last?.role == .user)
    #expect(plan.seed.last?.text == "edited instruction")
}

@Test func theAnchorIsTheLastPrecedingAssistantTurnNotTheFirst() throws {
    // Two assistant turns before the edited instruction (text + tool_use
    // render as separate turns): the fork must keep BOTH — anchoring at the
    // earlier one would silently drop the later.
    let turns = [
        userTurn("ask"),
        assistantTurn("thinking out loud", uuid: "uuid-early"),
        assistantTurn("the actual answer", uuid: "uuid-late"),
        userTurn("edited"),
    ]
    let plan = try plan(turns, editedTurnID: turns[3].id)
    #expect(plan.spec.mode == .fork(sourceSessionID: "s", sessionID: "fork", resumeAt: "uuid-late"))
    #expect(Array(plan.seed.prefix(3)) == Array(turns.prefix(3)))
}

@Test func editingTheFirstInstructionDegeneratesToAFreshStart() throws {
    let turns = [
        userTurn("the very first ask"),
        assistantTurn("answer", uuid: "uuid-1"),
    ]
    let plan = try plan(turns, editedTurnID: turns[0].id)
    #expect(plan.spec.mode == .start(sessionID: "fork"))
    // Nothing to inherit — the seed is the edited instruction alone.
    #expect(plan.seed.map(\.text) == ["edited instruction"])
}

@Test func onlyUserTurnsPrecedingTheEditStillCountAsFresh() throws {
    // Tag-shaped meta user turns (a /clear echo) before the real first
    // instruction: still nothing to inherit.
    let turns = [
        userTurn("<command-name>/clear</command-name>"),
        userTurn("the real first ask"),
        assistantTurn("answer", uuid: "uuid-1"),
    ]
    #expect(try plan(turns, editedTurnID: turns[1].id).spec.mode == .start(sessionID: "fork"))
}

@Test func aPrecedingAssistantTurnWithoutAUUIDRefusesInsteadOfForkingWholeHistory() {
    let turns = [
        userTurn("ask"),
        assistantTurn("answer from a uuid-less record"),
        userTurn("edited"),
    ]
    #expect(throws: RewindAnchorMissingError.self) {
        try plan(turns, editedTurnID: turns[2].id)
    }
}

@Test func anUnknownEditedTurnIDIsATypedError() {
    let turns = [userTurn("ask"), assistantTurn("answer", uuid: "u")]
    #expect(throws: RewindTurnNotFoundError.self) {
        try plan(turns, editedTurnID: UUID())
    }
}

@Test func namingAnAssistantTurnIsATypedErrorNotAnAnchor() {
    // The affordance only exists on user turns, but the payload is data —
    // a drifted id must not fork at an arbitrary assistant position.
    let turns = [userTurn("ask"), assistantTurn("answer", uuid: "u")]
    #expect(throws: RewindTurnNotFoundError.self) {
        try plan(turns, editedTurnID: turns[1].id)
    }
}

// MARK: - rewindPlan meta — unnamed, source's cwd/model/options inherited

@Test func rewindPlanInheritsTheSourcesCwdModelAndLaunchOptions() throws {
    let options = LaunchOptions(allowedTools: ["Bash(git *)"])
    var withOptions = source
    withOptions.launchOptions = options
    let turns = [userTurn("ask"), assistantTurn("answer", uuid: "u"), userTurn("edited")]
    let newSessionID = "fork"
    let plan = try compute.rewindPlan(RewindPlanComputePayload(
        source: withOptions, turns: turns, newSessionID: newSessionID,
        editedTurnID: turns[2].id, instruction: "edited instruction"
    ))
    // `Circuit.Agent.rewind`/the stop saga key off `payload.newSessionID`, not
    // `plan.meta.id` — pin the equality against the actual constructor
    // argument, not a second hardcoded literal.
    #expect(plan.meta.id == newSessionID)
    // Unnamed + fresh labels: the sidebar title falls back to the edited
    // instruction; the fork is a new session, not a copy of the record.
    #expect(plan.meta.name == nil)
    #expect(plan.meta.labels.isEmpty)
    #expect(plan.meta.cwd == "/src")
    #expect(plan.meta.launchOptions == options)
    #expect(plan.meta.lastResumedAt != nil)
    // The spec spawns in the source's cwd with the persisted options
    // re-applied — a fork continues that conversation.
    #expect(plan.spec.cwd == "/src")
    #expect(plan.spec.options == options)
}

// MARK: - Compute.Agent.reconciledMeta — the init-reconcile composition

@Test func reconciledMetaRebuildsTheMintedRecordUnderTheReportedID() {
    let launchOptions = LaunchOptions(allowedTools: ["Bash(git *)"], systemPrompt: "be terse")
    let minted = SessionMeta(
        id: "minted",
        name: "named",
        labels: ["l"],
        model: "opus",
        cwd: "/x",
        launchOptions: launchOptions
    )
    let reconciled = compute.reconciledMeta(
        ReconciledMetaComputePayload(reportedID: "reported", mintedID: "minted", managed: [minted])
    )
    #expect(reconciled?.id == "reported")
    #expect(reconciled?.name == "named")
    #expect(reconciled?.labels == ["l"])
    #expect(reconciled?.model == "opus")
    #expect(reconciled?.cwd == "/x")
    #expect(reconciled?.launchOptions == launchOptions)
}

@Test func anAbsentMintedRecordReconcilesToNothing() {
    #expect(compute.reconciledMeta(
        ReconciledMetaComputePayload(reportedID: "reported", mintedID: "minted", managed: [])
    ) == nil)
}
