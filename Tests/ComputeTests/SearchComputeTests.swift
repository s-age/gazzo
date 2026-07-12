import Foundation
import Testing
import Contract
import Compute

// MARK: - mergeCatalogHits — the cross-catalog result assembly, pure
//
// Moved from Tests/WiringTests/CatalogSearchMergeTests.swift when the merge
// migrated from Circuit to Compute ("Compute decides, Circuit translates" —
// arch-circuit.md). The sweep mechanics (fork, read-error swallowing) reuse
// the proven spy idiom; what is gazzo's to guarantee as a pure decision is
// the merge: content hits classified managed/native by id, managed name-only
// matches appended, deterministic ordering.

private let compute = SearchCompute()

private func mergeCatalogHits(
    content: [SearchHit],
    managed: [SessionMeta],
    query: String
) -> [CatalogSearchHit] {
    compute.mergeCatalogHits(
        MergeCatalogHitsComputePayload(content: content, managed: managed, query: query)
    )
}

private func contentHit(_ id: SessionID, at epoch: TimeInterval, count: Int = 2) -> SearchHit {
    SearchHit(
        id: id, cwd: "/tmp/p",
        modifiedAt: Date(timeIntervalSince1970: epoch),
        matchCount: count, snippet: "…snippet for \(id)…"
    )
}

private func managedMeta(_ id: SessionID, name: String? = nil, resumedAt epoch: TimeInterval? = nil) -> SessionMeta {
    SessionMeta(
        id: id, name: name, cwd: "/tmp/m",
        lastResumedAt: epoch.map(Date.init(timeIntervalSince1970:))
    )
}

@Test func contentHitsAreClassifiedManagedOrNativeByID() {
    let hits = mergeCatalogHits(
        content: [contentHit("managed-1", at: 200), contentHit("native-1", at: 100)],
        managed: [managedMeta("managed-1", name: "My work")],
        query: "anything"
    )
    #expect(hits.map(\.id) == ["managed-1", "native-1"])
    #expect(hits[0].source == .managed)
    #expect(hits[0].name == "My work")
    #expect(hits[1].source == .native)
    #expect(hits[1].name == nil)
}

@Test func aManagedNameMatchWithoutAContentMatchBecomesANameOnlyHit() {
    let hits = mergeCatalogHits(
        content: [],
        managed: [managedMeta("named", name: "Deploy pipeline", resumedAt: 500)],
        query: "deploy"
    )
    #expect(hits.count == 1)
    #expect(hits[0].source == .managed)
    #expect(hits[0].matchCount == 0) // name-only marker
    #expect(hits[0].snippet == "Deploy pipeline")
    #expect(hits[0].modifiedAt == Date(timeIntervalSince1970: 500))
}

@Test func nameMatchingIsCaseInsensitiveAndTrimsTheQuery() {
    let hits = mergeCatalogHits(
        content: [],
        managed: [managedMeta("named", name: "Deploy Pipeline")],
        query: "  DEPLOY  "
    )
    #expect(hits.map(\.id) == ["named"])
}

@Test func aSessionMatchingBothContentAndNameYieldsOneRowNotTwo() {
    // The content hit already carries the name — a duplicate name-only row
    // would make the same session appear twice.
    let hits = mergeCatalogHits(
        content: [contentHit("both", at: 300)],
        managed: [managedMeta("both", name: "both-match")],
        query: "both"
    )
    #expect(hits.count == 1)
    #expect(hits[0].matchCount == 2)
    #expect(hits[0].name == "both-match")
}

@Test func aNonMatchingManagedNameProducesNoHit() {
    let hits = mergeCatalogHits(
        content: [],
        managed: [managedMeta("named", name: "unrelated")],
        query: "deploy"
    )
    #expect(hits.isEmpty)
}

@Test func anUnnamedManagedSessionNeverNameMatches() {
    let hits = mergeCatalogHits(
        content: [],
        managed: [managedMeta("unnamed")],
        query: "unnamed" // even the id must not match — name search is name-only
    )
    #expect(hits.isEmpty)
}

@Test func resultsSortLastModifiedDescendingWithNeverPromptedNameHitsLast() {
    let hits = mergeCatalogHits(
        content: [contentHit("old-content", at: 100), contentHit("new-content", at: 900)],
        managed: [
            managedMeta("named-active", name: "query hit", resumedAt: 500),
            managedMeta("named-idle", name: "query hit too"), // nil → .distantPast
        ],
        query: "query"
    )
    #expect(hits.map(\.id) == ["new-content", "named-active", "old-content", "named-idle"])
}

// MARK: - reclassified(against:) — the live re-derivation behind the results list
//
// Contract-owned (a computed-property helper Presentation calls per read —
// kernel-free, so it stays with the entity), but tested here alongside the
// merge that mints the hits it re-derives.
//
// The sweep bakes source/name in at search time; the catalog moves under the
// list (import / delete / rename). `source` drives the click routing, so a
// stale one strands a just-imported session in the Spy preview — the
// live-report bug this covers.

@Test func importingANativeHitFlipsItToManagedWithItsNewName() {
    let hit = mergeCatalogHits(content: [contentHit("s1", at: 100)], managed: [], query: "q")[0]
    #expect(hit.source == .native) // baked at search time

    let managed = ["s1": managedMeta("s1", name: "imported!")]
    let reclassified = hit.reclassified(against: managed)

    #expect(reclassified?.source == .managed)
    #expect(reclassified?.name == "imported!")
    #expect(reclassified?.matchCount == 2) // content evidence untouched
}

@Test func deletingAManagedSessionFlipsItsContentHitBackToNative() {
    let hit = mergeCatalogHits(
        content: [contentHit("s1", at: 100)],
        managed: [managedMeta("s1", name: "was managed")],
        query: "q"
    )[0]
    #expect(hit.source == .managed)

    let reclassified = hit.reclassified(against: [:])

    #expect(reclassified?.source == .native)
    #expect(reclassified?.name == nil) // the record's name went with it
}

@Test func aNameOnlyHitWhoseRecordVanishedDropsInsteadOfDangling() {
    let hit = mergeCatalogHits(
        content: [],
        managed: [managedMeta("s1", name: "query hit")],
        query: "query"
    )[0]
    #expect(hit.matchCount == 0)

    #expect(hit.reclassified(against: [:]) == nil)
}

@Test func renamingFollowsIntoANameOnlyHitsSnippet() {
    let hit = mergeCatalogHits(
        content: [],
        managed: [managedMeta("s1", name: "old name")],
        query: "old"
    )[0]

    let reclassified = hit.reclassified(against: ["s1": managedMeta("s1", name: "new name")])

    #expect(reclassified?.name == "new name")
    #expect(reclassified?.snippet == "new name") // a name-only hit's snippet IS the name
}

@Test func anUnchangedCatalogReclassifiesToTheSameRow() {
    let managed = [managedMeta("s1", name: "stable")]
    let hit = mergeCatalogHits(content: [contentHit("s1", at: 100)], managed: managed, query: "q")[0]

    #expect(hit.reclassified(against: ["s1": managed[0]]) == hit)
}

// MARK: - SearchState transitions — the executor's and the effect's one-move mutations
//
// Contract-owned named mutating methods (the `ConversationState.applyToolResult`
// precedent) so each Circuit mutate closure stays one line. Kernel-free, so
// they belong with the pure tests.

@Test func beginSearchRaisesTheFlagAndRecordsTheQueryKeepingTheOldHits() {
    var state = SearchState(
        query: "previous",
        hits: [CatalogSearchHit(
            id: "s1", source: .native, name: nil, cwd: "/tmp/p",
            modifiedAt: Date(timeIntervalSince1970: 100), matchCount: 1, snippet: "old"
        )]
    )

    state.beginSearch(query: "next")

    #expect(state.isSearching)
    #expect(state.query == "next")
    #expect(state.hits.map(\.id) == ["s1"]) // stale hits stay visible until the sweep publishes
}

@Test func publishReplacesHitsAndQueryAndClearsTheFlagInOneMutation() {
    var state = SearchState(query: "stale", hits: [], isSearching: true)
    let merged = [CatalogSearchHit(
        id: "s2", source: .managed, name: "hit", cwd: "/tmp/m",
        modifiedAt: Date(timeIntervalSince1970: 900), matchCount: 0, snippet: "hit"
    )]

    state.publish(hits: merged, query: "fresh")

    #expect(state.hits == merged)
    #expect(state.query == "fresh")
    #expect(!state.isSearching)
}

@Test func publishingNoHitsStillClearsTheFlagAndTheStaleRows() {
    var state = SearchState(isSearching: true)
    state.beginSearch(query: "q")
    state.publish(hits: [], query: "q")

    #expect(state.hits.isEmpty)
    #expect(!state.isSearching)
}
