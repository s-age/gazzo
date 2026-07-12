import Foundation
import Testing
import Contract
import Compute

// MARK: - Turn images (in-session image display)
//
// Images travel as position refs, never as pixel data: the windowed digest
// mints `.base64(line:imageIndex:mediaType:)` refs against its byte ranges,
// a *generate_image* result's text naming a `~/.gazzo/images/*.png` yields
// its full-size `.file` ref (any other tool's path mention is ignored — the
// `generateImageQualifiedToolName` attach-site gate) which SUPERSEDES the
// same result's (downscaled) base64 block, and
// `decodeTurnImage` resolves a ref's index against the same canonical scan
// the extraction used — these tests hold the two sides together, plus the
// byte-range round trip through a simulated `readSlices`.

private let statDate = Date(timeIntervalSince1970: 1_750_000_000)

/// Byte-accurate index of synthetic lines, exactly as the store's `index`
/// would produce for a `\n`-joined file (the HistoryDigestTests helper).
private func indexedRaw(_ lines: [String], id: String = "synthetic") -> SessionRawIndexed {
    var ranges: [ByteRange] = []
    var offset: Int64 = 0
    for line in lines {
        ranges.append(ByteRange(offset: offset, length: line.utf8.count))
        offset += Int64(line.utf8.count) + 1
    }
    return SessionRawIndexed(
        ref: SessionFileRef(id: id, path: "/dev/null", modifiedAt: statDate),
        stamp: IndexStamp(size: offset, modifiedAt: statDate),
        lines: lines,
        ranges: ranges
    )
}

/// Simulated `Infrastructure.History.readSlices` over the same joined bytes.
private func slicesRead(_ lines: [String], ranges: [ByteRange]) -> [String] {
    let data = Data((lines.joined(separator: "\n") + "\n").utf8)
    return ranges.map { range in
        let start = data.startIndex + Int(range.offset)
        return String(decoding: data[start..<(start + range.length)], as: UTF8.self)
    }
}

private func raw(_ lines: [String]) -> SessionRaw {
    SessionRaw(ref: SessionFileRef(id: "s", path: "/dev/null", modifiedAt: statDate), lines: lines)
}

/// "abc" / "wxyz" as base64 — decodeTurnImage returns the raw bytes verbatim
/// (it never validates image framing), so tiny payloads prove the round trip.
private let base64ABC = "YWJj"
private let base64WXYZ = "d3h5eg=="

private let gazzoPath = "/Users/tester/.gazzo/images/D3AD-BEEF.png"

/// A generate_image-shaped exchange: the tool_use turn, then the tool_result
/// carrying BOTH the downscaled base64 return and the saved-path text.
private let generateImageLines = [
    #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_gen","name":"mcp__gazzo__generate_image","input":{"prompt":"a cat"}}]}}"#,
    #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_gen","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\#(base64ABC)"}},{"type":"text","text":"Saved full-size image to \#(gazzoPath) (model: sd15, 12.3s)."}]}]}}"#,
]

/// A foreign MCP tool returning ONLY a base64 image — no file on disk, so
/// the position ref is the image's only address.
private let foreignImageLines = [
    #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_f","name":"mcp__other__render","input":{"prompt":"x"}}]}}"#,
    #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_f","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\#(base64ABC)"}}]}]}}"#,
]

// MARK: - digest: extraction

@Test func generateImageResultPrefersTheFileRefOverItsBase64Thumbnail() {
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexedRaw(generateImageLines), window: 50))
    #expect(digest.window.count == 1)
    // The base64 block is the ≤1024px downscale; the path text names the
    // full-size PNG — the `.file` ref wins and the base64 block is skipped.
    #expect(digest.window[0].images == [.file(path: gazzoPath)])
}

@Test func foreignToolResultBase64ImageGetsAPositionRefOnTheInvokingTurn() {
    let indexed = indexedRaw(foreignImageLines)
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexed, window: 50))
    #expect(digest.window.count == 1)
    // The ref addresses the tool_result LINE (index 1), first image block.
    #expect(digest.window[0].images == [
        .base64(line: indexed.ranges[1], imageIndex: 0, mediaType: "image/png"),
    ])
}

@Test func pastedUserImageBecomesATurnWithItsOwnLineRef() {
    let lines = [
        #"{"type":"user","message":{"content":[{"type":"image","source":{"type":"base64","media_type":"image/jpeg","data":"\#(base64ABC)"}},{"type":"text","text":"look at this"}]}}"#,
    ]
    let indexed = indexedRaw(lines)
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexed, window: 50))
    #expect(digest.window.count == 1)
    #expect(digest.window[0].role == .user)
    #expect(digest.window[0].text == "look at this")
    #expect(digest.window[0].images == [
        .base64(line: indexed.ranges[0], imageIndex: 0, mediaType: "image/jpeg"),
    ])
}

@Test func anImageOnlyUserRecordIsStillATurn() {
    // Like a thinking-only line: nothing else renders, but the attachment
    // must exist — an image-only paste must not vanish from the preview.
    let lines = [
        #"{"type":"user","message":{"content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\#(base64ABC)"}}]}}"#,
    ]
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexedRaw(lines), window: 50))
    #expect(digest.window.count == 1)
    #expect(digest.window[0].text.isEmpty)
    #expect(digest.window[0].images.count == 1)
}

@Test func theCanonicalImageIndexCountsSupersededBlocksToo() {
    // One user line answers two tool_uses: the first result carries a gazzo
    // path (its base64 block is superseded — skipped but still COUNTED), the
    // second is base64-only. Its ref must say imageIndex 1, not 0 — the
    // decode scans the full enumeration.
    let lines = [
        #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_a","name":"mcp__gazzo__generate_image","input":{"prompt":"a"}}]}}"#,
        #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_b","name":"mcp__other__render","input":{"prompt":"b"}}]}}"#,
        #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_a","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\#(base64ABC)"}},{"type":"text","text":"Saved full-size image to \#(gazzoPath) (model: sd15, 1.0s)."}]},{"type":"tool_result","tool_use_id":"toolu_b","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\#(base64WXYZ)"}}]}]}}"#,
    ]
    let indexed = indexedRaw(lines)
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexed, window: 50))
    #expect(digest.window.count == 2)
    #expect(digest.window[0].images == [.file(path: gazzoPath)])
    #expect(digest.window[1].images == [
        .base64(line: indexed.ranges[2], imageIndex: 1, mediaType: "image/png"),
    ])
    // And the decode agrees: index 1 is the second result's bytes.
    let line = slicesRead(lines, ranges: [indexed.ranges[2]])[0]
    let decoded = HistoryCompute().decodeTurnImage(DecodeTurnImagePayload(line: line, imageIndex: 1))
    #expect(decoded == Data("wxyz".utf8))
}

// MARK: - decodeTurnImage: the byte-range round trip

@Test func aBase64RefRoundTripsThroughReadSlicesAndDecodeTurnImage() throws {
    let indexed = indexedRaw(foreignImageLines)
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexed, window: 50))
    let ref = try #require(digest.window.first?.images.first)
    guard case .base64(let line, let imageIndex, _) = ref else {
        Issue.record("expected a .base64 ref, got \(ref)")
        return
    }
    let lineText = slicesRead(foreignImageLines, ranges: [line])[0]
    let decoded = HistoryCompute().decodeTurnImage(
        DecodeTurnImagePayload(line: lineText, imageIndex: imageIndex)
    )
    #expect(decoded == Data("abc".utf8))
}

@Test func decodeTurnImageDegradesToNilOnDriftNeverThrows() {
    let compute = HistoryCompute()
    // Unparsable line.
    #expect(compute.decodeTurnImage(DecodeTurnImagePayload(line: "not json {", imageIndex: 0)) == nil)
    // Index past the enumeration.
    let line = foreignImageLines[1]
    #expect(compute.decodeTurnImage(DecodeTurnImagePayload(line: line, imageIndex: 5)) == nil)
    // A line with no image blocks at all.
    #expect(compute.decodeTurnImage(DecodeTurnImagePayload(line: foreignImageLines[0], imageIndex: 0)) == nil)
}

// MARK: - windowing parity

@Test func theRangelessFullParseKeepsFileRefsAndDropsBase64Refs() {
    // parseConversation (spy preview) has no byte ranges — a position-less
    // base64 ref could never be loaded back, so only `.file` refs survive.
    let compute = HistoryCompute()
    let generateTurns = compute.parseConversation(raw(generateImageLines))
    #expect(generateTurns.count == 1)
    #expect(generateTurns[0].images == [.file(path: gazzoPath)])
    let foreignTurns = compute.parseConversation(raw(foreignImageLines))
    #expect(foreignTurns.count == 1)
    #expect(foreignTurns[0].images.isEmpty)
}

@Test func anOlderSliceRoundTripsItsImageRefs() throws {
    // Push the image-bearing exchange out of the window, page it back in:
    // the slice-parse re-mints the `.base64` ref against the slice's own
    // (file-absolute) ranges, so the display-time read still resolves.
    let lines = foreignImageLines + [#"{"type":"user","message":{"content":"a later prompt"}}"#]
    let indexed = indexedRaw(lines)
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexed, window: 1))
    #expect(digest.older.count == 1)
    let pageLines = slicesRead(lines, ranges: digest.older.flatMap(\.lines))
    let paged = HistoryCompute().parseTurnSlices(
        ParseTurnSlicesPayload(sessionID: "s", slices: digest.older, lines: pageLines)
    )
    #expect(paged.turns.count == 1)
    let ref = try #require(paged.turns[0].images.first)
    guard case .base64(let line, let imageIndex, _) = ref else {
        Issue.record("expected a .base64 ref, got \(ref)")
        return
    }
    let lineText = slicesRead(lines, ranges: [line])[0]
    let decoded = HistoryCompute().decodeTurnImage(
        DecodeTurnImagePayload(line: lineText, imageIndex: imageIndex)
    )
    #expect(decoded == Data("abc".utf8))
}

// MARK: - live stream (StreamCompute) and buffer application

@Test func aStreamedGenerateImageResultCarriesItsFileRef() {
    // The live loop has no byte ranges (the jsonl is being written under
    // it), so a streamed result's images are `.file` refs only — enough for
    // gazzo's own generate_image to render mid-run; base64-only results
    // appear on the post-run re-digest.
    let event = StreamCompute().parseEvent(generateImageLines[1])
    guard case .toolResults(let updates) = event else {
        Issue.record("expected .toolResults, got \(event)")
        return
    }
    #expect(updates.count == 1)
    #expect(updates[0].images == [.file(path: gazzoPath)])
}

@Test func applyToolResultIgnoresImageCandidatesFromNonGenerateImageTools() {
    // The regression this guards: a Read/grep of gazzo's own sources returns
    // text that merely *mentions* a `~/.gazzo/images/…` path (doc comments
    // do), the text scan mints a `.file` candidate for a file that never
    // existed, and ungated it rendered as a deleted-image ghost on an
    // unrelated turn. The invoking tool's name is the gate.
    var state = ConversationState()
    state.beginStreaming(
        seeding: [Turn(role: .assistant, text: "", toolUses: [
            ToolUseSummary(name: "Read", toolUseID: "toolu_r"),
        ])],
        for: "s"
    )
    let update = ToolResultUpdate(
        toolUseID: "toolu_r",
        result: ToolResultSummary(text: "// writes `~/.gazzo/images/<id>.png` + sidecar"),
        images: [.file(path: "`~/.gazzo/images/<id>.png")]
    )
    state.applyToolResult(update, for: "s")
    #expect(state.turns["s"]?.first?.images.isEmpty == true)
    // Only the image ghosts are gated — the result text still lands.
    #expect(state.turns["s"]?.first?.toolUses.first?.result?.text.contains(".gazzo/images") == true)
}

@Test func applyToolResultAttachesImagesToTheInvokingTurnAndDedupes() {
    var state = ConversationState()
    state.beginStreaming(
        seeding: [Turn(role: .assistant, text: "", toolUses: [
            ToolUseSummary(name: "mcp__gazzo__generate_image", toolUseID: "toolu_gen"),
        ])],
        for: "s"
    )
    let update = ToolResultUpdate(
        toolUseID: "toolu_gen",
        result: ToolResultSummary(text: "Saved full-size image to \(gazzoPath)"),
        images: [.file(path: gazzoPath)]
    )
    state.applyToolResult(update, for: "s")
    // A defensive re-apply must not stack a second copy.
    state.applyToolResult(update, for: "s")
    #expect(state.turns["s"]?.first?.images == [.file(path: gazzoPath)])
}

// MARK: - gazzo path detection edges + the tool-name gate

@Test func gazzoImagePathDetectionHandlesTildeAndIgnoresForeignPaths() {
    let tildeLine = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_t","content":"Saved full-size image to ~/.gazzo/images/AB-12.png (model: m, 1s)."}]},"uuid":"u"}"#
    let plainLine = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_t","content":"wrote /tmp/out.png and /Users/x/images/y.png"}]},"uuid":"u"}"#
    let withTool = [
        #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_t","name":"mcp__gazzo__generate_image","input":{"prompt":"p"}}]}}"#,
    ]
    let tildeTurns = HistoryCompute().parseConversation(raw(withTool + [tildeLine]))
    #expect(tildeTurns.first?.images == [.file(path: "~/.gazzo/images/AB-12.png")])
    let plainTurns = HistoryCompute().parseConversation(raw(withTool + [plainLine]))
    #expect(plainTurns.first?.images.isEmpty == true)
}

@Test func aForeignToolResultMentioningAGazzoPathAttachesNoFileRef() {
    // The jsonl-parse side of the ghost regression (see the applyToolResult
    // twin above): a Read of gazzo's own sources returns doc comments naming
    // `~/.gazzo/images/<id>.png` — a path-shaped mention, not a generated
    // image. Both parse paths must attach nothing.
    let lines = [
        #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_r","name":"Read","input":{"file_path":"/repo/GenerateImageTool.swift"}}]}}"#,
        #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_r","content":"// writes `~/.gazzo/images/<id>.png` + sidecar"}]}}"#,
    ]
    let fullTurns = HistoryCompute().parseConversation(raw(lines))
    #expect(fullTurns.count == 1)
    #expect(fullTurns[0].images.isEmpty)
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexedRaw(lines), window: 50))
    #expect(digest.window.first?.images.isEmpty == true)
}

@Test func aForeignToolResultsBase64IsNotSupersededByItsPathMention() {
    // The supersede rule shares the gate: a non-generate_image result whose
    // text happens to name a gazzo path attached no `.file` ref, so its
    // base64 block is the image's only address and must keep its ref.
    let lines = [
        #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_f","name":"mcp__other__render","input":{"prompt":"x"}}]}}"#,
        #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_f","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"\#(base64ABC)"}},{"type":"text","text":"see ~/.gazzo/images/GHOST.png"}]}]}}"#,
    ]
    let indexed = indexedRaw(lines)
    let digest = HistoryCompute().digest(DigestComputePayload(raw: indexed, window: 50))
    #expect(digest.window.count == 1)
    #expect(digest.window[0].images == [
        .base64(line: indexed.ranges[1], imageIndex: 0, mediaType: "image/png"),
    ])
}
