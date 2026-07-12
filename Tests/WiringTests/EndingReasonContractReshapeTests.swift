import Foundation
import Testing
import Kernel
import Contract
import Circuit
import Driver

// MARK: - endingReasonPipe/endingReasonSettlePipe behavior preservation
//
// `resolveRef`, `resolve`, `read`, and `apiErrorReason` all use the same
// `.pipe(symbol)` + Switch shape: a miss is a plain Optional value, not a
// caught throw (miss severity is a fact of the calling context, not the
// port — see `Sources/Circuit/Sessions/SessionResolveMiss+Switch.swift`/
// `HistoryReadMiss+Switch.swift` for the fail-fast callers' own declared
// severity). No `kernel.call` remains in this chain. These tests pin the
// invariant that shape must preserve: every miss along the chain settles
// the verdict's own reason untouched, and a found apiReason against a
// still-failed verdict enriches it.

private struct StubHistoryStore: HistoryStoring {
    var resolveRefResult: SessionFileRef?
    var readResult: SessionRaw?

    func list(_ scope: HistoryScope) async throws -> [SessionFileRef] { [] }
    func resolveRef(_ payload: ResolveHistoryRefPayload) async throws -> SessionFileRef? { resolveRefResult }
    func read(_ ref: SessionFileRef) async throws -> SessionRaw? { readResult }
    func index(_ ref: SessionFileRef) async throws -> SessionRawIndexed { fatalError("unreachable") }
    func readSlices(_ payload: ReadSlicesPayload) async throws -> [String] { fatalError("unreachable") }
    func watch(_ ref: SessionFileRef) async throws -> WatchHandle? { fatalError("unreachable") }
    func nextChange(_ handle: WatchHandle) async throws -> SessionFileChangeSignal { fatalError("unreachable") }
    func unwatch(_ handle: WatchHandle) async { fatalError("unreachable") }
}

private struct StubSessionStore: SessionStoring {
    var resolveResult: SessionMeta?

    func listManaged() async throws -> [SessionMeta] { fatalError("unreachable") }
    func save(_ meta: SessionMeta) async throws { fatalError("unreachable") }
    func resolve(_ ref: SessionRef) async throws -> SessionMeta? { resolveResult }
    func requireUnmanaged(_ id: SessionID) async throws { fatalError("unreachable") }
    func delete(_ id: SessionID) async throws { fatalError("unreachable") }
}

private struct UnreachableCLIAgent: AgentProcessing {
    func spawn(_ spec: SpawnSpec) async throws -> StreamHandle { fatalError("unreachable") }
    func readLine(_ handle: StreamHandle) async throws -> StreamChunk { fatalError("unreachable") }
    func stop(_ handle: StreamHandle) async throws { fatalError("unreachable") }
}

private struct UnreachablePermissionsStore: PermissionsStoring {
    func listRequests() async throws -> [PermissionRequest] { fatalError("unreachable") }
    func respond(_ payload: RespondPermissionPayload) async throws { fatalError("unreachable") }
    func sweep() async throws { fatalError("unreachable") }
}

private struct UnreachableSettingsStore: SettingsStoring {
    func load() async throws -> GazzoSettings { fatalError("unreachable") }
    func save(_ settings: GazzoSettings) async throws { fatalError("unreachable") }
}

private struct UnreachableChoicesStore: ChoicesStoring {
    func listRequests() async throws -> [ChoiceRequest] { fatalError("unreachable") }
    func respond(_ payload: RespondChoicePayload) async throws { fatalError("unreachable") }
    func sweep() async throws { fatalError("unreachable") }
}

private struct UnreachableFileListing: FileListing {
    func listFiles(_ cwd: URL) async throws -> [WorkspaceFile] { fatalError("unreachable") }
    func requireCwd(_ cwd: String) async throws { fatalError("unreachable") }
    func listDirectory(_ dir: URL) async -> [WorkspaceFile] { fatalError("unreachable") }
}

private struct UnreachableSubagentStore: SubagentStoring {
    func listSubagents(_ sessionID: SessionID) async throws -> [SubagentFileRef] { fatalError("unreachable") }
    func readSubagentMeta(_ ref: SubagentFileRef) async throws -> Data? { fatalError("unreachable") }
    func watchSubagents(_ sessionID: SessionID) async throws -> SubagentWatchHandle { fatalError("unreachable") }
    func nextSubagentChange(_ handle: SubagentWatchHandle) async throws -> SubagentWatchSignal { fatalError("unreachable") }
    func unwatchSubagents(_ handle: SubagentWatchHandle) async { fatalError("unreachable") }
}

private struct UnreachableImageGenEngine: ImageGenProcessing {
    func listModels() async throws -> [ModelRef] { fatalError("unreachable") }
    func loadModel(_ ref: ModelRef) async throws { fatalError("unreachable") }
    func unloadModel() async throws { fatalError("unreachable") }
    func startGeneration(_ payload: StartGenerationPayload) async throws { fatalError("unreachable") }
    func nextEvent(_ jobID: GenJobID) async throws -> ImageGenChunk { fatalError("unreachable") }
    func cancelGeneration() async throws { fatalError("unreachable") }
}

private struct UnreachableArtifactStore: ArtifactStoring {
    func scan() async throws -> [ArtifactFileEntry] { fatalError("unreachable") }
    func delete(_ id: ArtifactID) async throws { fatalError("unreachable") }
    func export(_ payload: ExportArtifactPayload) async throws { fatalError("unreachable") }
    func watch() async throws -> ArtifactWatchHandle { fatalError("unreachable") }
    func nextChange(_ handle: ArtifactWatchHandle) async throws -> ArtifactWatchSignal { fatalError("unreachable") }
    func unwatch(_ handle: ArtifactWatchHandle) async { fatalError("unreachable") }
}

private struct UnreachableModelDownloader: ModelDownloading {
    func start(_ preset: ModelDownloadPreset) async throws -> DownloadHandle { fatalError("unreachable") }
    func nextEvent(_ handle: DownloadHandle) async throws -> ModelDownloadEvent { fatalError("unreachable") }
    func cancel(_ handle: DownloadHandle) async { fatalError("unreachable") }
}

private struct UnreachableTurnImageCacheStore: TurnImageCaching {
    func write(_ payload: TurnImageCacheWritePayload) async throws -> String { fatalError("unreachable") }
    func sweep(_ sessionID: SessionID) async throws { fatalError("unreachable") }
}

@MainActor
private func makeEndingReasonKernel(historyStore: StubHistoryStore, sessionStore: StubSessionStore) -> Kernel {
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(ConversationState())
    bufferBuilder.allocate(SubagentsState())
    bufferBuilder.allocate(KernelErrorState())
    // ActiveRunsState: endingReasonSettlePipe's own tail dispatches
    // releaseRun (kernel.dispatch(Circuit.Agent.stop)), and stopAgentPipe's
    // own head stage reads this buffer unconditionally before its gate can
    // even decide to no-op.
    bufferBuilder.allocate(ActiveRunsState())
    let builder = KernelBuilder()
    wireAllDrivers(
        into: builder,
        historyStore: historyStore,
        sessionStore: sessionStore,
        agent: UnreachableCLIAgent(),
        permissionsStore: UnreachablePermissionsStore(),
        choicesStore: UnreachableChoicesStore(),
        settingsStore: UnreachableSettingsStore(),
        fileListing: UnreachableFileListing(),
        subagentStore: UnreachableSubagentStore(),
        imageGen: UnreachableImageGenEngine(),
        artifactStore: UnreachableArtifactStore(),
        modelDownloader: UnreachableModelDownloader(),
        turnImageCacheStore: UnreachableTurnImageCacheStore()
    )
    return builder.build(buffer: bufferBuilder.build())
}

private let sessionID: SessionID = "session-under-test"

private func managedMeta(cwd: String = "/tmp/project") -> SessionMeta {
    SessionMeta(id: sessionID, cwd: cwd)
}

private func fileRef(cwd: String = "/tmp/project") -> SessionFileRef {
    SessionFileRef(id: sessionID, path: "\(cwd)/\(sessionID).jsonl", modifiedAt: Date())
}

/// A synthetic tail line carrying `isApiErrorMessage: true` with an
/// `errorDetails` the API-message parser can pull a reason out of — the
/// `HistoryComputeTests.apiErrorReasonPrefersTheAPIMessageInsideErrorDetails`
/// shape, inlined so this file has no fixture dependency.
private let apiErrorLine =
    #"{"type":"assistant","isApiErrorMessage":true,"errorDetails":"400 {\"type\":\"error\",\"error\":{\"message\":\"prompt is too long\"}}"}"#

@MainActor
@Test func aFoundApiReasonAgainstAStillFailedVerdictEnrichesTheSettledStatus() async throws {
    let ref = fileRef()
    let historyStore = StubHistoryStore(resolveRefResult: ref, readResult: SessionRaw(ref: ref, lines: [apiErrorLine]))
    let kernel = makeEndingReasonKernel(historyStore: historyStore, sessionStore: StubSessionStore(resolveResult: managedMeta()))
    let final = AgentResult(sessionID: sessionID, status: .failed(reason: "exit code 1"))
    let lookup = EndingReasonLookup(final: final, verdictReason: "exit code 1")

    try await kernel.run(endingReasonPipe(), lookup)

    let status = await kernel.buffer.read(ConversationState.self).status[sessionID]
    #expect(status == .failed(reason: "prompt is too long — exit code 1"))
}

@MainActor
@Test func aResolveRefMissDivertsStraightToSettleWithTheVerdictsOwnReasonUntouched() async throws {
    // resolveRef returns nil on a miss (via .pipe(symbol) + Switch) — this
    // must divert straight to the settle tail with no apiReason, leaving
    // the verdict's own reason untouched.
    let historyStore = StubHistoryStore(resolveRefResult: nil, readResult: nil)
    let kernel = makeEndingReasonKernel(historyStore: historyStore, sessionStore: StubSessionStore(resolveResult: managedMeta()))
    let final = AgentResult(sessionID: sessionID, status: .failed(reason: "exit code 1"))
    let lookup = EndingReasonLookup(final: final, verdictReason: "exit code 1")

    try await kernel.run(endingReasonPipe(), lookup)

    let status = await kernel.buffer.read(ConversationState.self).status[sessionID]
    #expect(status == .failed(reason: "exit code 1"))
}

@MainActor
@Test func aResolveMissDivertsStraightToSettleWithTheVerdictsOwnReasonUntouched() async throws {
    // Infrastructure.Sessions.resolve's miss is a plain nil, reached via
    // .pipe(symbol) + Switch rather than a caught throw — for this
    // (swallow) caller, a miss must divert, not fail.
    let historyStore = StubHistoryStore(resolveRefResult: nil, readResult: nil)
    let kernel = makeEndingReasonKernel(historyStore: historyStore, sessionStore: StubSessionStore(resolveResult: nil))
    let final = AgentResult(sessionID: sessionID, status: .failed(reason: "exit code 1"))
    let lookup = EndingReasonLookup(final: final, verdictReason: "exit code 1")

    try await kernel.run(endingReasonPipe(), lookup)

    let status = await kernel.buffer.read(ConversationState.self).status[sessionID]
    #expect(status == .failed(reason: "exit code 1"))
}

@MainActor
@Test func noApiErrorRecordLeavesTheVerdictsOwnReasonUntouched() async throws {
    // apiErrorReason's own nil ("no error record") is a VALID answer, not a
    // miss — the chain still reaches it (resolve/resolveRef/read all hit)
    // but the status is left exactly as the stream verdict already decided.
    let ref = fileRef()
    let historyStore = StubHistoryStore(resolveRefResult: ref, readResult: SessionRaw(ref: ref, lines: ["not json at all"]))
    let kernel = makeEndingReasonKernel(historyStore: historyStore, sessionStore: StubSessionStore(resolveResult: managedMeta()))
    let final = AgentResult(sessionID: sessionID, status: .failed(reason: "exit code 1"))
    let lookup = EndingReasonLookup(final: final, verdictReason: "exit code 1")

    try await kernel.run(endingReasonPipe(), lookup)

    let status = await kernel.buffer.read(ConversationState.self).status[sessionID]
    #expect(status == .failed(reason: "exit code 1"))
}

@MainActor
@Test func aFoundApiReasonAgainstANonFailedVerdictNeverEnriches() async throws {
    // Branch B's early-abort guard: a .done verdict must never be rewritten
    // into .failed even when an (unrelated, stale) API error record exists
    // in the jsonl tail.
    let ref = fileRef()
    let historyStore = StubHistoryStore(resolveRefResult: ref, readResult: SessionRaw(ref: ref, lines: [apiErrorLine]))
    let kernel = makeEndingReasonKernel(historyStore: historyStore, sessionStore: StubSessionStore(resolveResult: managedMeta()))
    let final = AgentResult(sessionID: sessionID, status: .done(nil))
    let lookup = EndingReasonLookup(final: final, verdictReason: nil)

    try await kernel.run(endingReasonPipe(), lookup)

    let status = await kernel.buffer.read(ConversationState.self).status[sessionID]
    #expect(status == .done(nil))
}
