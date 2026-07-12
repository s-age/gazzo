import Foundation
import Testing
import Contract
import Compute

// MARK: - Compute.Sessions.deleteVerdict (pure decision)

// The delete guard `deleteSessionPipe` applies before ever touching the
// on-disk store: refuse while `.streaming` (its `claude` child is still
// running under a Presentation-owned Task that pipeline cannot reach),
// otherwise allow. A Compute decision (moved here from Tests/WiringTests
// when `canDeleteSession` migrated into `SessionsCompute` — "Compute
// decides, Circuit translates"), mirroring `loopVerdict`/`hydrationVerdict`/
// `resumeCwdVerdict`.

private let compute = SessionsCompute()

@Test func streamingSessionCannotBeDeleted() {
    #expect(compute.deleteVerdict(.streaming) == false)
}

@Test func nonStreamingStatusesCanBeDeleted() {
    #expect(compute.deleteVerdict(.done(nil)))
    #expect(compute.deleteVerdict(.failed(reason: "boom")))
    #expect(compute.deleteVerdict(.stopped))
}

@Test func aSessionWithNoRunThisLaunchCanBeDeleted() {
    // No ConversationState.status entry at all (e.g. an imported record that
    // never ran this launch, or the exact stale-record case this card
    // closes) — nil is not .streaming, so deletion proceeds.
    #expect(compute.deleteVerdict(nil))
}
