import Foundation

// MARK: - Turn image vocabulary
//
// Images travel through the bus as *position references*, never as pixel
// data — the same doctrine as `ToolPayloadRef` (windowed tool payloads): a
// jsonl line carrying a base64 image block can be megabytes, and a session
// can hold a hundred of them, so `ConversationState` must stay O(refs).
// Decoding happens only at display time (Presentation's `TurnImageLoader`
// reads the ref's line back through `Infrastructure.History.readSlices` and
// extracts the bytes via `Compute.History.decodeTurnImage`; thumbnails live
// in an `NSCache`, never in the buffer).

/// The qualified tool name a gazzo image generation records in a transcript:
/// GazzoMCP's `generate_image` behind the mcp-config server name `gazzo`
/// (`GazzoMCPTests` pins the composition against the GazzoMCP-side constant).
/// **This name is the `.file`-ref gate.** A `tool_result` block carries no
/// tool name, so a text-only path scan misfires on any Read/grep result that
/// merely *mentions* a `~/.gazzo/images/*.png` string (gazzo's own doc
/// comments do — the "image was deleted" ghost). Detection therefore only
/// mints candidates; the attach sites (`Array<Turn>.applyToolResult`, the
/// jsonl parse), which see the invoking `ToolUseSummary`, attach them only
/// when its name is THIS one.
package let generateImageQualifiedToolName = "mcp__gazzo__generate_image"

/// Where one turn-attached image lives — a `Sendable` value small enough to
/// sit on every `Turn` in `ConversationState`.
package enum TurnImageRef: Sendable, Equatable, Hashable, Identifiable {
    /// A base64 `image` block inside one jsonl record line, addressed by the
    /// line's byte range plus the block's position in the line's canonical
    /// image enumeration (depth-first over `message.content`: top-level
    /// `image` blocks and each `tool_result`'s nested ones, in block order —
    /// the SAME enumeration `Compute.History.decodeTurnImage` resolves the
    /// index against, so extraction and decode can never disagree).
    /// Only minted by the windowed parse paths (digest / older-page slices),
    /// whose byte ranges resolve against `ConversationState.indexedRef`.
    case base64(line: ByteRange, imageIndex: Int, mediaType: String)
    /// An on-disk gazzo-generated image — a `~/.gazzo/images/<id>.png` path
    /// detected in a tool_result's text (the `generate_image` return names
    /// the saved full-size PNG). **Preferred over the same result's base64
    /// block** (which is a ≤1024px downscale — see `ImageReturn.swift`): the
    /// file is full resolution and costs no jsonl re-read. The path is kept
    /// verbatim (tilde unexpanded when written that way); the loader expands
    /// it at read time. Invariant: `.file` is only ever minted for
    /// `~/.gazzo/images` paths, so its basename (sans extension) IS the
    /// image's `ArtifactID` — what the "Show in Artifact Pane" relay selects.
    case file(path: String)

    /// A stable render/cache identity (ForEach id + the thumbnail cache key's
    /// ref-local part). Byte offsets are unique within one file; paths are
    /// globally unique.
    package var id: String {
        switch self {
        case .base64(let line, let imageIndex, _): "b64:\(line.offset):\(imageIndex)"
        case .file(let path): "file:\(path)"
        }
    }
}

/// The argument to `Compute.History.decodeTurnImage`: one record line read
/// back for a `.base64` ref (already read — Compute stays I/O-free) plus the
/// ref's canonical image index. The bytes come back as `Data?` — `nil` on any
/// drift (the line no longer parses, the index no longer names an image
/// block, the base64 no longer decodes), never a throw.
package struct DecodeTurnImagePayload: Sendable, Equatable {
    package let line: String
    package let imageIndex: Int

    package init(line: String, imageIndex: Int) {
        self.line = line
        self.imageIndex = imageIndex
    }
}

/// The argument to `Circuit.TurnImages.materialize` (the "pass a path, not
/// bytes" scheme) — one `.base64` `TurnImageRef`'s fields,
/// unpacked by the caller's own `switch` on the ref rather than carrying the
/// whole `TurnImageRef` (`.file` refs never materialize — see
/// `TurnImagesState`'s doc — so accepting only the `.base64` shape here makes
/// that a type-level fact, not a runtime guard). `refID` is the ref's own
/// stable `id` (`TurnImageMaterializeKey`'s other half alongside `sessionID`).
package struct MaterializeTurnImagePayload: Sendable, Equatable {
    package let sessionID: SessionID
    package let refID: String
    package let line: ByteRange
    package let imageIndex: Int
    package let mediaType: String

    package init(sessionID: SessionID, refID: String, line: ByteRange, imageIndex: Int, mediaType: String) {
        self.sessionID = sessionID
        self.refID = refID
        self.line = line
        self.imageIndex = imageIndex
        self.mediaType = mediaType
    }
}

/// The argument to `Infrastructure.TurnImageCache.write` — the decoded bytes
/// plus where to put them. `fileName` is Circuit's own sanitized-ref-id +
/// extension; this port only owns the session subdirectory + idempotent
/// write, never the naming.
package struct TurnImageCacheWritePayload: Sendable, Equatable {
    package let sessionID: SessionID
    package let fileName: String
    package let data: Data

    package init(sessionID: SessionID, fileName: String, data: Data) {
        self.sessionID = sessionID
        self.fileName = fileName
        self.data = data
    }
}
