import Foundation
import Testing
import Kernel
import Contract
import Circuit
import Driver

// MARK: - Stream liveness harness
//
// Reproduces the divert loop end-to-end with a real kernel, real Circuit,
// and real Compute, driven by a scripted in-memory agent that emits
// stream-json lines with real delays (a tool-shaped run: init, thinking,
// tool_use, a big tool_result, ..., final text, result). Samples
// ConversationState while the run is in flight: a live loop shows turns
// appearing between the delays, while a stalled loop shows zero turns until
// the stream closes.

private actor ScriptedAgent: AgentProcessing {
    struct Step {
        let delayMs: Int
        let chunk: StreamChunk
    }

    private let steps: [Step]
    private var cursor = 0
    private let handle = StreamHandle()

    init(steps: [Step]) {
        self.steps = steps
    }

    func spawn(_ spec: SpawnSpec) async throws -> StreamHandle { handle }

    func readLine(_ handle: StreamHandle) async throws -> StreamChunk {
        guard cursor < steps.count else { return .eof(exitCode: 0, stderr: nil) }
        let step = steps[cursor]
        cursor += 1
        try await Task.sleep(for: .milliseconds(step.delayMs))
        return step.chunk
    }

    func stop(_ handle: StreamHandle) async throws {}
}

private struct InMemorySessionStore: SessionStoring {
    func listManaged() async throws -> [SessionMeta] { [] }
    func save(_ meta: SessionMeta) async throws {}
    func resolve(_ ref: SessionRef) async throws -> SessionMeta? { nil }
    func requireUnmanaged(_ id: SessionID) async throws {}
    func delete(_ id: SessionID) async throws {}
}

private struct UnusedHistoryStore: HistoryStoring {
    func list(_ scope: HistoryScope) async throws -> [SessionFileRef] { [] }
    func resolveRef(_ payload: ResolveHistoryRefPayload) async throws -> SessionFileRef? { nil }
    func read(_ ref: SessionFileRef) async throws -> SessionRaw? { SessionRaw(ref: ref, lines: []) }
    func index(_ ref: SessionFileRef) async throws -> SessionRawIndexed {
        SessionRawIndexed(ref: ref, stamp: IndexStamp(size: 0, modifiedAt: Date()), lines: [], ranges: [])
    }
    func readSlices(_ payload: ReadSlicesPayload) async throws -> [String] { [] }
    func watch(_ ref: SessionFileRef) async throws -> WatchHandle? { fatalError("unused") }
    func nextChange(_ handle: WatchHandle) async throws -> SessionFileChangeSignal { fatalError("unused") }
    func unwatch(_ handle: WatchHandle) async {}
}

private struct NoopPermissionsStore: PermissionsStoring {
    func listRequests() async throws -> [PermissionRequest] { [] }
    func respond(_ payload: RespondPermissionPayload) async throws {}
    func sweep() async throws {}
}

private struct NoopChoicesStore: ChoicesStoring {
    func listRequests() async throws -> [ChoiceRequest] { [] }
    func respond(_ payload: RespondChoicePayload) async throws {}
    func sweep() async throws {}
}

private struct NoopSettingsStore: SettingsStoring {
    func load() async throws -> GazzoSettings { GazzoSettings() }
    func save(_ settings: GazzoSettings) async throws {}
}

private struct NoopFileListing: FileListing {
    func listFiles(_ cwd: URL) async throws -> [WorkspaceFile] { [] }
    func requireCwd(_ cwd: String) async throws {}
    func listDirectory(_ dir: URL) async -> [WorkspaceFile] { [] }
}

private struct NoopImageGenEngine: ImageGenProcessing {
    func listModels() async throws -> [ModelRef] { [] }
    func loadModel(_ ref: ModelRef) async throws {}
    func unloadModel() async throws {}
    func startGeneration(_ payload: StartGenerationPayload) async throws {}
    func nextEvent(_ jobID: GenJobID) async throws -> ImageGenChunk { .cancelled }
    func cancelGeneration() async throws {}
}

private struct NoopSubagentStore: SubagentStoring {
    func listSubagents(_ sessionID: SessionID) async throws -> [SubagentFileRef] { [] }
    func readSubagentMeta(_ ref: SubagentFileRef) async throws -> Data? { fatalError("unused") }
    func watchSubagents(_ sessionID: SessionID) async throws -> SubagentWatchHandle { fatalError("unused") }
    func nextSubagentChange(_ handle: SubagentWatchHandle) async throws -> SubagentWatchSignal { fatalError("unused") }
    func unwatchSubagents(_ handle: SubagentWatchHandle) async {}
}

private struct NoopArtifactStore: ArtifactStoring {
    func scan() async throws -> [ArtifactFileEntry] { [] }
    func delete(_ id: ArtifactID) async throws {}
    func export(_ payload: ExportArtifactPayload) async throws {}
    func watch() async throws -> ArtifactWatchHandle { ArtifactWatchHandle() }
    func nextChange(_ handle: ArtifactWatchHandle) async throws -> ArtifactWatchSignal { .stopped }
    func unwatch(_ handle: ArtifactWatchHandle) async {}
}

private struct NoopModelDownloader: ModelDownloading {
    func start(_ preset: ModelDownloadPreset) async throws -> DownloadHandle { DownloadHandle() }
    func nextEvent(_ handle: DownloadHandle) async throws -> ModelDownloadEvent { .cancelled }
    func cancel(_ handle: DownloadHandle) async {}
}

private struct NoopTurnImageCacheStore: TurnImageCaching {
    func write(_ payload: TurnImageCacheWritePayload) async throws -> String { "" }
    func sweep(_ sessionID: SessionID) async throws {}
}

private let sid: SessionID = "AAAAAAAA-0000-0000-0000-000000000000"

private func line(_ object: [String: Any]) -> StreamChunk {
    .line(String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!)
}

/// A tool-shaped scripted run, ~2.1s wall clock end to end.
private func toolShapedSteps() -> [ScriptedAgent.Step] {
    let bigResult = String(repeating: "x", count: 120_000) // > one pipe buffer, like a Read result
    return [
        .init(delayMs: 100, chunk: line([
            "type": "system", "subtype": "init", "session_id": sid,
            "model": "claude-test", "mcp_servers": [["name": "gazzo", "status": "connected"]],
        ])),
        .init(delayMs: 300, chunk: line([
            "type": "assistant",
            "message": ["id": "m1", "content": [["type": "thinking", "thinking": "hmm"]]],
        ])),
        .init(delayMs: 300, chunk: line([
            "type": "assistant",
            "message": ["id": "m1", "content": [["type": "tool_use", "id": "t1", "name": "Read", "input": ["file_path": "/tmp/a"]]]],
        ])),
        .init(delayMs: 300, chunk: line([
            "type": "user",
            "message": ["content": [["type": "tool_result", "tool_use_id": "t1", "content": bigResult]]],
        ])),
        .init(delayMs: 300, chunk: line([
            "type": "assistant",
            "message": ["id": "m2", "content": [["type": "tool_use", "id": "t2", "name": "Bash", "input": ["command": "true"]]]],
        ])),
        .init(delayMs: 300, chunk: line([
            "type": "user",
            "message": ["content": [["type": "tool_result", "tool_use_id": "t2", "content": "ok"]]],
        ])),
        .init(delayMs: 300, chunk: line([
            "type": "assistant",
            "message": ["id": "m3", "content": [["type": "text", "text": "final answer"]]],
        ])),
        .init(delayMs: 300, chunk: line([
            "type": "result", "subtype": "success", "is_error": false, "result": "final answer",
        ])),
    ]
}

@Test @MainActor func theDivertLoopPublishesTurnsWhileTheChildIsStillStreaming() async throws {
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(SpyState())
    bufferBuilder.allocate(SessionsState())
    bufferBuilder.allocate(ConversationState())
    bufferBuilder.allocate(ActiveRunsState())
    bufferBuilder.allocate(PermissionsState())
    bufferBuilder.allocate(ChoicesState())
    bufferBuilder.allocate(SearchState())
    bufferBuilder.allocate(SettingsState())
    bufferBuilder.allocate(FileMentionState())
    bufferBuilder.allocate(SubagentsState())

    let builder = KernelBuilder()
    wireAllDrivers(
        into: builder,
        historyStore: UnusedHistoryStore(),
        sessionStore: InMemorySessionStore(),
        agent: ScriptedAgent(steps: toolShapedSteps()),
        permissionsStore: NoopPermissionsStore(),
        choicesStore: NoopChoicesStore(),
        settingsStore: NoopSettingsStore(),
        fileListing: NoopFileListing(),
        subagentStore: NoopSubagentStore(),
        imageGen: NoopImageGenEngine(),
        artifactStore: NoopArtifactStore(),
        modelDownloader: NoopModelDownloader(),
        turnImageCacheStore: NoopTurnImageCacheStore()
    )
    let kernel = builder.build(buffer: bufferBuilder.build())

    let clock = ContinuousClock()
    let start = clock.now

    let run = Task {
        try await kernel.call(Callable.Circuit.Agent.start, StartAgentPayload(
            sessionID: sid, prompt: "diagnose", model: .haiku, cwd: "/tmp"
        ))
    }

    // Sample the buffer while the scripted stream is in flight.
    var observations: [(ms: Int, turns: Int, settled: Bool)] = []
    while true {
        let state = await kernel.buffer.read(ConversationState.self)
        let turns = state.turns[sid]?.count ?? 0
        let status = state.status[sid]
        let settled = { if case .streaming = status ?? .streaming { return false } else { return true } }()
        let elapsed = Int((clock.now - start) / .milliseconds(1))
        if observations.last?.turns != turns || observations.last?.settled != settled {
            observations.append((elapsed, turns, settled))
        }
        if settled { break }
        if elapsed > 15_000 { break } // watchdog
        try await Task.sleep(for: .milliseconds(50))
    }
    _ = try? await run.value

    // The success-path release (releaseRun -> kernel.dispatch(Circuit.Agent.stop))
    // lives in streamLoopPipe's own terminal effect, not in startAgent's own
    // executor — this real end-to-end run is the direct evidence it still
    // fires. dispatch is fire-and-forget (a serial bus), so poll briefly
    // rather than asserting immediately after kernel.call returns.
    var releasedWithin: Bool = false
    for _ in 0..<40 {
        if await kernel.buffer.read(ActiveRunsState.self).handles[sid] == nil {
            releasedWithin = true
            break
        }
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(releasedWithin, "ActiveRunsState.handles[sid] never cleared — the tail-ized release (Circuit.Agent.stop dispatch) did not fire after the run settled")

    print("liveness trace (ms, turns, settled): \(observations)")

    // The scripted run takes ~2.1s. A LIVE loop must have published the first
    // streamed turn well before the stream closed; the incident shape puts
    // every turn at the very end.
    let settledAt = observations.last(where: { $0.settled })?.ms ?? 0
    let firstTurnAt = observations.first(where: { $0.turns > 0 })?.ms
    #expect(firstTurnAt != nil, "no turn was ever published")
    if let firstTurnAt {
        #expect(
            firstTurnAt < settledAt - 800,
            "turns only appeared at the end of the stream (burst drain) — first turn at \(firstTurnAt)ms, settled at \(settledAt)ms"
        )
    }
}
