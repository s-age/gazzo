import Foundation
import Testing
import Contract
@testable import Infrastructure

// MARK: - ModelDownloading (ModelDownloader), model downloader card
//
// Same temp-root idiom as `ArtifactStoreTests.swift`: a scratch
// `~/.gazzo`-shaped directory per test, never the real one — and **never
// the real network**: every component URL is a `file://` fixture, so the
// event sequencing, the staging→rename discipline and the failure cleanup
// are what these tests exercise (URLSession serves file URLs through the
// same download-task machinery the https presets ride).

private func makeFixtureRoot() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-modeldownload-\(UUID().uuidString)", isDirectory: true)
}

/// A downloadable fixture component: writes `content` under the root's
/// `upstream/` directory (a stand-in for the distribution server) and
/// returns a component whose SAVE name deliberately differs where the test
/// wants to prove normalization.
private func makeComponent(
    root: URL, upstreamName: String, saveName: String, content: String
) throws -> ModelDownloadComponent {
    let upstream = root.appendingPathComponent("upstream", isDirectory: true)
    try FileManager.default.createDirectory(at: upstream, withIntermediateDirectories: true)
    let source = upstream.appendingPathComponent(upstreamName)
    try Data(content.utf8).write(to: source)
    return ModelDownloadComponent(
        url: source, saveName: saveName, role: upstreamName, estimatedBytes: Int64(content.utf8.count)
    )
}

private func makePreset(
    directoryName: String = "flux1-schnell", components: [ModelDownloadComponent]
) -> ModelDownloadPreset {
    ModelDownloadPreset(
        id: "test-preset", displayName: "Test Preset",
        directoryName: directoryName, components: components
    )
}

/// Drain the run's events to (and including) its terminal chunk.
private func drainEvents(
    _ downloader: any ModelDownloading, _ handle: DownloadHandle
) async throws -> [ModelDownloadEvent] {
    var events: [ModelDownloadEvent] = []
    while true {
        let event = try await downloader.nextEvent(handle)
        events.append(event)
        switch event {
        case .completed, .failed, .cancelled:
            return events
        case .progress, .componentDone:
            continue
        }
    }
}

// MARK: - The happy path: staging → rename, save-name normalization

@Test func aCompletedDownloadLandsEveryComponentUnderTheNormalizedSaveNames() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    // The t5 component mirrors the real preset's normalization: the
    // distribution basename would never match the catalog's `t5xxl*`
    // heuristic — the save name is where the convention is enforced.
    let preset = makePreset(components: [
        try makeComponent(root: root, upstreamName: "flux1-schnell-q4_0.gguf", saveName: "flux1-schnell-q4_0.gguf", content: "diffusion-weights"),
        try makeComponent(root: root, upstreamName: "t5-v1_1-xxl-encoder-Q8_0.gguf", saveName: "t5xxl-q8_0.gguf", content: "t5-weights"),
    ])
    let downloader = makeModelDownloader(root: root)

    let handle = try await downloader.start(preset)
    let events = try await drainEvents(downloader, handle)

    #expect(events.last == .completed)
    // Component completions arrive in preset order.
    let doneIndexes = events.compactMap { event -> Int? in
        if case .componentDone(let index) = event { return index }
        return nil
    }
    #expect(doneIndexes == [0, 1])

    let installed = root
        .appendingPathComponent("models", isDirectory: true)
        .appendingPathComponent("flux1-schnell", isDirectory: true)
    #expect(FileManager.default.fileExists(atPath: installed.appendingPathComponent("flux1-schnell-q4_0.gguf").path))
    #expect(FileManager.default.fileExists(atPath: installed.appendingPathComponent("t5xxl-q8_0.gguf").path))
    #expect(
        try String(contentsOf: installed.appendingPathComponent("t5xxl-q8_0.gguf"), encoding: .utf8)
            == "t5-weights"
    )
    // No staging residue survives a completed run.
    let staging = root
        .appendingPathComponent("models", isDirectory: true)
        .appendingPathComponent(".staging", isDirectory: true)
        .appendingPathComponent("flux1-schnell", isDirectory: true)
    #expect(!FileManager.default.fileExists(atPath: staging.path))
}

@Test func aStaleStagingResidueFromAnEarlierAttemptDoesNotPolluteTheInstall() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    // A crashed/failed earlier attempt left half a component behind.
    let residue = root
        .appendingPathComponent("models", isDirectory: true)
        .appendingPathComponent(".staging", isDirectory: true)
        .appendingPathComponent("flux1-schnell", isDirectory: true)
    try FileManager.default.createDirectory(at: residue, withIntermediateDirectories: true)
    try Data("torn-half-download".utf8).write(to: residue.appendingPathComponent("junk.gguf"))

    let preset = makePreset(components: [
        try makeComponent(root: root, upstreamName: "ae.safetensors", saveName: "ae.safetensors", content: "vae"),
    ])
    let downloader = makeModelDownloader(root: root)
    let events = try await drainEvents(downloader, try await downloader.start(preset))

    #expect(events.last == .completed)
    let installed = root
        .appendingPathComponent("models", isDirectory: true)
        .appendingPathComponent("flux1-schnell", isDirectory: true)
    #expect(FileManager.default.fileExists(atPath: installed.appendingPathComponent("ae.safetensors").path))
    #expect(!FileManager.default.fileExists(atPath: installed.appendingPathComponent("junk.gguf").path))
}

// MARK: - Prechecks

@Test func startRefusesWhenTheModelDirectoryAlreadyExists() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let installed = root
        .appendingPathComponent("models", isDirectory: true)
        .appendingPathComponent("flux1-schnell", isDirectory: true)
    try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)

    let preset = makePreset(components: [
        try makeComponent(root: root, upstreamName: "ae.safetensors", saveName: "ae.safetensors", content: "vae"),
    ])
    let downloader = makeModelDownloader(root: root)
    await #expect(throws: ModelAlreadyInstalledError(directory: "flux1-schnell")) {
        _ = try await downloader.start(preset)
    }
}

@Test func startRefusesWhenTheVolumeCannotHoldTheEstimatedTotal() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    // An estimate no real volume satisfies — the check must throw before
    // any network/file I/O (no staging directory appears).
    let preset = makePreset(components: [
        ModelDownloadComponent(
            url: URL(fileURLWithPath: "/nonexistent"), saveName: "big.gguf",
            role: "Diffusion", estimatedBytes: Int64.max / 2
        ),
    ])
    let downloader = makeModelDownloader(root: root)
    await #expect(throws: ModelDownloadDiskFullError.self) {
        _ = try await downloader.start(preset)
    }
    let staging = root
        .appendingPathComponent("models", isDirectory: true)
        .appendingPathComponent(".staging", isDirectory: true)
        .appendingPathComponent("flux1-schnell", isDirectory: true)
    #expect(!FileManager.default.fileExists(atPath: staging.path))
}

// MARK: - Failure cleanup

@Test func aFailedComponentEndsTheRunFailedAndCleansTheStagingDirectory() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let preset = makePreset(components: [
        try makeComponent(root: root, upstreamName: "ae.safetensors", saveName: "ae.safetensors", content: "vae"),
        ModelDownloadComponent(
            url: root.appendingPathComponent("upstream/never-written.gguf"),
            saveName: "flux1-schnell-q4_0.gguf", role: "Diffusion", estimatedBytes: 16
        ),
    ])
    let downloader = makeModelDownloader(root: root)
    let events = try await drainEvents(downloader, try await downloader.start(preset))

    guard case .failed = events.last else {
        Issue.record("expected a .failed terminal, got \(String(describing: events.last))")
        return
    }
    // The first component DID land in staging before the second failed —
    // and the cleanup removed all of it; nothing reached models/.
    let modelsRoot = root.appendingPathComponent("models", isDirectory: true)
    #expect(!FileManager.default.fileExists(
        atPath: modelsRoot.appendingPathComponent("flux1-schnell", isDirectory: true).path
    ))
    #expect(!FileManager.default.fileExists(
        atPath: modelsRoot
            .appendingPathComponent(".staging", isDirectory: true)
            .appendingPathComponent("flux1-schnell", isDirectory: true).path
    ))
}

// MARK: - Handle lifecycle

@Test func nextEventAfterTheTerminalChunkThrowsUnknownHandle() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let preset = makePreset(components: [
        try makeComponent(root: root, upstreamName: "ae.safetensors", saveName: "ae.safetensors", content: "vae"),
    ])
    let downloader = makeModelDownloader(root: root)
    let handle = try await downloader.start(preset)
    _ = try await drainEvents(downloader, handle)

    await #expect(throws: ModelDownloadHandleUnknownError(handle: handle)) {
        _ = try await downloader.nextEvent(handle)
    }
}

@Test func cancelOfAnUnknownHandleIsANoOp() async throws {
    let root = makeFixtureRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let downloader = makeModelDownloader(root: root)
    await downloader.cancel(DownloadHandle())
}
