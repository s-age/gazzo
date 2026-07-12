import Foundation
import Testing
import Contract
import Compute

// MARK: - Compute.Sessions.hydrationVerdict (pure decision)

// `hydrationVerdict` is the digest-or-skip rule the
// `Circuit.Sessions.loadConversation` pipeline applies before reading the
// file — a Compute decision (moved here from Tests/WiringTests when
// `conversationHydrationVerdict` migrated into `SessionsCompute`), exactly
// like `loopVerdict`, so the guard semantics are testable kernel-free.
// `false` means "keep what the buffer has". The windowing card replaced the
// old richer-parse comparison with a stamp compare: hydration is now
// *whole-state replacement from the file*, so the only questions are "does
// the live loop own this key?" and "did the file change since the last
// digest?".

private let compute = SessionsCompute()

private let statDate = Date(timeIntervalSince1970: 1_750_000_000)

private func fileRef(modifiedAt: Date = statDate) -> SessionFileRef {
    SessionFileRef(id: "s", path: "/tmp/s.jsonl", modifiedAt: modifiedAt)
}

private func stamp(size: Int64 = 1_024, modifiedAt: Date = statDate) -> IndexStamp {
    IndexStamp(size: size, modifiedAt: modifiedAt)
}

private func verdict(status: RunStatus?, indexed: IndexStamp?, file: SessionFileRef) -> Bool {
    compute.hydrationVerdict(HydrationVerdictComputePayload(status: status, indexed: indexed, file: file))
}

@Test func streamingSessionIsNeverRedigestedRegardlessOfTheFile() {
    // The live divert loop owns the session's ConversationState key —
    // hydration must not race it, whatever the stamps say.
    #expect(verdict(status: .streaming, indexed: nil, file: fileRef()) == false)
    #expect(verdict(
        status: .streaming,
        indexed: stamp(modifiedAt: statDate.addingTimeInterval(-60)),
        file: fileRef()
    ) == false)
}

@Test func aNeverDigestedSessionHydrates() {
    // No recorded stamp = nothing loaded from disk yet (app restart, import,
    // or a session whose turns so far are all live-streamed) — digest it.
    #expect(verdict(status: nil, indexed: nil, file: fileRef()))
    #expect(verdict(status: .done(nil), indexed: nil, file: fileRef()))
    #expect(verdict(status: .failed(reason: "boom"), indexed: nil, file: fileRef()))
    #expect(verdict(status: .stopped, indexed: nil, file: fileRef()))
}

@Test func anUnchangedFileSkipsTheRedigest() {
    // Same mtime as the recorded stamp = nothing new to read. This is also
    // what preserves the lazily-filled tool-payload cache: a no-op dispatch
    // must not replace the window with freshly ref'd (payload-less) turns.
    #expect(verdict(status: .done(nil), indexed: stamp(), file: fileRef()) == false)
    #expect(verdict(status: nil, indexed: stamp(), file: fileRef()) == false)
}

@Test func aChangedFileRedigests() {
    // The file moved on since the digest (a finished run appended records,
    // a rewind rewrote it) — re-read it wholesale.
    let older = stamp(modifiedAt: statDate.addingTimeInterval(-60))
    #expect(verdict(status: .done(nil), indexed: older, file: fileRef()))
    #expect(verdict(status: .stopped, indexed: older, file: fileRef()))
}

// MARK: - Optimistic user turn / hydration invariant
//
// `startAgent`/`resumeAgent` append the user's own instruction as a Turn into
// ConversationState *before* any jsonl exists, in the SAME mutate that flips
// the session to `.streaming`. Why the optimistic turn can never be
// duplicated or dropped under the stamp-based verdict:
// 1. While `.streaming`, hydration never runs — verified above; the
//    optimistic turn and the `.streaming` write land in one atomic mutate,
//    so there is no window where hydration could observe the turn without
//    the status.
// 2. Once the run settles, the session has no recorded stamp (its turns were
//    live-streamed, never digested) → the verdict says hydrate, and the
//    digest *replaces the whole window* from the jsonl — which holds Claude
//    Code's own record of the same instruction. Replacement (never append)
//    means the instruction cannot appear twice.

@Test func aSettledNeverDigestedSessionHydratesFromItsJsonl() {
    #expect(verdict(status: .done(nil), indexed: nil, file: fileRef()))
}
