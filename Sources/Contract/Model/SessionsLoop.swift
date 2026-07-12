import Foundation

// MARK: - Sessions windowed-pair payloads
//
// The windowing pipelines' flowing values (`Circuit/Sessions/LoadOlderTurns.swift`
// / `LoadToolDetail.swift`). They live in Contract — not Circuit — because
// `Compute.Sessions.olderPage`/`toolDetailRequest`'s signatures return the
// resolve-stage values: shared vocabulary, like the stream-loop payloads
// (`StreamLoop.swift`).

/// After the older-page resolve (`Compute.Sessions.olderPage`): which page to
/// read, and where to read it from.
package struct OlderTurnsPage: Sendable, Equatable {
    package let sessionID: SessionID
    package let indexed: IndexedHistoryRef
    /// The page being loaded — the tail of `older` (the turns adjacent to
    /// the currently loaded window), oldest first.
    package let slices: [TurnSlice]

    package init(sessionID: SessionID, indexed: IndexedHistoryRef, slices: [TurnSlice]) {
        self.sessionID = sessionID
        self.indexed = indexed
        self.slices = slices
    }
}

/// The page-in pipe's final value: the re-materialized turns plus how many
/// slices they consumed (what `ConversationState.applyOlderPage` removes
/// from `older`) — `Compute.History.parseTurnSlices`'s carrier Return (the
/// read stage pairs the lines with the page mechanically via `.carry`; the
/// old `OlderTurnsLines` pair type is gone, the `ToolDetailDecoded`
/// precedent).
package struct OlderTurnsParsed: Sendable, Equatable {
    package let sessionID: SessionID
    package let consumedSlices: Int
    package let turns: [Turn]

    package init(sessionID: SessionID, consumedSlices: Int, turns: [Turn]) {
        self.sessionID = sessionID
        self.consumedSlices = consumedSlices
        self.turns = turns
    }
}

/// After the tool-detail resolve (`Compute.Sessions.toolDetailRequest`):
/// which ranges to read, and for which tool_use.
package struct ToolDetailRequest: Sendable, Equatable {
    package let sessionID: SessionID
    package let toolUseID: String
    package let indexed: IndexedHistoryRef
    package let ref: ToolPayloadRef

    package init(sessionID: SessionID, toolUseID: String, indexed: IndexedHistoryRef, ref: ToolPayloadRef) {
        self.sessionID = sessionID
        self.toolUseID = toolUseID
        self.indexed = indexed
        self.ref = ref
    }
}

/// The tool-detail pipe's final value: the decoded payload plus its session
/// key — `Compute.History.decodeToolDetail`'s carrier Return (the read stage
/// pairs the lines with the request mechanically via `.carry`; no dedicated
/// pair type needed).
package struct ToolDetailDecoded: Sendable, Equatable {
    package let sessionID: SessionID
    package let update: ToolDetailUpdate

    package init(sessionID: SessionID, update: ToolDetailUpdate) {
        self.sessionID = sessionID
        self.update = update
    }
}
