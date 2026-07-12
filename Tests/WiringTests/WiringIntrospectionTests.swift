#if DEBUG
import Foundation
import Testing
import Kernel
import Contract
import Circuit
import Driver

// MARK: - Wiring-only stubs

// `wireAllDrivers` needs device *instances* to bind, but these tests read only
// the bound key set — no handler is ever invoked, so the stubs are unreachable
// (and never touch the real `~/.gazzo` / `~/.claude`).

private struct UnreachableHistoryStore: HistoryStoring {
    func list(_ scope: HistoryScope) async throws -> [SessionFileRef] { fatalError("wiring-only stub — never invoked") }
    func resolveRef(_ payload: ResolveHistoryRefPayload) async throws -> SessionFileRef? { fatalError("wiring-only stub — never invoked") }
    func read(_ ref: SessionFileRef) async throws -> SessionRaw? { fatalError("wiring-only stub — never invoked") }
    func index(_ ref: SessionFileRef) async throws -> SessionRawIndexed { fatalError("wiring-only stub — never invoked") }
    func readSlices(_ payload: ReadSlicesPayload) async throws -> [String] { fatalError("wiring-only stub — never invoked") }
    func watch(_ ref: SessionFileRef) async throws -> WatchHandle? { fatalError("wiring-only stub — never invoked") }
    func nextChange(_ handle: WatchHandle) async throws -> SessionFileChangeSignal { fatalError("wiring-only stub — never invoked") }
    func unwatch(_ handle: WatchHandle) async { fatalError("wiring-only stub — never invoked") }
}

private struct UnreachableSessionStore: SessionStoring {
    func listManaged() async throws -> [SessionMeta] { fatalError("wiring-only stub — never invoked") }
    func save(_ meta: SessionMeta) async throws { fatalError("wiring-only stub — never invoked") }
    func resolve(_ ref: SessionRef) async throws -> SessionMeta? { fatalError("wiring-only stub — never invoked") }
    func requireUnmanaged(_ id: SessionID) async throws { fatalError("wiring-only stub — never invoked") }
    func delete(_ id: SessionID) async throws { fatalError("wiring-only stub — never invoked") }
}

private struct UnreachableCLIAgent: AgentProcessing {
    func spawn(_ spec: SpawnSpec) async throws -> StreamHandle { fatalError("wiring-only stub — never invoked") }
    func readLine(_ handle: StreamHandle) async throws -> StreamChunk { fatalError("wiring-only stub — never invoked") }
    func stop(_ handle: StreamHandle) async throws { fatalError("wiring-only stub — never invoked") }
}

private struct UnreachablePermissionsStore: PermissionsStoring {
    func listRequests() async throws -> [PermissionRequest] { fatalError("wiring-only stub — never invoked") }
    func respond(_ payload: RespondPermissionPayload) async throws { fatalError("wiring-only stub — never invoked") }
    func sweep() async throws { fatalError("wiring-only stub — never invoked") }
}

private struct UnreachableSettingsStore: SettingsStoring {
    func load() async throws -> GazzoSettings { fatalError("wiring-only stub — never invoked") }
    func save(_ settings: GazzoSettings) async throws { fatalError("wiring-only stub — never invoked") }
}

private struct UnreachableChoicesStore: ChoicesStoring {
    func listRequests() async throws -> [ChoiceRequest] { fatalError("wiring-only stub — never invoked") }
    func respond(_ payload: RespondChoicePayload) async throws { fatalError("wiring-only stub — never invoked") }
    func sweep() async throws { fatalError("wiring-only stub — never invoked") }
}

private struct UnreachableFileListing: FileListing {
    func listFiles(_ cwd: URL) async throws -> [WorkspaceFile] { fatalError("wiring-only stub — never invoked") }
    func requireCwd(_ cwd: String) async throws { fatalError("wiring-only stub — never invoked") }
    func listDirectory(_ dir: URL) async -> [WorkspaceFile] { fatalError("wiring-only stub — never invoked") }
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
    func listSubagents(_ sessionID: SessionID) async throws -> [SubagentFileRef] { fatalError("wiring-only stub — never invoked") }
    func readSubagentMeta(_ ref: SubagentFileRef) async throws -> Data? { fatalError("wiring-only stub — never invoked") }
    func watchSubagents(_ sessionID: SessionID) async throws -> SubagentWatchHandle { fatalError("wiring-only stub — never invoked") }
    func nextSubagentChange(_ handle: SubagentWatchHandle) async throws -> SubagentWatchSignal { fatalError("wiring-only stub — never invoked") }
    func unwatchSubagents(_ handle: SubagentWatchHandle) async { fatalError("wiring-only stub — never invoked") }
}

private struct UnreachableArtifactStore: ArtifactStoring {
    func scan() async throws -> [ArtifactFileEntry] { fatalError("wiring-only stub — never invoked") }
    func delete(_ id: ArtifactID) async throws { fatalError("wiring-only stub — never invoked") }
    func export(_ payload: ExportArtifactPayload) async throws { fatalError("wiring-only stub — never invoked") }
    func watch() async throws -> ArtifactWatchHandle { fatalError("wiring-only stub — never invoked") }
    func nextChange(_ handle: ArtifactWatchHandle) async throws -> ArtifactWatchSignal { fatalError("wiring-only stub — never invoked") }
    func unwatch(_ handle: ArtifactWatchHandle) async { fatalError("wiring-only stub — never invoked") }
}

private struct UnreachableModelDownloader: ModelDownloading {
    func start(_ preset: ModelDownloadPreset) async throws -> DownloadHandle { fatalError("wiring-only stub — never invoked") }
    func nextEvent(_ handle: DownloadHandle) async throws -> ModelDownloadEvent { fatalError("wiring-only stub — never invoked") }
    func cancel(_ handle: DownloadHandle) async { fatalError("wiring-only stub — never invoked") }
}

private struct UnreachableTurnImageCacheStore: TurnImageCaching {
    func write(_ payload: TurnImageCacheWritePayload) async throws -> String { fatalError("wiring-only stub — never invoked") }
    func sweep(_ sessionID: SessionID) async throws { fatalError("wiring-only stub — never invoked") }
}

/// Every symbol id the real Driver manifest binds — the compile-derived truth
/// (`@callable` emits one `register` per port requirement, so this set cannot
/// under-count a wired device's endpoints; the remaining hole is a whole
/// device's forgotten `wire` line, covered below).
func boundSymbolIDs() -> Set<String> {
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
        artifactStore: UnreachableArtifactStore(),
        modelDownloader: UnreachableModelDownloader(),
        turnImageCacheStore: UnreachableTurnImageCacheStore()
    )
    return builder.boundSymbolIDs
}

/// Flatten a pipe's stage tree — `fork` branches are sub-pipes whose stages
/// (including nested `divertsTo` hints) must be visited too.
private func allDescriptors(in stages: [StageDescriptor]) -> [StageDescriptor] {
    stages.flatMap { [$0] + $0.branches.flatMap { allDescriptors(in: $0) } }
}

// MARK: - Wiring exhaustiveness

// The generated symbols are referenced through the `Callable` facade, so an id
// here can't be typo'd — the compiler proves each entry names a real endpoint.
// When a port gains a requirement, add its symbol to this list in the same
// change (the reverse direction — a bound id nobody declared — is impossible:
// only `@callable`-generated `wire` calls can register).

@Test func everyDeclaredSymbolIDIsBound() {
    let declared: Set<String> = [
        Callable.Circuit.Spy.fetchSessions.id,
        Callable.Circuit.Spy.loadMoreSessions.id,
        Callable.Circuit.Spy.selectSession.id,
        Callable.Circuit.Spy.importSession.id,
        Callable.Circuit.Search.catalog.id,
        Callable.Circuit.Agent.start.id,
        Callable.Circuit.Agent.resume.id,
        Callable.Circuit.Agent.rewind.id,
        Callable.Circuit.Agent.stop.id,
        Callable.Circuit.Sessions.hydrate.id,
        Callable.Circuit.Sessions.loadConversation.id,
        Callable.Circuit.Sessions.loadOlderTurns.id,
        Callable.Circuit.Sessions.loadToolDetail.id,
        Callable.Circuit.Sessions.delete.id,
        Callable.Circuit.Sessions.rename.id,
        Callable.Circuit.Sessions.watchSession.id,
        Callable.Circuit.Sessions.unwatchSession.id,
        Callable.Circuit.Permissions.ingest.id,
        Callable.Circuit.Permissions.respond.id,
        Callable.Circuit.Choices.ingest.id,
        Callable.Circuit.Choices.respond.id,
        Callable.Circuit.Settings.load.id,
        Callable.Circuit.Settings.save.id,
        Callable.Circuit.FileMention.search.id,
        Callable.Circuit.Artifact.scan.id,
        Callable.Circuit.Artifact.delete.id,
        Callable.Circuit.Artifact.export.id,
        Callable.Circuit.Artifact.watch.id,
        Callable.Circuit.ModelDownload.download.id,
        Callable.Circuit.ModelDownload.cancel.id,
        Callable.Circuit.Subagent.watchSubagents.id,
        Callable.Circuit.Subagent.loadConversation.id,
        Callable.Circuit.Subagent.watchTranscript.id,
        Callable.Circuit.Subagent.releaseConversation.id,
        Callable.Compute.History.summarize.id,
        Callable.Compute.History.parseConversation.id,
        Callable.Compute.History.match.id,
        Callable.Compute.History.importedMeta.id,
        Callable.Compute.History.digest.id,
        Callable.Compute.History.parseTurnSlices.id,
        Callable.Compute.History.decodeToolDetail.id,
        Callable.Compute.Stream.parseEvent.id,
        Callable.Compute.Stream.loopVerdict.id,
        Callable.Compute.Stream.mcpServerFailureWarning.id,
        Callable.Compute.Stream.enrichedFailureReason.id,
        Callable.Compute.Agent.startPlan.id,
        Callable.Compute.Agent.resumePlan.id,
        Callable.Compute.Agent.rewindPlan.id,
        Callable.Compute.Agent.reconciledMeta.id,
        Callable.Compute.Sessions.deleteVerdict.id,
        Callable.Compute.Sessions.hydrationVerdict.id,
        Callable.Compute.Sessions.renamedMeta.id,
        Callable.Compute.Sessions.olderPage.id,
        Callable.Compute.Sessions.toolDetailRequest.id,
        Callable.Compute.Search.mergeCatalogHits.id,
        Callable.Compute.FileMention.score.id,
        Callable.Compute.FileMention.resolveNavigation.id,
        Callable.Compute.FileMention.applyDisplayPrefix.id,
        Callable.Compute.ImageGen.normalize.id,
        Callable.Compute.Artifact.pair.id,
        Callable.Compute.Subagent.decodeMeta.id,
        Callable.Compute.Subagent.diffSubagents.id,
        Callable.Compute.Subagent.detectCompletions.id,
        Callable.Infrastructure.Files.listFiles.id,
        Callable.Infrastructure.Files.requireCwd.id,
        Callable.Infrastructure.Files.listDirectory.id,
        Callable.Infrastructure.History.list.id,
        Callable.Infrastructure.History.resolveRef.id,
        Callable.Infrastructure.History.read.id,
        Callable.Infrastructure.History.index.id,
        Callable.Infrastructure.History.readSlices.id,
        Callable.Infrastructure.History.watch.id,
        Callable.Infrastructure.History.nextChange.id,
        Callable.Infrastructure.History.unwatch.id,
        Callable.Infrastructure.Sessions.listManaged.id,
        Callable.Infrastructure.Sessions.save.id,
        Callable.Infrastructure.Sessions.resolve.id,
        Callable.Infrastructure.Sessions.requireUnmanaged.id,
        Callable.Infrastructure.Sessions.delete.id,
        Callable.Infrastructure.Agent.spawn.id,
        Callable.Infrastructure.Agent.readLine.id,
        Callable.Infrastructure.Agent.stop.id,
        Callable.Infrastructure.Permissions.listRequests.id,
        Callable.Infrastructure.Permissions.respond.id,
        Callable.Infrastructure.Permissions.sweep.id,
        Callable.Infrastructure.Choices.listRequests.id,
        Callable.Infrastructure.Choices.respond.id,
        Callable.Infrastructure.Choices.sweep.id,
        Callable.Infrastructure.Settings.load.id,
        Callable.Infrastructure.Settings.save.id,
        Callable.Infrastructure.ImageGen.listModels.id,
        Callable.Infrastructure.ImageGen.loadModel.id,
        Callable.Infrastructure.ImageGen.unloadModel.id,
        Callable.Infrastructure.ImageGen.startGeneration.id,
        Callable.Infrastructure.ImageGen.nextEvent.id,
        Callable.Infrastructure.ImageGen.cancelGeneration.id,
        Callable.Infrastructure.ModelDownload.start.id,
        Callable.Infrastructure.ModelDownload.nextEvent.id,
        Callable.Infrastructure.ModelDownload.cancel.id,
        Callable.Infrastructure.Artifact.scan.id,
        Callable.Infrastructure.Artifact.delete.id,
        Callable.Infrastructure.Artifact.export.id,
        Callable.Infrastructure.Artifact.watch.id,
        Callable.Infrastructure.Artifact.nextChange.id,
        Callable.Infrastructure.Artifact.unwatch.id,
        Callable.Infrastructure.Subagent.listSubagents.id,
        Callable.Infrastructure.Subagent.readSubagentMeta.id,
        Callable.Infrastructure.Subagent.watchSubagents.id,
        Callable.Infrastructure.Subagent.nextSubagentChange.id,
        Callable.Infrastructure.Subagent.unwatchSubagents.id,
    ]
    let missing = declared.subtracting(boundSymbolIDs()).sorted()
    #expect(
        missing.isEmpty,
        "Declared symbols with no binding after wireAllDrivers — a device's wire line is missing in Driver/Wiring.swift: \(missing)"
    )
}

// MARK: - WiringIntrospection exhaustiveness

// `circuitWiringIntrospection()` is a hand-maintained list; forgetting an entry
// would drop the pipeline from the wiring graph with no compile-time or runtime
// signal. These tests turn that silent omission — and the reverse drift, a stale
// entry surviving its endpoint — into CI failures by cross-checking the list
// against the `Circuit.*` keys the real Driver manifest binds.

@Test func everyCircuitEndpointHasAnIntrospectionEntry() {
    let bound = boundSymbolIDs().filter { $0.hasPrefix("Circuit.") }
    let registered = Set(circuitWiringIntrospection().map(\.key))
    let missing = bound.subtracting(registered).sorted()
    #expect(
        missing.isEmpty,
        "Circuit endpoints absent from circuitWiringIntrospection() — add a PipeDescriptor(…) in Circuit/WiringIntrospection.swift: \(missing)"
    )
}

@Test func everyIntrospectionEntryBacksARealCircuitEndpointOrDivertTarget() {
    // An entry is justified by a bound `Circuit.*` endpoint — or by being the
    // named `.divert` target of *another* entry (e.g. `Circuit.Agent.streamLoop`,
    // the shared loop both start and resume jump into: a real pipeline, but not
    // a dispatch endpoint). Self-hints don't count, so a loop entry whose every
    // referrer is removed goes back to being flagged stale.
    let bound = boundSymbolIDs().filter { $0.hasPrefix("Circuit.") }
    let catalog = circuitWiringIntrospection()
    let registered = Set(catalog.map(\.key))
    let divertTargets = Set(catalog.flatMap { entry in
        allDescriptors(in: entry.stages).flatMap(\.divertsTo).filter { $0 != entry.key }
    })
    let stale = registered.subtracting(bound).subtracting(divertTargets).sorted()
    #expect(
        stale.isEmpty,
        "circuitWiringIntrospection() keys with no wired Circuit endpoint (nor divert referrer) behind them — remove or fix the entry: \(stale)"
    )
}

@Test func introspectionKeysAreUnique() {
    let keys = circuitWiringIntrospection().map(\.key)
    let duplicates = Dictionary(grouping: keys, by: { $0 }).filter { $1.count > 1 }.keys.sorted()
    #expect(duplicates.isEmpty, "Duplicate circuitWiringIntrospection() keys: \(duplicates)")
}

@Test func divertHintsResolveToCatalogKeys() {
    // `divertsTo` is author-named, never derived — the wiring graph renders an
    // unresolved hint as a dim "possibly stale" chip. Fail it here instead.
    let catalog = Set(circuitWiringIntrospection().map(\.key))
    let unresolved = circuitWiringIntrospection().flatMap { entry in
        allDescriptors(in: entry.stages)
            .flatMap(\.divertsTo)
            .filter { !catalog.contains($0) }
            .map { "\(entry.key) divertsTo \($0)" }
    }
    #expect(
        unresolved.isEmpty,
        "divertsTo hints naming no pipeline in the catalog (stale key or missing entry): \(unresolved)"
    )
}
#endif
