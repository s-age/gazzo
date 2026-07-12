import Foundation
import Testing
import Contract
import Compute

// MARK: - Compute.Artifact.pair — sidecar decoding + PNG/sidecar pairing + sort
//
// `pair` is pure: `Infrastructure.Artifact.scan` already read every file's
// bytes, so every case here is a plain input → output row, no fixtures
// needed (unlike the jsonl/stream-json decoders, `GenImageMeta`'s own
// `.iso8601` Codable spelling is this app's own schema, not a captured
// external format).

private let compute = ArtifactCompute()

private func encodeMeta(_ meta: GenImageMeta) -> Data {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return try! encoder.encode(meta)
}

private func makeMeta(
    id: String, prompt: String = "a cat", createdAt: Date, originSessionID: String? = nil
) -> GenImageMeta {
    GenImageMeta(
        id: id, prompt: prompt, negativePrompt: "", model: "model.gguf",
        family: .sd, width: 512, height: 512, steps: 20, seed: 42, cfg: 7.0,
        distilledGuidance: nil, sampler: .automatic,
        durationSec: 12.5, origin: originSessionID == nil ? .gui : .mcp,
        originSessionID: originSessionID, createdAt: createdAt
    )
}

// MARK: Decoding + pass-through

@Test func anEntryWithDecodableMetadataCarriesItThroughAndUsesItsCreatedAt() throws {
    let fileDate = Date(timeIntervalSince1970: 1_000)
    let metaDate = Date(timeIntervalSince1970: 2_000)
    let meta = makeMeta(id: "a", createdAt: metaDate)
    let entry = ArtifactFileEntry(
        id: "a", imagePath: "/tmp/a.png", metaData: encodeMeta(meta), fileCreatedAt: fileDate
    )
    let refs = compute.pair([entry])
    let ref = try #require(refs.first)
    #expect(ref.id == "a")
    #expect(ref.imageURL == URL(fileURLWithPath: "/tmp/a.png"))
    #expect(ref.meta == meta)
    #expect(ref.createdAt == metaDate)
}

@Test func aMissingSidecarProducesAMetadataLessRowFallingBackToTheFilesOwnDate() throws {
    let fileDate = Date(timeIntervalSince1970: 1_000)
    let entry = ArtifactFileEntry(id: "b", imagePath: "/tmp/b.png", metaData: nil, fileCreatedAt: fileDate)
    let refs = compute.pair([entry])
    let ref = try #require(refs.first)
    #expect(ref.meta == nil)
    #expect(ref.createdAt == fileDate)
}

@Test func aPreFluxSidecarWithoutFamilyOrDistilledGuidanceStillDecodesAsSd() throws {
    // The FLUX.1 card's rescue rule: every existing ~/.gazzo/images/*.json
    // predates the two keys — missing `family` reads as `.sd` (which every
    // one of them was), missing `distilledGuidance` as nil.
    let legacyJSON = """
    {"id":"d","prompt":"a cat","negativePrompt":"","model":"model.gguf",
     "width":512,"height":512,"steps":20,"seed":42,"cfg":7.0,"sampler":"auto",
     "durationSec":12.5,"origin":"gui","createdAt":"2026-01-01T00:00:00Z"}
    """
    let entry = ArtifactFileEntry(
        id: "d", imagePath: "/tmp/d.png",
        metaData: Data(legacyJSON.utf8), fileCreatedAt: Date(timeIntervalSince1970: 1_000)
    )
    let meta = try #require(compute.pair([entry]).first?.meta)
    #expect(meta.family == .sd)
    #expect(meta.distilledGuidance == nil)
}

@Test func anUndecodableSidecarDegradesToAMetadataLessRowRatherThanDroppingTheEntry() throws {
    let fileDate = Date(timeIntervalSince1970: 1_000)
    let entry = ArtifactFileEntry(
        id: "c", imagePath: "/tmp/c.png",
        metaData: Data("{not json".utf8), fileCreatedAt: fileDate
    )
    let refs = compute.pair([entry])
    let ref = try #require(refs.first)
    #expect(ref.meta == nil)
    #expect(ref.createdAt == fileDate)
}

// MARK: Sorting

@Test func rowsSortNewestFirstWithIdDescendingAsTheTiebreak() {
    let older = Date(timeIntervalSince1970: 1_000)
    let newer = Date(timeIntervalSince1970: 2_000)
    let entries = [
        ArtifactFileEntry(id: "old", imagePath: "/tmp/old.png", metaData: nil, fileCreatedAt: older),
        ArtifactFileEntry(id: "new", imagePath: "/tmp/new.png", metaData: nil, fileCreatedAt: newer),
        // A tie on createdAt — the higher id sorts first (a deterministic
        // listing when two images share a timestamp).
        ArtifactFileEntry(id: "b-tie", imagePath: "/tmp/b.png", metaData: nil, fileCreatedAt: newer),
    ]
    let ids = compute.pair(entries).map { $0.id }
    #expect(ids == ["new", "b-tie", "old"])
}

@Test func metadataCreatedAtWinsOverTheFilesOwnDateWhenBothArePresent() throws {
    // A generation's sidecar write can lag the PNG's own rename by a hair —
    // the sidecar's own createdAt (the moment the job finished) is the
    // authoritative sort key whenever it decodes.
    let fileDate = Date(timeIntervalSince1970: 5_000)
    let metaDate = Date(timeIntervalSince1970: 1_000)
    let meta = makeMeta(id: "a", createdAt: metaDate)
    let entry = ArtifactFileEntry(
        id: "a", imagePath: "/tmp/a.png", metaData: encodeMeta(meta), fileCreatedAt: fileDate
    )
    let ref = try #require(compute.pair([entry]).first)
    #expect(ref.createdAt == metaDate)
}

// MARK: originSessionID pass-through (the "open originating session" gate's input)

@Test func mcpOriginMetadataCarriesItsOriginSessionIDThrough() throws {
    let meta = makeMeta(id: "a", createdAt: Date(), originSessionID: "session-123")
    let entry = ArtifactFileEntry(
        id: "a", imagePath: "/tmp/a.png", metaData: encodeMeta(meta), fileCreatedAt: Date()
    )
    let ref = try #require(compute.pair([entry]).first)
    #expect(ref.meta?.origin == .mcp)
    #expect(ref.meta?.originSessionID == "session-123")
}
