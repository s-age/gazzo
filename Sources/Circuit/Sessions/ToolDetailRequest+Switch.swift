import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// the tool-detail resolve (`Compute.Sessions.toolDetailRequest`, pure and
/// unit-tested in Tests/ComputeTests) onto verbs. Named for the **decision**,
/// not a destination.
///
/// The decision arrives as *data* (a bare Optional request) from the
/// preceding stage, which read `ConversationState` directly
/// (`kernel.buffer.read`) and called the resolve symbol on it — so this
/// function is pure translation, no kernel, no calls. The request's owning
/// `LoadToolDetailPayload` never rode along either — it is the
/// `loadToolDetailPipe(_ payload:)` factory's own captured `payload`, passed
/// in here alongside the Optional:
/// - `nil` (already filled — the buffer doubles as the cache —, ref-less
///   because the turn arrived live-streamed and materialized, or a
///   never-digested session) → `.abort` with an empty `ToolDetailDecoded`
///   for the pipe's output type: an accordion expansion with nothing to read
///   is silently done, never a banner.
/// - a request → it flows on into the slice read.
package func toolDetailRequestSwitch(
    _ payload: LoadToolDetailPayload,
    _ request: ToolDetailRequest?
) -> Verb<ToolDetailRequest> {
    guard let request else {
        return .abort(ToolDetailDecoded(
            sessionID: payload.id,
            update: ToolDetailUpdate(toolUseID: payload.toolUseID)
        ) as Any)
    }
    return .next(request)
}
