import Foundation
import Testing
import Contract

// MARK: - SessionMeta.byRecentActivity — the one catalog comparator
//
// Same rationale as ResumeVerdictTests: the sort *sites* (the store's
// listManaged, the SessionsState writers in start/resume/import) are plumbing;
// what is gazzo's to guarantee as a pure decision is the ordering itself —
// last prompt first, never-prompted tail, deterministic ties.

private func meta(_ id: SessionID, at epoch: TimeInterval? = nil) -> SessionMeta {
    SessionMeta(id: id, cwd: "/tmp", lastResumedAt: epoch.map(Date.init(timeIntervalSince1970:)))
}

@Test func moreRecentActivitySortsFirst() {
    let sorted = [meta("old", at: 100), meta("new", at: 200)]
        .sorted(by: SessionMeta.byRecentActivity)
    #expect(sorted.map(\.id) == ["new", "old"])
}

@Test func neverPromptedSessionsSortAfterEveryPromptedOne() {
    // A `nil` lastResumedAt (imported but never prompted, or a record from
    // before start stamped the field) must sit below even the oldest
    // activity — the sidebar's top is reserved for "you talked to this".
    let sorted = [meta("never"), meta("ancient", at: 1)]
        .sorted(by: SessionMeta.byRecentActivity)
    #expect(sorted.map(\.id) == ["ancient", "never"])
}

@Test func tiesAndTheNeverPromptedTailFallBackToIDAscending() {
    let sorted = [meta("b", at: 100), meta("a", at: 100), meta("z"), meta("y")]
        .sorted(by: SessionMeta.byRecentActivity)
    #expect(sorted.map(\.id) == ["a", "b", "y", "z"])
}

@Test func theComparatorIsAStrictWeakOrdering() {
    // Sort with Swift's sort must never see `areInIncreasingOrder(x, x) ==
    // true` — an equal pair (same instant, same id) must compare false both
    // ways, or sorting traps in debug builds.
    let x = meta("same", at: 100)
    #expect(!SessionMeta.byRecentActivity(x, x))
}
