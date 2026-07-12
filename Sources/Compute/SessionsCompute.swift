import Foundation
import Contract

// MARK: - SessionsCompute — the Sessions pipelines' decisions and compositions
//
// Pure leaf handlers behind `Callable.Compute.Sessions.*`. Circuit's Sessions
// sagas call these and only translate the returned data into flow ("Compute
// decides, Circuit translates" — arch-circuit.md); the rich behavioral
// contracts live as doc comments on the port requirements
// (`Contract/Ports/Compute.swift`), where the macro lifts them into
// `Symbol.description` for the wiring graph.

extension SessionsCompute {
    package func deleteVerdict(_ status: RunStatus?) -> Bool {
        status != .streaming
    }

    package func hydrationVerdict(_ payload: HydrationVerdictComputePayload) -> Bool {
        if payload.status == .streaming { return false }
        if let indexed = payload.indexed, indexed.modifiedAt == payload.file.modifiedAt { return false }
        return true
    }

    package func renamedMeta(_ payload: RenamedMetaComputePayload) -> SessionMeta {
        var renamed = payload.meta
        renamed.name = Self.normalizedName(payload.name)
        return renamed
    }

    package func olderPage(_ payload: OlderPageComputePayload) -> OlderTurnsPage? {
        guard !payload.isLoading,
              let indexed = payload.indexed,
              !payload.older.isEmpty
        else { return nil }
        return OlderTurnsPage(
            sessionID: payload.id,
            indexed: indexed,
            slices: Array(payload.older.suffix(ConversationWindow.size))
        )
    }

    package func toolDetailRequest(_ payload: ToolDetailRequestComputePayload) -> ToolDetailRequest? {
        guard let indexed = payload.indexed,
              let tool = payload.turns
                  .reversed()
                  .lazy
                  .flatMap(\.toolUses)
                  .first(where: { $0.toolUseID == payload.toolUseID }),
              tool.body == nil, tool.result == nil,
              let ref = tool.payloadRef, !ref.isEmpty
        else { return nil }
        return ToolDetailRequest(
            sessionID: payload.id,
            toolUseID: payload.toolUseID,
            indexed: indexed,
            ref: ref
        )
    }

    /// The ONE record-name trim rule — trim whitespace/newlines, blank →
    /// `nil` — shared by `renamedMeta` here and `AgentCompute.startMeta`
    /// (the same idiom `HistoryCompute.importedMeta` spells out) so a
    /// record's name reads the same regardless of which path composed it.
    static func normalizedName(_ name: String?) -> String? {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty ?? true) ? nil : trimmed
    }
}
