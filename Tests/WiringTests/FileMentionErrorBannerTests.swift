import Foundation
import Testing
import Kernel
import Contract
import Circuit
import Driver

// MARK: - Circuit.FileMention.search's failure path also raises KernelErrorState
//
// `searchFileMentions` (Sources/Circuit/Composer/SearchFileMentions.swift) is
// `kernel.call`-driven from each `ComposerViewModel`'s own debounced `Task`,
// whose `try?` deliberately drops the throw (see
// `ComposerViewModel.scheduleMentionSearch`'s doc comment). A failed search
// must write the owner-keyed `FileMentionState.failed` AND raise the
// app-wide `KernelErrorState` banner — the same banner every other
// big-picture failure (`Circuit.Agent.start`/`.resume`, see
// `StartAgent.publishAgentRunFailure`) raises — so a broken search (a
// vanished cwd, a `git` invocation error) stays visible even when the
// picker overlay isn't open.
//
// This builds a real (minimal) kernel via the actual Driver wiring manifest
// — every device but `Infrastructure.Files` is an unreachable stub, since the
// search pipeline never touches the others — with a `FileListing` that always
// throws, to force the catch path end-to-end (never touching the real
// `~/.claude`/`~/.gazzo`).

private struct ThrowingFileListing: FileListing {
    struct Boom: Error {}
    func listFiles(_ cwd: URL) async throws -> [WorkspaceFile] { throw Boom() }
    func requireCwd(_ cwd: String) async throws { fatalError("unreachable — the mention search never preflights a cwd") }
    func listDirectory(_ dir: URL) async -> [WorkspaceFile] { fatalError("unreachable — these tests never navigate outside the cwd") }
}

private struct UnreachableHistoryStore: HistoryStoring {
    func list(_ scope: HistoryScope) async throws -> [SessionFileRef] { fatalError("unreachable — search never touches History") }
    func resolveRef(_ payload: ResolveHistoryRefPayload) async throws -> SessionFileRef? { fatalError("unreachable — search never touches History") }
    func read(_ ref: SessionFileRef) async throws -> SessionRaw? { fatalError("unreachable — search never touches History") }
    func index(_ ref: SessionFileRef) async throws -> SessionRawIndexed { fatalError("unreachable — search never touches History") }
    func readSlices(_ payload: ReadSlicesPayload) async throws -> [String] { fatalError("unreachable — search never touches History") }
    func watch(_ ref: SessionFileRef) async throws -> WatchHandle? { fatalError("unreachable — search never touches History") }
    func nextChange(_ handle: WatchHandle) async throws -> SessionFileChangeSignal { fatalError("unreachable — search never touches History") }
    func unwatch(_ handle: WatchHandle) async { fatalError("unreachable — search never touches History") }
}

private struct UnreachableSessionStore: SessionStoring {
    func listManaged() async throws -> [SessionMeta] { fatalError("unreachable — search never touches Sessions") }
    func save(_ meta: SessionMeta) async throws { fatalError("unreachable — search never touches Sessions") }
    func resolve(_ ref: SessionRef) async throws -> SessionMeta? { fatalError("unreachable — search never touches Sessions") }
    func requireUnmanaged(_ id: SessionID) async throws { fatalError("unreachable — search never touches Sessions") }
    func delete(_ id: SessionID) async throws { fatalError("unreachable — search never touches Sessions") }
}

private struct UnreachableCLIAgent: AgentProcessing {
    func spawn(_ spec: SpawnSpec) async throws -> StreamHandle { fatalError("unreachable — search never touches Agent") }
    func readLine(_ handle: StreamHandle) async throws -> StreamChunk { fatalError("unreachable — search never touches Agent") }
    func stop(_ handle: StreamHandle) async throws { fatalError("unreachable — search never touches Agent") }
}

private struct UnreachablePermissionsStore: PermissionsStoring {
    func listRequests() async throws -> [PermissionRequest] { fatalError("unreachable — search never touches Permissions") }
    func respond(_ payload: RespondPermissionPayload) async throws { fatalError("unreachable — search never touches Permissions") }
    func sweep() async throws { fatalError("unreachable — search never touches Permissions") }
}

private struct UnreachableSettingsStore: SettingsStoring {
    func load() async throws -> GazzoSettings { fatalError("unreachable — search never touches Settings") }
    func save(_ settings: GazzoSettings) async throws { fatalError("unreachable — search never touches Settings") }
}

private struct UnreachableChoicesStore: ChoicesStoring {
    func listRequests() async throws -> [ChoiceRequest] { fatalError("unreachable — search never touches Choices") }
    func respond(_ payload: RespondChoicePayload) async throws { fatalError("unreachable — search never touches Choices") }
    func sweep() async throws { fatalError("unreachable — search never touches Choices") }
}

private struct UnreachableImageGenEngine: ImageGenProcessing {
    func listModels() async throws -> [ModelRef] { fatalError("wiring-only stub — never invoked") }
    func loadModel(_ ref: ModelRef) async throws { fatalError("wiring-only stub — never invoked") }
    func unloadModel() async throws { fatalError("wiring-only stub — never invoked") }
    func startGeneration(_ payload: StartGenerationPayload) async throws { fatalError("wiring-only stub — never invoked") }
    func nextEvent(_ jobID: GenJobID) async throws -> ImageGenChunk { fatalError("wiring-only stub — never invoked") }
    func cancelGeneration() async throws { fatalError("wiring-only stub — never invoked") }
}

private struct UnreachableSubagentStore: SubagentStoring {
    func listSubagents(_ sessionID: SessionID) async throws -> [SubagentFileRef] { fatalError("unreachable — search never touches Subagent") }
    func readSubagentMeta(_ ref: SubagentFileRef) async throws -> Data? { fatalError("unreachable — search never touches Subagent") }
    func watchSubagents(_ sessionID: SessionID) async throws -> SubagentWatchHandle { fatalError("unreachable — search never touches Subagent") }
    func nextSubagentChange(_ handle: SubagentWatchHandle) async throws -> SubagentWatchSignal { fatalError("unreachable — search never touches Subagent") }
    func unwatchSubagents(_ handle: SubagentWatchHandle) async { fatalError("unreachable — search never touches Subagent") }
}

private struct UnreachableArtifactStore: ArtifactStoring {
    func scan() async throws -> [ArtifactFileEntry] { fatalError("unreachable — search never touches Artifact") }
    func delete(_ id: ArtifactID) async throws { fatalError("unreachable — search never touches Artifact") }
    func export(_ payload: ExportArtifactPayload) async throws { fatalError("unreachable — search never touches Artifact") }
    func watch() async throws -> ArtifactWatchHandle { fatalError("unreachable — search never touches Artifact") }
    func nextChange(_ handle: ArtifactWatchHandle) async throws -> ArtifactWatchSignal { fatalError("unreachable — search never touches Artifact") }
    func unwatch(_ handle: ArtifactWatchHandle) async { fatalError("unreachable — search never touches Artifact") }
}

private struct UnreachableModelDownloader: ModelDownloading {
    func start(_ preset: ModelDownloadPreset) async throws -> DownloadHandle { fatalError("unreachable — search never touches ModelDownload") }
    func nextEvent(_ handle: DownloadHandle) async throws -> ModelDownloadEvent { fatalError("unreachable — search never touches ModelDownload") }
    func cancel(_ handle: DownloadHandle) async { fatalError("unreachable — search never touches ModelDownload") }
}

private struct UnreachableTurnImageCacheStore: TurnImageCaching {
    func write(_ payload: TurnImageCacheWritePayload) async throws -> String { fatalError("unreachable — search never touches TurnImageCache") }
    func sweep(_ sessionID: SessionID) async throws { fatalError("unreachable — search never touches TurnImageCache") }
}

/// `generation` 0 for `ownerID` seeds `FileMentionState.generation[ownerID]`
/// to match every payload this file builds (`generation: 0`) — the
/// stale-write guard `searchFileMentions` checks before doing anything:
/// these tests call `Callable.Circuit.FileMention.search` directly via
/// `kernel.call` (a legitimate test-only use), bypassing
/// `SessionsViewModel`'s normal generation-bump-before-dispatch, so the
/// buffer must already agree with the payload's generation or the
/// executor's guard would return before running the pipe at all.
@MainActor
private func makeSearchOnlyKernel(ownerID: ComposerMentionOwnerID) -> Kernel {
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(FileMentionState(generation: [ownerID: 0]))
    let builder = KernelBuilder()
    wireAllDrivers(
        into: builder,
        historyStore: UnreachableHistoryStore(),
        sessionStore: UnreachableSessionStore(),
        agent: UnreachableCLIAgent(),
        permissionsStore: UnreachablePermissionsStore(),
        choicesStore: UnreachableChoicesStore(),
        settingsStore: UnreachableSettingsStore(),
        fileListing: ThrowingFileListing(),
        subagentStore: UnreachableSubagentStore(),
        imageGen: UnreachableImageGenEngine(),
        artifactStore: UnreachableArtifactStore(),
        modelDownloader: UnreachableModelDownloader(),
        turnImageCacheStore: UnreachableTurnImageCacheStore()
    )
    return builder.build(buffer: bufferBuilder.build())
}

@MainActor
@Test func aFailedMentionSearchRaisesTheGlobalErrorBanner() async throws {
    let ownerID = ComposerMentionOwnerID()
    let kernel = makeSearchOnlyKernel(ownerID: ownerID)
    let payload = FileMentionSearchPayload(cwd: "/nonexistent/wherever", query: "x", ownerID: ownerID, generation: 0)

    await #expect(throws: (any Error).self) {
        try await searchFileMentions(kernel, payload)  // direct executor call — the circuit binding is arm-and-forget, so the throw/synchronous-write contract lives on the executor side
    }

    // The pre-existing owner-keyed failure signal must still be there — this
    // fix adds the banner, it must not regress the per-owner state.
    #expect(
        kernel.buffer.read(FileMentionState.self).resultsByOwner[ownerID]
            == .failed(cwd: "/nonexistent/wherever", query: "x")
    )
    // The new signal: the app-wide banner must now also be raised, naming the
    // failing symbol (the same "symbol: description" shape
    // `publishAgentRunFailure`/the kernel's own default error sink use).
    let message = try #require(kernel.buffer.read(KernelErrorState.self).message)
    #expect(message.contains(Callable.Circuit.FileMention.search.id))
}

@MainActor
@Test func aSuccessfulSearchNeverTouchesTheGlobalErrorBanner() async throws {
    // Baseline: a search that never throws must leave KernelErrorState alone
    // — no spurious banner on the happy path.
    let ownerID = ComposerMentionOwnerID()
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(FileMentionState(generation: [ownerID: 0]))
    let builder = KernelBuilder()
    struct EmptyFileListing: FileListing {
        func listFiles(_ cwd: URL) async throws -> [WorkspaceFile] { [] }
        func requireCwd(_ cwd: String) async throws { fatalError("unreachable — the mention search never preflights a cwd") }
        func listDirectory(_ dir: URL) async -> [WorkspaceFile] { fatalError("unreachable — this test never navigates outside the cwd") }
    }
    wireAllDrivers(
        into: builder,
        historyStore: UnreachableHistoryStore(),
        sessionStore: UnreachableSessionStore(),
        agent: UnreachableCLIAgent(),
        permissionsStore: UnreachablePermissionsStore(),
        choicesStore: UnreachableChoicesStore(),
        settingsStore: UnreachableSettingsStore(),
        fileListing: EmptyFileListing(),
        subagentStore: UnreachableSubagentStore(),
        imageGen: UnreachableImageGenEngine(),
        artifactStore: UnreachableArtifactStore(),
        modelDownloader: UnreachableModelDownloader(),
        turnImageCacheStore: UnreachableTurnImageCacheStore()
    )
    let kernel = builder.build(buffer: bufferBuilder.build())
    try await kernel.call(
        Callable.Circuit.FileMention.search,
        FileMentionSearchPayload(cwd: "/anywhere", query: "x", ownerID: ownerID, generation: 0)
    )
    #expect(kernel.buffer.read(KernelErrorState.self).message == nil)
}

@MainActor
@Test func aCancelledMentionSearchRethrowsWithoutTouchingFailureOrBanner() async throws {
    // Cancellation-first guard: a superseded search (ComposerViewModel cancels
    // the previous debounced Task on every keystroke) must transparently
    // rethrow CancellationError — no owner-keyed `.failed` write, no global
    // banner — mirroring `publishAgentRunFailure`'s guard for the agent sagas.
    let ownerID = ComposerMentionOwnerID()
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(FileMentionState(generation: [ownerID: 0]))
    let builder = KernelBuilder()
    struct CancellingFileListing: FileListing {
        func listFiles(_ cwd: URL) async throws -> [WorkspaceFile] { throw CancellationError() }
        func requireCwd(_ cwd: String) async throws { fatalError("unreachable — the mention search never preflights a cwd") }
        func listDirectory(_ dir: URL) async -> [WorkspaceFile] { fatalError("unreachable — this test never navigates outside the cwd") }
    }
    wireAllDrivers(
        into: builder,
        historyStore: UnreachableHistoryStore(),
        sessionStore: UnreachableSessionStore(),
        agent: UnreachableCLIAgent(),
        permissionsStore: UnreachablePermissionsStore(),
        choicesStore: UnreachableChoicesStore(),
        settingsStore: UnreachableSettingsStore(),
        fileListing: CancellingFileListing(),
        subagentStore: UnreachableSubagentStore(),
        imageGen: UnreachableImageGenEngine(),
        artifactStore: UnreachableArtifactStore(),
        modelDownloader: UnreachableModelDownloader(),
        turnImageCacheStore: UnreachableTurnImageCacheStore()
    )
    let kernel = builder.build(buffer: bufferBuilder.build())
    let payload = FileMentionSearchPayload(cwd: "/anywhere", query: "x", ownerID: ownerID, generation: 0)

    await #expect(throws: CancellationError.self) {
        try await searchFileMentions(kernel, payload)  // direct executor call — the circuit binding is arm-and-forget, so the throw/synchronous-write contract lives on the executor side
    }

    // The `.loading` write from before the pipe ran is untouched — the catch
    // must not overwrite it with `.failed`.
    #expect(
        kernel.buffer.read(FileMentionState.self).resultsByOwner[ownerID]
            == .loading(cwd: "/anywhere", query: "x")
    )
    #expect(kernel.buffer.read(KernelErrorState.self).message == nil)
}
