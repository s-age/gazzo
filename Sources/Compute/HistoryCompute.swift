import Foundation
import Contract

// MARK: - HistoryCompute — Claude Code jsonl decoding
//
// Format knowledge for `~/.claude/projects/<slug>/<id>.jsonl` lives HERE and
// nowhere else. One line = one JSON event; the shapes this decoder understands:
//
//   { "type": "user",      "message": { "content": <string | [block]> }, "timestamp": …, "cwd": …, "isSidechain": …, "permissionMode": … }
//   { "type": "assistant", "message": { "content": [block], "usage": {…}, "model": … }, "timestamp": …, "cwd": … }
//   { "type": "permission-mode", "permissionMode": "default" | "acceptEdits" | "auto" | … }
//   blocks: { "type": "text", "text": … } | { "type": "tool_use", "id": …, "name": …, "input": {…} }
//         | { "type": "tool_result", "tool_use_id": …, … }
//         | { "type": "thinking", "thinking": …, "signature": … }  (text kept, signature dropped)
//         | { "type": "image", "source": { "type": "base64", "media_type": …, "data": … } }
//           (top-level: a pasted attachment; nested in a tool_result's content:
//            a tool-returned image — both extracted as position refs)
//
// (The tool_use / tool_result *block* schema is shared with the stream format —
// decoded by `ToolUseDecoding`, not here.) Every other line type
// (queue-operation, attachment, ai-title, last-prompt, mode,
// file-history-snapshot, system, …) — and any line that fails to decode —
// is *skipped*: format drift must degrade the preview, never throw.
// `message.model` and top-level `permissionMode` are captured for
// `SessionSummary.lastModel`/`.lastPermissionMode` (main-chain, last one
// wins; `"<synthetic>"` models skipped) even off lines that go on to be
// skipped as non-turns (`permission-mode` has no `Turn.Role`; a
// content-less `assistant` record renders no turn) — see `parseTracked`.

extension HistoryCompute {
    package func summarize(_ raw: SessionRaw) -> SessionSummary {
        let parsed = Self.parseTracked(raw.lines)
        return SessionSummary(
            id: raw.ref.id,
            cwd: parsed.cwd ?? "",
            modifiedAt: raw.ref.modifiedAt,
            turnCount: parsed.turns.count,
            firstPrompt: Self.firstPrompt(of: parsed.turns),
            lastModel: parsed.lastModel,
            lastPermissionMode: parsed.lastPermissionMode
        )
    }

    package func parseConversation(_ raw: SessionRaw) -> [Turn] {
        Self.parse(raw.lines).turns
    }

    /// Case-insensitive substring match over each turn's text (the simplest
    /// semantics that satisfies "find where I said/saw this" without a
    /// tokenizer). An empty/whitespace-only query never matches. `nil` when no
    /// turn's text contains the query.
    package func match(_ payload: MatchComputePayload) -> SearchHit? {
        let query = payload.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        let parsed = Self.parse(payload.raw.lines)
        let matchingTurns = parsed.turns.filter { $0.text.range(of: query, options: .caseInsensitive) != nil }
        guard let first = matchingTurns.first else { return nil }
        return SearchHit(
            id: payload.raw.ref.id,
            cwd: parsed.cwd ?? "",
            modifiedAt: payload.raw.ref.modifiedAt,
            matchCount: matchingTurns.count,
            snippet: Self.snippet(of: first.text, around: query)
        )
    }

    /// The import-path record composition (contract on the port requirement):
    /// identity/cwd from the summary, name trimmed with blank → `nil` (the
    /// `startMeta` idiom). `lastResumedAt` is stamped to the import moment
    /// (the sanctioned `Date()`-mint exception, same as `startPlan`/
    /// `resumePlan`) so a just-imported session floats to the top of the
    /// Sessions list's activity order instead of sorting into the
    /// never-prompted tail.
    ///
    /// `model` and `launchOptions.permissionMode` carry over the summary's
    /// `lastModel`/`lastPermissionMode` so a resumed import keeps running the model it actually used,
    /// instead of falling back to `AgentCompute.effectiveModel`'s `.haiku`
    /// default. `lastPermissionMode` only survives the trip when it resolves
    /// to a known `PermissionMode` case AND is not `.default` — an unknown
    /// wire value (e.g. `"auto"`) or the default itself both mean "omit the
    /// flag" (the `LaunchOptions.isEmpty` → `nil` convention), so
    /// `launchOptions` stays `nil` in both cases.
    package func importedMeta(_ payload: ImportedMetaComputePayload) -> SessionMeta {
        let trimmed = payload.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let permissionMode = payload.summary.lastPermissionMode.flatMap(PermissionMode.init(rawValue:))
        let launchOptions: LaunchOptions? = (permissionMode != nil && permissionMode != .default)
            ? LaunchOptions(permissionMode: permissionMode)
            : nil
        return SessionMeta(
            id: payload.summary.id,
            name: (trimmed?.isEmpty ?? true) ? nil : trimmed,
            labels: [],
            model: payload.summary.lastModel,
            cwd: payload.summary.cwd,
            lastResumedAt: Date(),
            launchOptions: launchOptions
        )
    }

    package func apiErrorReason(_ raw: SessionRaw) -> String? {
        // Last one wins: the record nearest the tail is the failure that
        // actually ended the run (an earlier, retried error must not shadow
        // it). The scan stops at the last *typed* user instruction (string
        // content — tool_result/attachment user records carry arrays): a
        // resumed session's file still holds every previous run, and an old
        // run's recovered error must never be reported as this run's death.
        for line in raw.lines.reversed() {
            guard let data = line.data(using: .utf8),
                  let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            if event["type"] as? String == "user",
               let message = event["message"] as? [String: Any],
               message["content"] is String {
                return nil // crossed into the segment before this run's prompt
            }
            guard event["isApiErrorMessage"] as? Bool == true else { continue }
            // Prefer the API's own message inside `errorDetails`
            // (`400 {"type":"error","error":{"message":"prompt is too long:
            // 211860 tokens > 200000 maximum"},…}`) — more specific than the
            // record's content text ("Prompt is too long"), which stays the
            // fallback for drift.
            if let details = event["errorDetails"] as? String,
               let message = Self.apiErrorMessage(inDetails: details) {
                return message
            }
            if let message = event["message"] as? [String: Any],
               let (text, _, _) = Self.content(of: message), !text.isEmpty {
                return text
            }
        }
        return nil
    }

    // MARK: - Windowed digest

    /// One full-file pass: analyze EVERY line (roles, tool_result joins,
    /// usage aggregation — session-accurate), but return only the tail
    /// `payload.window` turns (payloads ref'd by byte range, not
    /// materialized), the older-turn slice index, and the aggregate. The
    /// turns materialized outside the window are discarded here — residency
    /// past this call is O(window).
    package func digest(_ payload: DigestComputePayload) -> ConversationDigest {
        let parsed = Self.parseTracked(payload.raw.lines, includeSidechain: payload.includeSidechain)
        let (turns, origins) = (parsed.turns, parsed.origins)
        var aggregate = ConversationAggregate()
        for turn in turns {
            aggregate.absorb(turn)
        }
        let windowStart = Swift.max(0, turns.count - Swift.max(0, payload.window))
        let window = (windowStart..<turns.count).map { index in
            Self.referenced(turns[index], origin: origins[index], ranges: payload.raw.ranges)
        }
        let older = (0..<windowStart).map { index in
            TurnSlice(lines: Self.sliceRanges(origin: origins[index], ranges: payload.raw.ranges))
        }
        return ConversationDigest(
            ref: payload.raw.ref,
            stamp: payload.raw.stamp,
            window: window,
            older: older,
            aggregate: aggregate
        )
    }

    /// Re-materialize paged-in older turns: each slice's lines run through
    /// the SAME tracked parse the digest used (record line + its own
    /// tool_result lines — self-contained by construction), then get their
    /// payloads ref'd against the slice's byte ranges. A slice that no
    /// longer parses to exactly one turn (drift) is skipped, never thrown —
    /// `consumedSlices` still counts the whole requested page. Returns the
    /// session-keyed `OlderTurnsParsed` carrier (see the port doc).
    package func parseTurnSlices(_ payload: ParseTurnSlicesPayload) -> OlderTurnsParsed {
        var turns: [Turn] = []
        var cursor = 0
        for slice in payload.slices {
            let count = slice.lines.count
            guard cursor + count <= payload.lines.count else { break }
            let sliceLines = Array(payload.lines[cursor..<(cursor + count)])
            cursor += count
            let parsedSlice = Self.parseTracked(sliceLines, includeSidechain: payload.includeSidechain)
            guard parsedSlice.turns.count == 1, let origin = parsedSlice.origins.first else { continue }
            turns.append(Self.referenced(parsedSlice.turns[0], origin: origin, ranges: slice.lines))
        }
        return OlderTurnsParsed(
            sessionID: payload.sessionID,
            consumedSlices: payload.slices.count,
            turns: turns
        )
    }

    /// Decode one tool invocation's body/result from the raw lines its
    /// `ToolPayloadRef` pointed at. The lines arrive flattened in
    /// `ref.ranges` order, so the side pairing (the body side first when the
    /// ref has one, then the result side) is this decoder's own first step —
    /// pure composition, not Circuit's. Either side degrades to `nil` on
    /// drift (or when the read returned fewer lines than the ref has sides).
    package func decodeToolDetail(_ payload: DecodeToolDetailPayload) -> ToolDetailDecoded {
        var remaining = payload.lines[...]
        let pairedBodyLine = payload.ref.bodyLine != nil ? remaining.popFirst() : nil
        let pairedResultLine = payload.ref.resultLine != nil ? remaining.popFirst() : nil
        var body: ToolUseBody?
        if let bodyLine = pairedBodyLine {
            for block in Self.contentBlocks(ofLine: bodyLine)
            where block["type"] as? String == "tool_use" && block["id"] as? String == payload.toolUseID {
                body = ToolUseDecoding.summary(ofToolUseBlock: block).body
                break
            }
        }
        var result: ToolResultSummary?
        if let resultLine = pairedResultLine {
            result = ToolUseDecoding
                .resultUpdates(of: Self.contentBlocks(ofLine: resultLine))
                .first { $0.toolUseID == payload.toolUseID }?
                .result
        }
        return ToolDetailDecoded(
            sessionID: payload.sessionID,
            update: ToolDetailUpdate(toolUseID: payload.toolUseID, body: body, result: result)
        )
    }

    /// Extract one `.base64` turn image's bytes: re-run the
    /// canonical image scan over the line's blocks and base64-decode the
    /// block at `payload.imageIndex`. `nil` on any drift (unparsable line,
    /// index out of range, undecodable base64) — the display degrades to a
    /// placeholder, never a throw.
    package func decodeTurnImage(_ payload: DecodeTurnImagePayload) -> Data? {
        let images = ToolUseDecoding.scanBase64Images(ofBlocks: Self.contentBlocks(ofLine: payload.line))
        guard let image = images.first(where: { $0.imageIndex == payload.imageIndex }) else { return nil }
        return Data(base64Encoded: image.data)
    }

    // MARK: - Private decoding

    /// One record line's `message.content` blocks — `[]` on any shape drift.
    private static func contentBlocks(ofLine line: String) -> [[String: Any]] {
        guard let data = line.data(using: .utf8),
              let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let message = event["message"] as? [String: Any],
              let blocks = message["content"] as? [[String: Any]]
        else { return [] }
        return blocks
    }

    /// A windowed rendering of one parsed turn: keep the chip data
    /// (name/detail/toolUseID), strip the heavy `body`/`result`, and point a
    /// `ToolPayloadRef` at the bytes that can rebuild them (body side only
    /// when a body actually exists, result side only when one was recorded —
    /// so a payload-less chip stays a plain chip, not an empty accordion).
    private static func referenced(_ turn: Turn, origin: TurnOrigin, ranges: [ByteRange]) -> Turn {
        var referenced = turn
        // Mint the `.base64` refs that were pending on byte ranges (artifact
        // 2/2) — appended after the `.file` refs the parse attached directly.
        // Unlike body/result, image refs stay tiny, so windowing keeps them.
        referenced.images += origin.pendingImages.compactMap { pending in
            guard ranges.indices.contains(pending.lineIndex) else { return nil }
            return TurnImageRef.base64(
                line: ranges[pending.lineIndex],
                imageIndex: pending.imageIndex,
                mediaType: pending.mediaType
            )
        }
        referenced.toolUses = turn.toolUses.map { tool in
            var tool = tool
            let bodyLine = tool.body != nil && ranges.indices.contains(origin.lineIndex)
                ? ranges[origin.lineIndex] : nil
            let resultLine = tool.toolUseID
                .flatMap { origin.resultLineByToolUseID[$0] }
                .flatMap { ranges.indices.contains($0) ? ranges[$0] : nil }
            let ref = ToolPayloadRef(bodyLine: bodyLine, resultLine: resultLine)
            tool.body = nil
            tool.result = nil
            tool.payloadRef = ref.isEmpty ? nil : ref
            return tool
        }
        return referenced
    }

    /// Every byte range that contributed to one turn: its record line first,
    /// then the tool_result lines that answered it (deduped — one result line
    /// can answer several of the turn's tool uses — and in file order).
    private static func sliceRanges(origin: TurnOrigin, ranges: [ByteRange]) -> [ByteRange] {
        var indices = [origin.lineIndex]
        for index in Set(origin.resultLineByToolUseID.values).sorted() where index != origin.lineIndex {
            indices.append(index)
        }
        return indices.compactMap { ranges.indices.contains($0) ? ranges[$0] : nil }
    }

    /// `errorDetails` is "<status> <json>" — dig `error.message` out of the
    /// json part. `nil` on any shape drift (the caller falls back to the
    /// record's content text).
    private static func apiErrorMessage(inDetails details: String) -> String? {
        guard let jsonStart = details.firstIndex(of: "{"),
              let data = String(details[jsonStart...]).data(using: .utf8),
              let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let error = body["error"] as? [String: Any],
              let message = error["message"] as? String, !message.isEmpty
        else { return nil }
        return message
    }

    /// Which line produced one parsed turn, plus which lines answered its
    /// tool uses — what the digest turns into byte-range refs and slices.
    struct TurnOrigin {
        /// The record line's index in the parsed `lines`.
        var lineIndex: Int
        /// tool_use id → the line index of the tool_result that answered it.
        var resultLineByToolUseID: [String: Int] = [:]
        /// Base64 image blocks belonging to this turn (its own pasted
        /// attachments AND its tool invocations' result images, artifact
        /// 2/2), by line index + canonical image index — what `referenced`
        /// turns into `.base64` refs once byte ranges exist. A ranges-less
        /// parse (`parseConversation`) drops these: a positionless base64
        /// ref could never be loaded back.
        var pendingImages: [PendingTurnImage] = []
    }

    /// One not-yet-positioned base64 image: which line holds it and where it
    /// sits in that line's canonical image enumeration (see
    /// `ToolUseDecoding.scanBase64Images`).
    struct PendingTurnImage {
        var lineIndex: Int
        var imageIndex: Int
        var mediaType: String
    }

    /// `parseTracked`'s full result. Promoted from a plain tuple once a
    /// second pair of fields (carrying over an imported session's model and
    /// permission mode) would
    /// have made it a 5-tuple — a named struct reads better at every call
    /// site than `.3`/`.4`.
    struct ParsedSession {
        var cwd: String?
        var turns: [Turn]
        var origins: [TurnOrigin]
        /// Main-chain's last `assistant` record's `message.model`
        /// (`"<synthetic>"` skipped) — `nil` when no such record exists.
        var lastModel: String?
        /// Main-chain's last-recorded `permissionMode`, raw wire string,
        /// from either a dedicated `permission-mode` record or the
        /// same-named field on a `user` record — `nil` when neither ever
        /// appeared.
        var lastPermissionMode: String?
    }

    /// One pass over the lines: the conversation turns plus the session's cwd
    /// (every event repeats it; the first non-empty one wins).
    private static func parse(_ lines: [String], includeSidechain: Bool = false) -> (cwd: String?, turns: [Turn]) {
        let parsed = parseTracked(lines, includeSidechain: includeSidechain)
        return (parsed.cwd, parsed.turns)
    }

    /// The tracked variant of `parse` — same decoding, same skip rules, but
    /// each turn also reports its origin (record line index + result line
    /// indices), which the windowed digest needs to mint byte-range refs.
    /// One code path for both so the full parse and the digest can never
    /// disagree about what a turn is.
    ///
    /// `includeSidechain` (default `false`): every existing
    /// normal-session caller (`summarize`/`parseConversation`/`match`/
    /// `apiErrorReason` via `parse`, and `digest`/`parseTurnSlices` at their
    /// own default) keeps skipping `isSidechain: true` lines unchanged. A
    /// subagent's own transcript is entirely such lines — its hydrate/watch pipelines pass `true` so this same
    /// decoder produces its conversation instead of an always-empty one.
    static func parseTracked(
        _ lines: [String], includeSidechain: Bool = false
    ) -> ParsedSession {
        // ISO8601 timestamps come with fractional seconds ("…T21:54:49.094Z");
        // keep a lenient fallback for drift. Built once per file, not per line.
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()

        var cwd: String?
        var turns: [Turn] = []
        var origins: [TurnOrigin] = []
        var lastModel: String?
        var lastPermissionMode: String?
        for (lineIndex, line) in lines.enumerated() {
            guard let data = line.data(using: .utf8),
                  let event = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue } // unparsable line — skip, never throw
            if cwd == nil, let eventCwd = event["cwd"] as? String, !eventCwd.isEmpty {
                cwd = eventCwd
            }
            // Sidechain events are a subagent's transcript, not this conversation
            // — unless the caller IS decoding that subagent's own transcript.
            if !includeSidechain, event["isSidechain"] as? Bool == true { continue }
            // Model/permission-mode capture lives HERE, immediately after the sidechain skip and
            // before the turn-shaping guards below — a `permission-mode`
            // record dies at the `Turn.Role` guard just past this point, and
            // a content-less `assistant` record dies at the turn-shaping
            // guard further down, so capturing after either would lose them.
            // Placed here, both fields get main-chain scope for free (the
            // sidechain skip above already ran) and "last one wins" falls
            // out of a plain scan-order overwrite.
            if event["type"] as? String == "assistant",
               let message = event["message"] as? [String: Any],
               let model = message["model"] as? String,
               model != "<synthetic>" {
                lastModel = model
            }
            if let permissionMode = event["permissionMode"] as? String {
                lastPermissionMode = permissionMode
            }
            guard let type = event["type"] as? String,
                  let role = Turn.Role(rawValue: type),
                  let message = event["message"] as? [String: Any]
            else { continue } // unknown event type — skip
            // tool_result blocks (user records) answer an *earlier* turn's
            // tool_use — attach them there before deciding whether this line
            // renders a turn of its own (a result-only line does not). The
            // newest matching turn wins (applyToolResult semantics), and the
            // answering line's index is recorded on that turn's origin.
            // Result images land on the same invoking turn:
            // `.file` refs immediately (position-free), base64 blocks as
            // pendings on its origin — `referenced` mints their `.base64`
            // refs once byte ranges exist. `.file` candidates only attach
            // when the invoking tool IS generate_image (the
            // `generateImageQualifiedToolName` gate — see its doc): the
            // text scan alone misfires on any result that merely mentions
            // a gazzo path.
            var recordPendingImages: [PendingTurnImage] = []
            if let blocks = message["content"] as? [[String: Any]] {
                for update in ToolUseDecoding.resultUpdates(of: blocks) {
                    for turnIndex in turns.indices.reversed() {
                        guard let useIndex = turns[turnIndex].toolUses.firstIndex(
                            where: { $0.toolUseID == update.toolUseID }
                        ) else { continue }
                        turns[turnIndex].toolUses[useIndex].result = update.result
                        origins[turnIndex].resultLineByToolUseID[update.toolUseID] = lineIndex
                        if turns[turnIndex].toolUses[useIndex].name == generateImageQualifiedToolName {
                            for image in update.images where !turns[turnIndex].images.contains(image) {
                                turns[turnIndex].images.append(image)
                            }
                        }
                        break
                    }
                }
                for image in ToolUseDecoding.scanBase64Images(ofBlocks: blocks) {
                    let pending = PendingTurnImage(
                        lineIndex: lineIndex, imageIndex: image.imageIndex, mediaType: image.mediaType
                    )
                    if let ownerID = image.toolUseID {
                        for turnIndex in turns.indices.reversed() {
                            guard let use = turns[turnIndex].toolUses.first(
                                where: { $0.toolUseID == ownerID }
                            ) else { continue }
                            // Supersession is gated the same way as the
                            // `.file` ref it pairs with: only a
                            // generate_image result's path text names this
                            // same image at full size. Any other tool's path
                            // mention attached no file ref, so its base64
                            // block stays the image's only address.
                            if !(image.supersededByFile && use.name == generateImageQualifiedToolName) {
                                origins[turnIndex].pendingImages.append(pending)
                            }
                            break
                        }
                    } else {
                        // A top-level image block — the record's own pasted
                        // attachment, belonging to the turn this line creates.
                        recordPendingImages.append(pending)
                    }
                }
            }
            guard let (text, toolUses, thinking) = content(of: message) else { continue }
            // A line whose content is only tool_result noise is not a turn.
            // A thinking-only line IS one — hidden by default, but the
            // thought must exist for the Thoughts toggle to reveal. So is an
            // image-only line (a pasted attachment with no caption).
            guard !text.isEmpty || !toolUses.isEmpty || !thinking.isEmpty || !recordPendingImages.isEmpty
            else { continue }
            let timestamp = (event["timestamp"] as? String).flatMap {
                fractional.date(from: $0) ?? plain.date(from: $0)
            }
            turns.append(Turn(
                role: role,
                text: text,
                timestamp: timestamp,
                toolUses: toolUses,
                thinking: thinking,
                usage: usage(of: message),
                // The record's own message uuid — the rewind (fork) anchor
                // `--resume-session-at` addresses. Absent on drift: tolerated.
                sourceUUID: event["uuid"] as? String,
                // The API message id — several records share one when a call
                // produced several content blocks (see Turn.messageID).
                messageID: message["id"] as? String
            ))
            origins.append(TurnOrigin(lineIndex: lineIndex, pendingImages: recordPendingImages))
        }
        return ParsedSession(
            cwd: cwd, turns: turns, origins: origins,
            lastModel: lastModel, lastPermissionMode: lastPermissionMode
        )
    }

    /// A message's renderable content: plain string, or the text blocks joined
    /// plus tool_use blocks summarized plus thinking blocks kept as raw text.
    /// `nil` when the content shape is unknown.
    private static func content(
        of message: [String: Any]
    ) -> (text: String, toolUses: [ToolUseSummary], thinking: [String])? {
        if let text = message["content"] as? String {
            return (text, [], [])
        }
        guard let blocks = message["content"] as? [[String: Any]] else { return nil }
        var parts: [String] = []
        var toolUses: [ToolUseSummary] = []
        var thinking: [String] = []
        for block in blocks {
            switch block["type"] as? String {
            case "text":
                if let text = block["text"] as? String, !text.isEmpty { parts.append(text) }
            case "tool_use":
                toolUses.append(ToolUseDecoding.summary(ofToolUseBlock: block))
            case "thinking":
                if let thought = block["thinking"] as? String, !thought.isEmpty { thinking.append(thought) }
            default:
                break // tool_result and image blocks — handled by the parse loop
            }
        }
        return (parts.joined(separator: "\n"), toolUses, thinking)
    }

    /// A hit-count/snippet window around the first match — plain text, no
    /// in-place highlighting (nice-to-have; a simple snippet row
    /// is the chosen minimum). Falls back to a plain prefix if the range
    /// lookup somehow misses (defensive; `match` only calls this after
    /// confirming a match exists).
    private static func snippet(of text: String, around query: String) -> String {
        let radius = 60
        guard let range = text.range(of: query, options: .caseInsensitive) else {
            return String(text.prefix(140))
        }
        let start = text.index(range.lowerBound, offsetBy: -radius, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: radius, limitedBy: text.endIndex) ?? text.endIndex
        var snippet = String(text[start..<end])
        if start != text.startIndex { snippet = "…" + snippet }
        if end != text.endIndex { snippet += "…" }
        return snippet
    }

    private static func usage(of message: [String: Any]) -> TurnUsage? {
        guard let usage = message["usage"] as? [String: Any] else { return nil }
        let input = usage["input_tokens"] as? Int ?? 0
        let output = usage["output_tokens"] as? Int ?? 0
        let cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
        let cacheCreation = usage["cache_creation_input_tokens"] as? Int ?? 0
        guard input > 0 || output > 0 || cacheRead > 0 || cacheCreation > 0 else { return nil }
        return TurnUsage(
            inputTokens: input,
            outputTokens: output,
            cacheReadTokens: cacheRead,
            cacheCreationTokens: cacheCreation,
            model: message["model"] as? String
        )
    }

    /// The catalog row's identity: the first *typed* user prompt. Tag-shaped
    /// texts (`<command-name>…`, injected meta) are passed over when a real
    /// prompt exists further down.
    private static func firstPrompt(of turns: [Turn]) -> String? {
        let prompts = turns.filter { $0.role == .user && !$0.text.isEmpty }
        return prompts.first { !$0.text.hasPrefix("<") }?.text ?? prompts.first?.text
    }
}
