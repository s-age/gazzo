import Foundation
import Testing
import Contract

// MARK: - ConversationState.applyOlderPage / applyDigest (state methods)
//
// The windowing pipelines' multi-key mutations, named as Contract state
// methods (arch-circuit: multi-step in-place transitions become mutating
// methods on the state type, keeping the `.effect` closure to one line).
// Kernel-free — the invariants are the methods' own, not the pipelines'.

private let statDate = Date(timeIntervalSince1970: 1_750_000_000)

private func fileRef() -> SessionFileRef {
    SessionFileRef(id: "s", path: "/tmp/s.jsonl", modifiedAt: statDate)
}

private func stamp() -> IndexStamp {
    IndexStamp(size: 1_024, modifiedAt: statDate)
}

private func slices(_ count: Int) -> [TurnSlice] {
    (0..<count).map { TurnSlice(lines: [ByteRange(offset: Int64($0), length: 1)]) }
}

private func digest(window: [Turn] = [], older: [TurnSlice] = []) -> ConversationDigest {
    ConversationDigest(
        ref: fileRef(),
        stamp: stamp(),
        window: window,
        older: older,
        aggregate: ConversationAggregate(apiCallCount: 3)
    )
}

// MARK: - applyOlderPage

@Test func applyOlderPagePrependsShrinksOlderAndClearsTheFlag() {
    let existing = Turn(role: .user, text: "newest")
    let paged = [Turn(role: .user, text: "older-1"), Turn(role: .assistant, text: "older-2")]
    var state = ConversationState(
        turns: ["s": [existing]],
        older: ["s": slices(5)],
        isLoadingOlder: ["s"]
    )
    state.applyOlderPage(OlderTurnsParsed(sessionID: "s", consumedSlices: 2, turns: paged))
    // Prepend — the page is older than the window, so it lands in front.
    #expect(state.turns["s"]?.map(\.text) == ["older-1", "older-2", "newest"])
    // The consumed slices come off older's tail (the page WAS that tail).
    #expect(state.older["s"] == Array(slices(5).prefix(3)))
    #expect(state.isLoadingOlder.isEmpty)
}

@Test func applyOlderPageCapsTheShrinkAtWhatRemains() {
    // A concurrent re-digest may have replaced the index with a shorter one —
    // the shrink must never over-remove (removeLast past count would trap).
    var state = ConversationState(older: ["s": slices(1)], isLoadingOlder: ["s"])
    state.applyOlderPage(OlderTurnsParsed(sessionID: "s", consumedSlices: 3, turns: []))
    #expect(state.older["s"] == [])
    #expect(state.isLoadingOlder.isEmpty)
}

@Test func applyOlderPageTouchesOnlyItsOwnSessionKey() {
    var state = ConversationState(
        turns: ["other": [Turn(role: .user, text: "untouched")]],
        older: ["other": slices(2)],
        isLoadingOlder: ["s", "other"]
    )
    state.applyOlderPage(OlderTurnsParsed(sessionID: "s", consumedSlices: 0, turns: [Turn(role: .user, text: "t")]))
    #expect(state.turns["other"]?.map(\.text) == ["untouched"])
    #expect(state.older["other"] == slices(2))
    #expect(state.isLoadingOlder == ["other"])
}

// MARK: - applyDigest

@Test func applyDigestWritesEveryWindowKeyInOneMutation() {
    let window = [Turn(role: .user, text: "w")]
    var state = ConversationState(
        turns: ["s": [Turn(role: .user, text: "stale")]],
        status: ["s": .done(nil)],
        isLoadingOlder: ["s"]
    )
    let landed = digest(window: window, older: slices(2))
    state.applyDigest(landed, for: "s")
    #expect(state.turns["s"]?.map(\.text) == ["w"])
    #expect(state.older["s"] == slices(2))
    #expect(state.aggregate["s"] == landed.aggregate)
    #expect(state.indexedRef["s"] == IndexedHistoryRef(ref: landed.ref, stamp: landed.stamp))
    // A fresh index voids any in-flight page's claim.
    #expect(state.isLoadingOlder.isEmpty)
}

@Test func applyDigestNeverClobbersAStreamingSession() {
    // The live loop may claim the key between the pipeline's verdict and the
    // final mutate — the re-check must be atomic INSIDE the mutation, which
    // is exactly what this method fixes in place.
    let live = [Turn(role: .user, text: "live")]
    var state = ConversationState(turns: ["s": live], status: ["s": .streaming])
    state.applyDigest(digest(window: [Turn(role: .user, text: "stale")]), for: "s")
    #expect(state.turns["s"]?.map(\.text) == ["live"])
    #expect(state.older["s"] == nil)
    #expect(state.aggregate["s"] == nil)
    #expect(state.indexedRef["s"] == nil)
}

// MARK: - ConversationState.settle (the terminal invariant)

@Test func settleWritesAFinalStatusOverStreamingOrNothing() {
    var state = ConversationState(status: ["s": .streaming])
    state.settle(.done(nil), for: "s")
    #expect(state.status["s"] == .done(nil))

    var fresh = ConversationState()
    fresh.settle(.failed(reason: "boom"), for: "s")
    #expect(fresh.status["s"] == .failed(reason: "boom"))
}

@Test func settleNeverDowngradesATerminalStatus() {
    // The stop-saga race: `.stopped` lands BEFORE the SIGTERM, then the
    // loop's ending verdict reads the (post-SIGTERM) EOF as a failure and
    // tries to publish it — the invariant keeps `.stopped`.
    var state = ConversationState(status: ["s": .stopped])
    state.settle(.failed(reason: "claude exited with code 143"), for: "s")
    #expect(state.status["s"] == .stopped)

    // The general rule, not just that pair: any terminal → terminal
    // overwrite is refused…
    var done = ConversationState(status: ["s": .done(nil)])
    done.settle(.stopped, for: "s")
    #expect(done.status["s"] == .done(nil))
}

@Test func settleIsIdempotentAndBeginStreamingRemainsTheOnlyRestart() {
    var state = ConversationState(status: ["s": .stopped])
    state.settle(.stopped, for: "s")
    #expect(state.status["s"] == .stopped)
    // Restarting a settled session is beginStreaming's plain write — the one
    // legitimate terminal → non-terminal transition (a resume).
    state.beginStreaming(appending: Turn(role: .user, text: "again"), for: "s")
    #expect(state.status["s"] == .streaming)
}

@Test func settleTouchesOnlyItsOwnSessionKey() {
    var state = ConversationState(status: ["a": .streaming, "b": .streaming])
    state.settle(.done(nil), for: "a")
    #expect(state.status["b"] == .streaming)
}

// MARK: - ActiveRunsState (targeted begin/end)

@Test func activeRunsBeginAndEndTargetOnlyTheirOwnSessionKey() {
    var state = ActiveRunsState()
    let a = StreamHandle()
    let b = StreamHandle()
    state.begin(a, for: "a")
    state.begin(b, for: "b")
    #expect(state.handles["a"] == a)
    #expect(state.handles["b"] == b)
    state.end("a")
    #expect(state.handles["a"] == nil)
    #expect(state.handles["b"] == b) // the parallel run is untouched
    state.end("a") // releasing an already-released run is a no-op
    #expect(state.handles["b"] == b)
}
