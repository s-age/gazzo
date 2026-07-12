import Foundation
import Testing
import Kernel
import Contract
import Circuit
import Driver

// MARK: - The two teardown-only Circuit sagas
//
// `Circuit.Artifact.unwatch` / `Circuit.ModelDownload.release` exist ONLY so
// `WatchArtifacts.swift`'s `releaseArtifactWatch` / `DownloadModel.swift`'s
// `releaseModelDownload` can `kernel.dispatch` an idempotent Infrastructure
// release instead of `kernel.call`ing it inline. Each is a thin one-stage
// pipe (`exportArtifactPipe`'s shape) with no `.effect` of its own — this
// exercises exactly that: the handle the pipe is driven with reaches the
// underlying Infrastructure port unchanged.

private struct UnreachableHistoryStore: HistoryStoring {
    func list(_ scope: HistoryScope) async throws -> [SessionFileRef] { fatalError("unreachable") }
    func resolveRef(_ payload: ResolveHistoryRefPayload) async throws -> SessionFileRef? { fatalError("unreachable") }
    func read(_ ref: SessionFileRef) async throws -> SessionRaw? { fatalError("unreachable") }
    func index(_ ref: SessionFileRef) async throws -> SessionRawIndexed { fatalError("unreachable") }
    func readSlices(_ payload: ReadSlicesPayload) async throws -> [String] { fatalError("unreachable") }
    func watch(_ ref: SessionFileRef) async throws -> WatchHandle? { fatalError("unreachable") }
    func nextChange(_ handle: WatchHandle) async throws -> SessionFileChangeSignal { fatalError("unreachable") }
    func unwatch(_ handle: WatchHandle) async { fatalError("unreachable") }
}

private struct UnreachableSessionStore: SessionStoring {
    func listManaged() async throws -> [SessionMeta] { fatalError("unreachable") }
    func save(_ meta: SessionMeta) async throws { fatalError("unreachable") }
    func resolve(_ ref: SessionRef) async throws -> SessionMeta? { fatalError("unreachable") }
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

/// Records every `unwatch(_:)` call's handle — the one method these tests
/// drive; every other method is unreachable from either new saga.
private final class SpyArtifactStore: ArtifactStoring, @unchecked Sendable {
    private(set) var unwatchedHandles: [ArtifactWatchHandle] = []
    func scan() async throws -> [ArtifactFileEntry] { fatalError("unreachable") }
    func delete(_ id: ArtifactID) async throws { fatalError("unreachable") }
    func export(_ payload: ExportArtifactPayload) async throws { fatalError("unreachable") }
    func watch() async throws -> ArtifactWatchHandle { fatalError("unreachable") }
    func nextChange(_ handle: ArtifactWatchHandle) async throws -> ArtifactWatchSignal { fatalError("unreachable") }
    func unwatch(_ handle: ArtifactWatchHandle) async { unwatchedHandles.append(handle) }
}

/// Records every `cancel(_:)` call's handle — the one method these tests
/// drive; every other method is unreachable from either new saga.
private final class SpyModelDownloader: ModelDownloading, @unchecked Sendable {
    private(set) var cancelledHandles: [DownloadHandle] = []
    func start(_ preset: ModelDownloadPreset) async throws -> DownloadHandle { fatalError("unreachable") }
    func nextEvent(_ handle: DownloadHandle) async throws -> ModelDownloadEvent { fatalError("unreachable") }
    func cancel(_ handle: DownloadHandle) async { cancelledHandles.append(handle) }
}

private struct UnreachableTurnImageCacheStore: TurnImageCaching {
    func write(_ payload: TurnImageCacheWritePayload) async throws -> String { fatalError("unreachable") }
    func sweep(_ sessionID: SessionID) async throws { fatalError("unreachable") }
}

@MainActor
private func makeTeardownOnlyKernel(
    artifactStore: SpyArtifactStore, modelDownloader: SpyModelDownloader
) -> Kernel {
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(ArtifactsState())
    bufferBuilder.allocate(ModelDownloadState())
    bufferBuilder.allocate(KernelErrorState())
    let builder = KernelBuilder()
    wireAllDrivers(
        into: builder,
        historyStore: UnreachableHistoryStore(),
        sessionStore: UnreachableSessionStore(),
        agent: UnreachableCLIAgent(),
        permissionsStore: UnreachablePermissionsStore(),
        choicesStore: UnreachableChoicesStore(),
        settingsStore: UnreachableSettingsStore(),
        fileListing: UnreachableFileListing(),
        subagentStore: UnreachableSubagentStore(),
        imageGen: UnreachableImageGenEngine(),
        artifactStore: artifactStore,
        modelDownloader: modelDownloader,
        turnImageCacheStore: UnreachableTurnImageCacheStore()
    )
    return builder.build(buffer: bufferBuilder.build())
}

// MARK: - Circuit.Artifact.unwatch

@MainActor
@Test func unwatchArtifactDispatchesTheHandleUnchangedToInfrastructure() async throws {
    let artifactStore = SpyArtifactStore()
    let kernel = makeTeardownOnlyKernel(artifactStore: artifactStore, modelDownloader: SpyModelDownloader())
    let handle = ArtifactWatchHandle()

    try await kernel.run(unwatchArtifactPipe(handle), handle)

    #expect(artifactStore.unwatchedHandles == [handle])
}

@MainActor
@Test func unwatchArtifactIsReachableViaDispatchLikeReleaseArtifactWatchDrivesIt() async throws {
    // releaseArtifactWatch (WatchArtifacts.swift) reaches this saga via
    // kernel.dispatch, not kernel.call — the fire-and-forget teardown path.
    // Dispatch enqueues on the serial command bus, so give it a moment to run.
    let artifactStore = SpyArtifactStore()
    let kernel = makeTeardownOnlyKernel(artifactStore: artifactStore, modelDownloader: SpyModelDownloader())
    let handle = ArtifactWatchHandle()

    kernel.dispatch(Callable.Circuit.Artifact.unwatch, handle)
    try await Task.sleep(for: .milliseconds(50))

    #expect(artifactStore.unwatchedHandles == [handle])
}

// MARK: - Circuit.ModelDownload.release

@MainActor
@Test func releaseModelDownloadHandleDispatchesTheHandleUnchangedToInfrastructure() async throws {
    let modelDownloader = SpyModelDownloader()
    let kernel = makeTeardownOnlyKernel(artifactStore: SpyArtifactStore(), modelDownloader: modelDownloader)
    let handle = DownloadHandle()

    try await kernel.run(releaseModelDownloadHandlePipe(handle), handle)

    #expect(modelDownloader.cancelledHandles == [handle])
}

@MainActor
@Test func releaseModelDownloadHandleIsReachableViaDispatchLikeReleaseModelDownloadDrivesIt() async throws {
    // releaseModelDownload (DownloadModel.swift) reaches this saga via
    // kernel.dispatch, not kernel.call — the fire-and-forget teardown path.
    let modelDownloader = SpyModelDownloader()
    let kernel = makeTeardownOnlyKernel(artifactStore: SpyArtifactStore(), modelDownloader: modelDownloader)
    let handle = DownloadHandle()

    kernel.dispatch(Callable.Circuit.ModelDownload.release, handle)
    try await Task.sleep(for: .milliseconds(50))

    #expect(modelDownloader.cancelledHandles == [handle])
}
