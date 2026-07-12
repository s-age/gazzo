import Foundation
import Testing
import Kernel
import Contract
import Circuit
@testable import Presentation

// MARK: - TurnImageLoader ↔ Circuit.TurnImages.materialize integration
//
// `TurnImageLoader` no longer calls `Infrastructure.History.readSlices`/
// `Compute.History.decodeTurnImage` directly for a `.base64` ref — it
// dispatches `Circuit.TurnImages.materialize` and observes `TurnImagesState`
// via `awaitBufferCondition`. This is the integration test for that chain: a
// real Circuit saga (`materializeTurnImagePipe`, driven through the real,
// dispatch-bound `TurnImagesCircuit`), a real on-disk cache write (a temp
// directory, never `~/.gazzo`), and the real `TurnImageLoader` reading the
// materialized path back — proving the whole dispatch → materialize → disk
// cache → observe → `NSImage` read chain end to end, not just each piece in
// isolation.
//
// `Infrastructure.History.readSlices` and `Compute.History.decodeTurnImage`
// are hand-registered stubs here (the `WiringTests` family's own convention
// — every other file in this directory stubs Infrastructure/Compute rather
// than depending on those targets) rather than the real jsonl-parsing
// `HistoryCompute`: Compute's own parsing has its own dedicated coverage in
// `Tests/ComputeTests/TurnImageTests.swift`; what THIS test needs to prove
// is the drive-mode change (dispatch + observe, never `kernel.call`) and the
// disk round trip, so the decode stub returns real, valid PNG bytes
// directly — a successful `NSImage` decode at the far end is still a
// genuine, non-trivial signal that the whole chain actually moved real
// bytes through a real file, not just any placeholder.

/// A minimal valid 1x1 transparent PNG — real image bytes, so
/// `ArtifactThumbnailCache.decodeThumbnail`/`NSImage(contentsOf:)` at the far
/// end of the chain can actually succeed, proving the round trip end to end
/// rather than merely "some path was returned."
private let onePixelPNGBase64 =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="

private let testSessionID: SessionID = "s1"
private let statDate = Date(timeIntervalSince1970: 1_750_000_000)

/// Every method but `readSlices` is unreachable — the materialize saga's
/// head stage resolves the ref straight off `ConversationState.indexedRef`
/// (seeded directly into the test kernel's buffer), never `resolve`/`read`.
private struct StubHistoryStore: HistoryStoring {
    func list(_ scope: HistoryScope) async throws -> [SessionFileRef] { [] }
    func resolveRef(_ payload: ResolveHistoryRefPayload) async throws -> SessionFileRef? {
        fatalError("unreachable — materialize resolves via ConversationState.indexedRef, never resolveRef")
    }
    func read(_ ref: SessionFileRef) async throws -> SessionRaw? {
        fatalError("unreachable — materialize reads via readSlices, never read")
    }
    func index(_ ref: SessionFileRef) async throws -> SessionRawIndexed {
        fatalError("unreachable — materialize never indexes")
    }
    func readSlices(_ payload: ReadSlicesPayload) async throws -> [String] {
        ["<opaque line — the decode stub below ignores its content>"]
    }
    func watch(_ ref: SessionFileRef) async throws -> WatchHandle? {
        fatalError("unreachable — materialize never watches")
    }
    func nextChange(_ handle: WatchHandle) async throws -> SessionFileChangeSignal {
        fatalError("unreachable — materialize never watches")
    }
    func unwatch(_ handle: WatchHandle) async {}
}

/// A faithful, disk-backed test double for `Infrastructure.TurnImageCache` —
/// `WiringTests` never depends on `Infrastructure` (every file in this
/// directory stubs its own port conformances), so this reproduces the real
/// `TurnImageCacheStore` actor's exact contract (idempotent write under a
/// per-session subdirectory, sweep drops it) against a temp root.
private actor DiskTurnImageCacheStore: TurnImageCaching {
    private let cacheRoot: URL

    init(root: URL) {
        cacheRoot = root.appendingPathComponent("turn-image-cache", isDirectory: true)
    }

    func write(_ payload: TurnImageCacheWritePayload) async throws -> String {
        let sessionDirectory = cacheRoot.appendingPathComponent(payload.sessionID, isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDirectory, withIntermediateDirectories: true)
        let url = sessionDirectory.appendingPathComponent(payload.fileName)
        if !FileManager.default.fileExists(atPath: url.path) {
            try payload.data.write(to: url, options: .atomic)
        }
        return url.path
    }

    func sweep(_ sessionID: SessionID) async throws {
        try? FileManager.default.removeItem(at: cacheRoot.appendingPathComponent(sessionID, isDirectory: true))
    }
}

@MainActor
private func makeKernel(cacheRoot: URL, indexed: Bool) -> Kernel {
    let bufferBuilder = BufferBuilder()
    var conversation = ConversationState()
    if indexed {
        let ref = SessionFileRef(id: testSessionID, path: "/dev/null", modifiedAt: statDate)
        let stamp = IndexStamp(size: 4096, modifiedAt: statDate)
        conversation.indexedRef[testSessionID] = IndexedHistoryRef(ref: ref, stamp: stamp)
    }
    bufferBuilder.allocate(conversation)
    bufferBuilder.allocate(TurnImagesState())

    let builder = KernelBuilder()
    Callable.Infrastructure.History.wire(StubHistoryStore(), into: builder)
    builder.register(Callable.Compute.History.decodeTurnImage) { (_: DecodeTurnImagePayload) -> Data? in
        Data(base64Encoded: onePixelPNGBase64)
    }
    Callable.Infrastructure.TurnImageCache.wire(DiskTurnImageCacheStore(root: cacheRoot), into: builder)
    Callable.Circuit.TurnImages.wire(TurnImagesCircuit(), into: builder)
    return builder.build(buffer: bufferBuilder.build())
}

@MainActor
@Test func materializingABase64RefWritesDecodedBytesToDiskAndTheLoaderReadsThemBack() async throws {
    let tempRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-turn-image-materialize-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let kernel = makeKernel(cacheRoot: tempRoot, indexed: true)
    let loader = TurnImageLoader(kernel: kernel)
    let ref = TurnImageRef.base64(
        line: ByteRange(offset: 0, length: 10), imageIndex: 0, mediaType: "image/png"
    )

    // Full-size read: dispatches Circuit.TurnImages.materialize, awaits
    // TurnImagesState via awaitBufferCondition, resolves the disk-cache URL,
    // and decodes it. Real PNG bytes end to end, so a successful decode here
    // is genuine evidence the whole chain moved real bytes through a real
    // file — not just that some path came back.
    let image = await loader.fullImage(for: ref, in: testSessionID)
    #expect(image != nil, "materialize → disk cache → NSImage(contentsOf:) round trip failed")

    // The materialized file actually exists under the session's own cache
    // subdirectory (Infrastructure.TurnImageCache's contract), not merely
    // that SOME URL was returned.
    let sessionCacheDir = tempRoot.appendingPathComponent("turn-image-cache").appendingPathComponent(testSessionID)
    let contents = (try? FileManager.default.contentsOfDirectory(atPath: sessionCacheDir.path)) ?? []
    #expect(contents.count == 1, "expected exactly one materialized file under the session's cache subdirectory")

    // Idempotent: materializing again (a second thumbnail request for the
    // same ref — the grid-scroll re-request case) is a cheap buffer-read
    // no-op, per the saga's own head-stage guard — the SAME path resolves,
    // no second disk write.
    let again = await loader.fullImage(for: ref, in: testSessionID)
    #expect(again != nil)
    let contentsAfter = (try? FileManager.default.contentsOfDirectory(atPath: sessionCacheDir.path)) ?? []
    #expect(contentsAfter == contents, "a second materialize for the same ref must not write a second file")

    // quickLookURL resolves through the SAME materialized cache file now —
    // no separate ad-hoc temp-file write (the old per-ref QuickLook path
    // has been retired).
    let quickLookURL = await loader.quickLookURL(for: ref, in: testSessionID)
    #expect(quickLookURL?.path == sessionCacheDir.appendingPathComponent(contents[0]).path)
}

@MainActor
@Test func aRefFromANeverHydratedSessionMaterializesAsMissingNeverHangs() async throws {
    let tempRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-turn-image-materialize-missing-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    // indexed: false — ConversationState.indexedRef has no entry for this
    // session, the "never-digested session" defense materializeTurnImagePipe's
    // head Switch names explicitly.
    let kernel = makeKernel(cacheRoot: tempRoot, indexed: false)
    let loader = TurnImageLoader(kernel: kernel)
    let ref = TurnImageRef.base64(
        line: ByteRange(offset: 0, length: 10), imageIndex: 0, mediaType: "image/png"
    )

    let result = await loader.thumbnail(for: ref, in: testSessionID)
    switch result {
    case .failed: break
    case .image, .missing: Issue.record("expected .failed for a never-hydrated session, got \(result)")
    }

    // Never touched disk — no cache subdirectory was ever created.
    let sessionCacheDir = tempRoot.appendingPathComponent("turn-image-cache").appendingPathComponent(testSessionID)
    #expect(!FileManager.default.fileExists(atPath: sessionCacheDir.path))
}
