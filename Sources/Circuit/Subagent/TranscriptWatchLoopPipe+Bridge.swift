import Kernel
import Contract

/// Bridge — *connects only* (`.claude/rules/arch-circuit-bridge.md`): a
/// single verb stage whose body is the one `.divert` into
/// `subagentTranscriptWatchLoopPipe(_:)`. No guards, no effects, no logic —
/// mirrors `Sessions/WatchLoopPipe+Bridge.swift`'s exact shape.
///
/// `watchTranscriptPipe`'s own entry point into the shared loop. The loop's
/// own re-arms (`reloadSubagentTranscriptPipe`'s success path,
/// `subagentTranscriptWatchLoopPipe`'s own `.changed` translation) divert
/// into `subagentTranscriptWatchLoopPipe(_:)` directly — they are the loop's
/// own internal glue, not a second top-level entry point, so they skip this
/// Bridge (the same reasoning `streamLoopPipe`'s/`watchLoopPipe`'s own
/// self-diverts skip their Bridges).
package func subagentTranscriptWatchLoopBridgePipe() -> Pipe<WatchCursor, Void> {
    pipeline(note: "Bridge: enter the shared subagent-transcript watch loop (watchTranscriptPipe's entry point)",
             divertsTo: ["Circuit.Subagent.transcriptWatchLoop"]) {
        (_: Kernel, cursor: WatchCursor) -> Verb<Void> in
        .divert(Diversion(subagentTranscriptWatchLoopPipe(cursor), cursor))
    }
    .seal()
}
