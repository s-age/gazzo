import Foundation
import Testing
import Kernel
import Contract
@testable import Presentation

// MARK: - `FileMentionState.resultsByOwner` is pruned when a resume composer closes
//
// `SessionsViewModel.composer(for:)` builds (and caches) one resume-scoped
// `ComposerViewModel` per managed session, each minting its own
// `ComposerMentionOwnerID` — the key `Circuit.FileMention.search` publishes
// under. Nothing else in the app ever removes an entry from
// `FileMentionState.resultsByOwner` once written; the two places that drop a
// resume composer for good (`closeTabsForVanishedSessions`'s orphan sweep and
// `deleteSession`) must therefore prune its slot themselves, or it would leak
// unboundedly over a long session that resumes/closes many sessions.
//
// `pruneMentionState(forClosing:)` never writes `kernel.buffer` directly —
// it fire-and-forget `dispatch`es `Callable.Circuit.FileMention.release` with the closed
// composer's `ownerID`, per `arch-presentation.md`'s "Presentation never
// writes the buffer" rule. Since `Presentation` cannot import `Circuit` (its
// real handler) and `dispatch` is fire-and-forget on the serial `CommandBus`
// (no synchronous completion signal — see `arch.md`'s message drive modes),
// these tests register a stub handler for the symbol and assert on the
// *dispatched payload* — the same pattern
// `InlinePermissionPromptTests.respondDispatchesTheVerdictPayloadToTheCircuit`
// uses for `Circuit.Permissions.respond` — rather than racing the real
// buffer mutation.

@MainActor
private func makeModelAndKernel(
    sessions: [SessionMeta],
    onRelease: @escaping @Sendable (FileMentionReleasePayload) -> Void = { _ in }
) -> (model: SessionsViewModel, kernel: Kernel) {
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(SessionsState(sessions: sessions))
    bufferBuilder.allocate(ConversationState())
    bufferBuilder.allocate(PermissionsState())
    bufferBuilder.allocate(ChoicesState())
    bufferBuilder.allocate(FileMentionState())
    bufferBuilder.allocate(WatchHandlesState())
    bufferBuilder.allocate(SubagentsState())
    let builder = KernelBuilder()
    builder.register(Callable.Circuit.Agent.resume) { (_: ResumeAgentPayload) in
        try await Task.sleep(nanoseconds: 3_600_000_000_000)
    }
    builder.register(Callable.Circuit.Sessions.loadConversation) { (_: LoadConversationPayload) in }
    // No-op stub: opening a tab also reconciles a per-tab watch Task — see
    // `SessionsTabsTests.swift`'s equivalent stub.
    builder.register(Callable.Circuit.Sessions.watchSession) { (_: SessionID) in }
    builder.register(Callable.Circuit.Sessions.unwatchSession) { (_: UnwatchSessionPayload) in }
    builder.register(Callable.Circuit.FileMention.release) { (payload: FileMentionReleasePayload) in
        onRelease(payload)
    }
    let kernel = builder.build(buffer: bufferBuilder.build())
    return (SessionsViewModel(kernel: kernel), kernel)
}

private func meta(_ id: SessionID) -> SessionMeta {
    SessionMeta(id: id, cwd: "/tmp/gazzo-tests")
}

@MainActor
@Test func closingASessionsTabViaTheOrphanSweepDispatchesReleaseForItsOwnerOnly() async {
    let (stream, continuation) = AsyncStream.makeStream(of: FileMentionReleasePayload.self)
    let (model, kernel) = makeModelAndKernel(sessions: [meta("s1"), meta("s2")]) { continuation.yield($0) }
    let composer1 = model.composer(for: meta("s1"))
    let composer2 = model.composer(for: meta("s2"))
    let owner1 = composer1.mentionOwnerID
    let owner2 = composer2.mentionOwnerID
    model.openSession("s1")
    model.openSession("s2")
    model.closeTabsForVanishedSessions() // seeds the was-managed-once memory

    kernel.buffer.mutate(SessionsState.self) {
        $0.sessions.removeAll { $0.id == "s2" }
    }
    model.closeTabsForVanishedSessions() // s2 vanished behind the tab's back

    var received = stream.makeAsyncIterator()
    let payload = await received.next()
    #expect(payload?.ownerID == owner2) // pruned
    #expect(payload?.ownerID != owner1) // s1's own slot is never targeted
}

@MainActor
@Test func deletingASessionDispatchesReleaseForItsOwner() async {
    let (stream, continuation) = AsyncStream.makeStream(of: FileMentionReleasePayload.self)
    let (model, _) = makeModelAndKernel(sessions: [meta("s1"), meta("s2")]) { continuation.yield($0) }
    let composer1 = model.composer(for: meta("s1"))
    let composer2 = model.composer(for: meta("s2"))
    let owner1 = composer1.mentionOwnerID
    let owner2 = composer2.mentionOwnerID
    model.openSession("s1")
    model.openSession("s2")

    model.deleteSession("s2")

    var received = stream.makeAsyncIterator()
    let payload = await received.next()
    #expect(payload?.ownerID == owner2) // pruned
    #expect(payload?.ownerID != owner1) // s1's own slot is never targeted
}

@MainActor
@Test func aSessionWithNoResumeComposerEverBuiltDispatchesNoRelease() async {
    // Guard against a crash/false-positive when `resumeComposers[id]` was
    // never populated (a session closed before its tab ever built a
    // composer) — `pruneMentionState` must simply do nothing, so `release`
    // is never dispatched for it. Verified by dispatching a directly-
    // observable sentinel release afterwards: the serial (FIFO) CommandBus
    // guarantees that if `deleteSession` HAD dispatched a release for "s1",
    // it would arrive before this sentinel — so seeing only the sentinel
    // confirms none was sent.
    let (stream, continuation) = AsyncStream.makeStream(of: FileMentionReleasePayload.self)
    let (model, kernel) = makeModelAndKernel(sessions: [meta("s1")]) { continuation.yield($0) }
    model.openSession("s1")
    model.deleteSession("s1")

    let sentinelOwner = ComposerMentionOwnerID()
    kernel.dispatch(Callable.Circuit.FileMention.release, FileMentionReleasePayload(ownerID: sentinelOwner))
    var received = stream.makeAsyncIterator()
    let payload = await received.next()
    #expect(payload?.ownerID == sentinelOwner)
}
