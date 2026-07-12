import Foundation

// MARK: - Windowed history vocabulary
//
// The initial hydration digests the whole jsonl in ONE pass (full JSON
// analysis — role/tool_result joining/usage aggregation are session-accurate)
// but the buffer only ever holds the tail window, a byte-range index for the
// older turns, and the aggregate. Older pages and tool payloads are read back
// on demand through `Infrastructure.History.readSlices`.

/// How many turns the conversation window holds — the initial hydration's tail
/// size and each older page's size. A Contract constant, not a setting.
package enum ConversationWindow {
    package static let size = 50
}

/// One byte span inside a session file — the unit of the older-turn index and
/// the tool-payload refs. Offsets are file offsets of the line's raw bytes
/// (newline excluded), so a slice read re-decodes exactly the indexed line.
package struct ByteRange: Sendable, Equatable, Hashable {
    package let offset: Int64
    package let length: Int

    package init(offset: Int64, length: Int) {
        self.offset = offset
        self.length = length
    }
}

/// The file identity an index was built against: size + mtime at index time.
/// `readSlices` treats a *shrunken* file as stale (`StaleHistoryIndexError` —
/// the file was rewritten, every offset is void); a grown file keeps every
/// indexed range valid because Claude Code's jsonl is append-only (rewind
/// forks into a NEW file; it never rewrites earlier lines). `modifiedAt` is
/// what the hydration verdict compares to skip a re-digest of an unchanged
/// file.
package struct IndexStamp: Sendable, Equatable {
    package let size: Int64
    package let modifiedAt: Date

    package init(size: Int64, modifiedAt: Date) {
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

/// One session file's raw contents *with position*: the jsonl lines plus each
/// line's byte range and the stamp the ranges are valid against. What
/// `Infrastructure.History.index` returns and `Compute.History.digest`
/// consumes — transient (the digest keeps only the window), never buffered.
package struct SessionRawIndexed: Sendable, Equatable {
    package let ref: SessionFileRef
    package let stamp: IndexStamp
    /// The file's lines — one jsonl event per element.
    package let lines: [String]
    /// `lines[i]`'s byte span — always `lines.count == ranges.count`.
    package let ranges: [ByteRange]

    package init(ref: SessionFileRef, stamp: IndexStamp, lines: [String], ranges: [ByteRange]) {
        self.ref = ref
        self.stamp = stamp
        self.lines = lines
        self.ranges = ranges
    }
}

/// One older (not-yet-materialized) turn: every line that contributed to it —
/// its record line first, then the tool_result lines that answered its
/// tool_use blocks. Self-contained by construction (the digest resolved the
/// result-to-turn joins over the whole file), so paging a slice back in never
/// meets an orphan tool_result.
package struct TurnSlice: Sendable, Equatable {
    package let lines: [ByteRange]

    package init(lines: [ByteRange]) {
        self.lines = lines
    }
}

/// Where a windowed `ToolUseSummary`'s heavy payload lives on disk: the record
/// line to re-parse for the `body` (set only when a body exists) and the
/// tool_result line for the `result` (set only when one was recorded). `nil`
/// on both sides means the chip has nothing to expand.
package struct ToolPayloadRef: Sendable, Equatable {
    package let bodyLine: ByteRange?
    package let resultLine: ByteRange?

    package init(bodyLine: ByteRange? = nil, resultLine: ByteRange? = nil) {
        self.bodyLine = bodyLine
        self.resultLine = resultLine
    }

    package var isEmpty: Bool { bodyLine == nil && resultLine == nil }

    /// The byte ranges one detail read fetches, in pairing order (the body
    /// side first when present, then the result side) — what
    /// `Circuit.Sessions.loadToolDetail` hands to `readSlices`, and the
    /// order `Compute.History.decodeToolDetail` pairs the returned lines
    /// back against.
    package var ranges: [ByteRange] { [bodyLine, resultLine].compactMap { $0 } }
}

/// One lazily-decoded tool payload, addressed at the `tool_use` it belongs to
/// — what `Compute.History.decodeToolDetail` returns and the
/// `Circuit.Sessions.loadToolDetail` effect fills into the buffered turn
/// (kept there afterwards: the buffer doubles as the cache).
package struct ToolDetailUpdate: Sendable, Equatable {
    package let toolUseID: String
    package let body: ToolUseBody?
    package let result: ToolResultSummary?

    package init(toolUseID: String, body: ToolUseBody? = nil, result: ToolResultSummary? = nil) {
        self.toolUseID = toolUseID
        self.body = body
        self.result = result
    }
}

/// The session-wide usage aggregate the composer gauge reads — computed over
/// the WHOLE file by the digest's one pass (windowing must not skew the API
/// call count), then advanced live by the stream loop as turns append.
package struct ConversationAggregate: Sendable, Equatable {
    /// Distinct API calls (grouped by `Turn.messageID` — one call fans out
    /// into one record per content block; a `nil` id counts as its own call).
    package var apiCallCount: Int
    /// Every `tool_use` block across the session.
    package var toolUseCount: Int
    /// Session-lifetime tokens newly written into context (fresh input +
    /// cache creation, per API call). Cache reads are deliberately excluded.
    package var cumulativeNewInputTokens: Int
    /// Session-lifetime output tokens, per API call.
    package var cumulativeOutputTokens: Int
    /// The newest usage-bearing record's usage — the context reading and the
    /// gauge's model/denominator source.
    package var latestUsage: TurnUsage?
    /// The `messageID`s already counted — what keeps live increments from
    /// double-counting a call's per-block records.
    package var seenMessageIDs: Set<String>

    package init(
        apiCallCount: Int = 0,
        toolUseCount: Int = 0,
        cumulativeNewInputTokens: Int = 0,
        cumulativeOutputTokens: Int = 0,
        latestUsage: TurnUsage? = nil,
        seenMessageIDs: Set<String> = []
    ) {
        self.apiCallCount = apiCallCount
        self.toolUseCount = toolUseCount
        self.cumulativeNewInputTokens = cumulativeNewInputTokens
        self.cumulativeOutputTokens = cumulativeOutputTokens
        self.latestUsage = latestUsage
        self.seenMessageIDs = seenMessageIDs
    }

    /// Fold one turn in — the ONE aggregation rule, shared by the digest's
    /// full pass and the stream loop's live increments so the two can never
    /// drift. Tool uses count on every record (blocks are per-record); API
    /// calls and usage sums dedupe by `messageID`.
    package mutating func absorb(_ turn: Turn) {
        toolUseCount += turn.toolUses.count
        guard turn.role == .assistant else { return }
        if let usage = turn.usage { latestUsage = usage }
        if let messageID = turn.messageID {
            guard seenMessageIDs.insert(messageID).inserted else { return }
        }
        apiCallCount += 1
        if let usage = turn.usage {
            cumulativeNewInputTokens += usage.inputTokens + usage.cacheCreationTokens
            cumulativeOutputTokens += usage.outputTokens
        }
    }
}

/// What one digest pass produced: the tail window (payloads ref'd, not
/// materialized), the older-turn index, the session-wide aggregate, and the
/// file identity the byte ranges are valid against.
package struct ConversationDigest: Sendable, Equatable {
    package let ref: SessionFileRef
    package let stamp: IndexStamp
    /// The tail `ConversationWindow.size` turns, ready to render.
    package let window: [Turn]
    /// Everything before the window, oldest first — the infinite scroll's
    /// remaining pages.
    package let older: [TurnSlice]
    package let aggregate: ConversationAggregate

    package init(
        ref: SessionFileRef,
        stamp: IndexStamp,
        window: [Turn],
        older: [TurnSlice],
        aggregate: ConversationAggregate
    ) {
        self.ref = ref
        self.stamp = stamp
        self.window = window
        self.older = older
        self.aggregate = aggregate
    }

    /// The value an aborted hydration pipeline flows out with (`kernel.run`
    /// discards it — the abort paths publish nothing).
    package static func skipped() -> ConversationDigest {
        ConversationDigest(
            ref: SessionFileRef(id: "", path: "", modifiedAt: .distantPast),
            stamp: IndexStamp(size: 0, modifiedAt: .distantPast),
            window: [],
            older: [],
            aggregate: ConversationAggregate()
        )
    }
}

/// The slice-read resolution one session's buffer entry keeps: which file the
/// older index / payload refs point into, and the stamp they are valid
/// against.
package struct IndexedHistoryRef: Sendable, Equatable {
    package let ref: SessionFileRef
    package let stamp: IndexStamp

    package init(ref: SessionFileRef, stamp: IndexStamp) {
        self.ref = ref
        self.stamp = stamp
    }
}
