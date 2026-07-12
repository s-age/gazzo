import Foundation
import Contract

// MARK: - ToolUseDecoding — tool_use / tool_result block decoding
//
// The `tool_use` / `tool_result` content-block schema is the one part of the
// two formats that is *identical* by construction — Claude Code writes the
// same API blocks to the jsonl record and the stream event. So unlike the
// per-device decoders (whose line/event framing genuinely differs), this
// block knowledge is shared by `HistoryCompute` and `StreamCompute` instead
// of duplicated: a preference-list or diff change here changes both renderers
// at once. Internal to Compute — the products (`ToolUseSummary`,
// `ToolResultUpdate`) are Contract entities.
//
//   { "type": "tool_use", "id": "toolu_…", "name": …, "input": {…} }
//   { "type": "tool_result", "tool_use_id": "toolu_…",
//     "content": <string | [{"type":"text","text":…}, …]>, "is_error": bool? }

enum ToolUseDecoding {
    /// Accordion bodies are capped so a pathological input (a generated file,
    /// a giant JSON) cannot bloat every parsed turn: per-side diff lines,
    /// pretty-printed JSON characters, and result characters.
    static let maxDiffLinesPerSide = 200
    static let maxBodyCharacters = 16_384
    static let maxResultCharacters = 4_096

    // MARK: - tool_use

    /// One `tool_use` block reduced to its summary: chip line (name + most
    /// human-readable input field) plus the expandable body.
    static func summary(ofToolUseBlock block: [String: Any]) -> ToolUseSummary {
        let name = block["name"] as? String ?? "tool"
        let input = block["input"] as? [String: Any]
        return ToolUseSummary(
            name: name,
            detail: detail(of: input),
            toolUseID: block["id"] as? String,
            body: body(name: name, input: input)
        )
    }

    /// The most human-readable field of a tool's input, for the turn chip.
    private static func detail(of input: [String: Any]?) -> String? {
        guard let input else { return nil }
        for key in ["description", "command", "file_path", "path", "pattern", "query", "url", "prompt", "skill"] {
            if let value = input[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    /// The expandable body: `Edit` / `Write` become unified diffs (`Write`
    /// is all-added — the pre-image is not in the record); everything else
    /// shows its pretty-printed input. `nil` for an absent/empty input —
    /// the row stays a plain chip.
    private static func body(name: String, input: [String: Any]?) -> ToolUseBody? {
        guard let input, !input.isEmpty else { return nil }
        let path = input["file_path"] as? String
        if name == "Edit",
           let old = input["old_string"] as? String,
           let new = input["new_string"] as? String {
            var lines = diffLines(old: old, new: new)
            if input["replace_all"] as? Bool == true {
                lines.insert(DiffLine(kind: .context, text: "(replace_all — every occurrence replaced)"), at: 0)
            }
            return .diff(path: path, lines: lines)
        }
        if name == "Write", let content = input["content"] as? String {
            return .diff(path: path, lines: addedLines(of: content))
        }
        guard let json = prettyJSON(of: input) else { return nil }
        return .generic(inputJSON: json)
    }

    // MARK: - tool_result

    /// Every `tool_result` block of a message's content array, addressed at
    /// its `tool_use_id`. Blocks without an id (drift) are skipped. Each
    /// update also carries the result's `.file` image ref *candidates* —
    /// gazzo image paths detected in its text, the
    /// byte-range-free ref kind that works for the live stream and the jsonl
    /// parse alike. Candidates, not verdicts: a `tool_result` block does not
    /// name its tool, and this decoder is stateless per line (the stream
    /// path decodes the result before ever seeing the invoking turn) — so
    /// the attach sites, which match the update to its `ToolUseSummary`,
    /// gate on `generateImageQualifiedToolName` before attaching. Ungated,
    /// any Read/grep result mentioning a gazzo path would grow a ghost
    /// thumbnail (see the constant's doc).
    static func resultUpdates(of blocks: [[String: Any]]) -> [ToolResultUpdate] {
        blocks.compactMap { block in
            guard block["type"] as? String == "tool_result",
                  let toolUseID = block["tool_use_id"] as? String
            else { return nil }
            let text = resultText(of: block["content"])
            return ToolResultUpdate(
                toolUseID: toolUseID,
                result: ToolResultSummary(
                    text: truncated(text, to: maxResultCharacters),
                    isError: block["is_error"] as? Bool ?? false
                ),
                // Detected on the UNtruncated text: the path sits at the tail
                // of a generate_image return, exactly where a cap would cut.
                images: gazzoImagePaths(in: text).map { TurnImageRef.file(path: $0) }
            )
        }
    }

    // MARK: - Turn images

    /// One base64 `image` block found by `scanBase64Images` — its position in
    /// the canonical enumeration (the `.base64` ref's `imageIndex`), its
    /// media type and raw base64 payload, which container owns it, and
    /// whether a `.file` ref supersedes it (prefer-file rule).
    struct ScannedBase64Image {
        /// Position in the canonical enumeration. Counts EVERY base64 image
        /// block — including superseded ones — so the index stays valid for
        /// `decodeTurnImage` no matter which blocks extraction skipped.
        let imageIndex: Int
        let mediaType: String
        /// The block's base64 payload, verbatim. Transient — extraction
        /// ignores it (refs carry positions only); only the display-time
        /// decode consumes it.
        let data: String
        /// The owning `tool_result`'s `tool_use_id`; `nil` for a top-level
        /// image block (a pasted attachment on the record's own turn).
        let toolUseID: String?
        /// `true` when the owning `tool_result` also names a gazzo image
        /// file: the full-size `.file` ref supersedes this (≤1024px
        /// downscale) block, so extraction skips it — the index above still
        /// counts it. A text-shape fact, honored only when the owning tool
        /// IS generate_image (the parse's attach-site gate): any other
        /// tool's path mention attaches no `.file` ref, so skipping its
        /// base64 block would lose the image outright.
        let supersededByFile: Bool
    }

    /// The canonical image enumeration of one record's content blocks:
    /// depth-first, top-level `image` blocks and each `tool_result`'s nested
    /// ones, in block order. Extraction (`HistoryCompute.parseTracked`) and
    /// display-time decode (`decodeTurnImage`) both index against THIS scan,
    /// so the two can never disagree about which block an index names.
    static func scanBase64Images(ofBlocks blocks: [[String: Any]]) -> [ScannedBase64Image] {
        var images: [ScannedBase64Image] = []
        for block in blocks {
            switch block["type"] as? String {
            case "image":
                if let (mediaType, data) = base64Source(of: block) {
                    images.append(ScannedBase64Image(
                        imageIndex: images.count, mediaType: mediaType, data: data,
                        toolUseID: nil, supersededByFile: false
                    ))
                }
            case "tool_result":
                let toolUseID = block["tool_use_id"] as? String
                let superseded = !gazzoImagePaths(in: resultText(of: block["content"])).isEmpty
                for nested in block["content"] as? [[String: Any]] ?? [] {
                    guard nested["type"] as? String == "image",
                          let (mediaType, data) = base64Source(of: nested)
                    else { continue }
                    images.append(ScannedBase64Image(
                        imageIndex: images.count, mediaType: mediaType, data: data,
                        toolUseID: toolUseID, supersededByFile: superseded
                    ))
                }
            default:
                break
            }
        }
        return images
    }

    /// Every `~/.gazzo/images/*.png` path named in one result text, in
    /// appearance order, deduped — how a `generate_image` return ("Saved
    /// full-size image to <path> (model: …)") yields its full-size `.file`
    /// ref. Text-shape detection only — whether the result actually came
    /// from `generate_image` is the attach sites' gate (this scanner cannot
    /// know; see `resultUpdates`). Paths containing whitespace/quotes are
    /// not detected (the home directory could theoretically hold a space) —
    /// the base64 block then simply stays unsuperseded, so the image still
    /// renders.
    static func gazzoImagePaths(in text: String) -> [String] {
        guard text.contains(".gazzo/images/") else { return [] }
        var paths: [String] = []
        for rawMatch in text.matches(of: /[^\s"'()]*\/\.gazzo\/images\/[^\s"'()]+\.png/) {
            let path = String(rawMatch.output)
            if !paths.contains(path) { paths.append(path) }
        }
        return paths
    }

    /// An `image` block's base64 source — `nil` for URL sources and drift.
    private static func base64Source(of block: [String: Any]) -> (mediaType: String, data: String)? {
        guard let source = block["source"] as? [String: Any],
              source["type"] as? String == "base64",
              let data = source["data"] as? String, !data.isEmpty
        else { return nil }
        return (source["media_type"] as? String ?? "image/png", data)
    }

    /// A tool_result's `content` is a plain string or an array of text blocks
    /// (image blocks and drift render as nothing).
    private static func resultText(of content: Any?) -> String {
        if let text = content as? String { return text }
        guard let blocks = content as? [[String: Any]] else { return "" }
        return blocks
            .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n")
    }

    // MARK: - Diff (pure, line-based LCS)

    /// A unified line diff of two strings. Each side is capped at
    /// `maxDiffLinesPerSide` (the tail beyond it is compared as-if absent and
    /// flagged with a trailing truncation marker) — the O(n·m) LCS table
    /// stays ≤ 200×200.
    static func diffLines(old: String, new: String) -> [DiffLine] {
        let (oldLines, oldTruncated) = cappedLines(of: old)
        let (newLines, newTruncated) = cappedLines(of: new)

        // LCS length table, then a walk from the ends to emit the script.
        var table = Array(
            repeating: Array(repeating: 0, count: newLines.count + 1),
            count: oldLines.count + 1
        )
        for i in stride(from: oldLines.count - 1, through: 0, by: -1) {
            for j in stride(from: newLines.count - 1, through: 0, by: -1) {
                table[i][j] = oldLines[i] == newLines[j]
                    ? table[i + 1][j + 1] + 1
                    : Swift.max(table[i + 1][j], table[i][j + 1])
            }
        }
        var lines: [DiffLine] = []
        var i = 0, j = 0
        while i < oldLines.count, j < newLines.count {
            if oldLines[i] == newLines[j] {
                lines.append(DiffLine(kind: .context, text: oldLines[i]))
                i += 1; j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                lines.append(DiffLine(kind: .removed, text: oldLines[i]))
                i += 1
            } else {
                lines.append(DiffLine(kind: .added, text: newLines[j]))
                j += 1
            }
        }
        while i < oldLines.count {
            lines.append(DiffLine(kind: .removed, text: oldLines[i]))
            i += 1
        }
        while j < newLines.count {
            lines.append(DiffLine(kind: .added, text: newLines[j]))
            j += 1
        }
        if oldTruncated || newTruncated {
            lines.append(DiffLine(kind: .context, text: "… (truncated to \(maxDiffLinesPerSide) lines)"))
        }
        return lines
    }

    /// `Write`'s rendering: every line added, capped like a diff side.
    static func addedLines(of content: String) -> [DiffLine] {
        let (lines, truncated) = cappedLines(of: content)
        var result = lines.map { DiffLine(kind: .added, text: $0) }
        if truncated {
            result.append(DiffLine(kind: .context, text: "… (truncated to \(maxDiffLinesPerSide) lines)"))
        }
        return result
    }

    private static func cappedLines(of text: String) -> (lines: [String], truncated: Bool) {
        let lines = text.components(separatedBy: "\n")
        guard lines.count > maxDiffLinesPerSide else { return (lines, false) }
        return (Array(lines.prefix(maxDiffLinesPerSide)), true)
    }

    // MARK: - Formatting

    private static func prettyJSON(of input: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(input),
              let data = try? JSONSerialization.data(
                  withJSONObject: input,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              let json = String(data: data, encoding: .utf8)
        else { return nil }
        return truncated(json, to: maxBodyCharacters)
    }

    private static func truncated(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        return text.prefix(limit) + "\n… (truncated)"
    }
}
