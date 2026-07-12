import Kernel
import Contract

/// Bridge — *connects only* (`.claude/rules/arch-circuit-bridge.md`): a
/// single verb stage whose body is the one `.divert` into `watchLoopPipe(_:)`.
/// No guards, no effects, no logic — mirrors `StreamLoopPipe+Bridge.swift`'s
/// exact shape.
///
/// `watchSessionPipe`'s own entry point into the shared watch loop. The
/// loop's own re-arms (`reloadRewatchPipe`'s success path,
/// `watchLoopPipe`'s own `.changed`/`.vanished` translations) divert into
/// `watchLoopPipe(_:)` directly — they are the loop's own internal glue, not
/// a second top-level entry point, so they skip this Bridge (the same
/// reasoning `streamLoopPipe`'s own self-divert skips
/// `streamLoopBridgePipe`).
package func watchLoopBridgePipe() -> Pipe<WatchCursor, Void> {
    pipeline(note: "Bridge: enter the shared watch loop (watchSessionPipe's entry point)",
             divertsTo: ["Circuit.Sessions.watchLoop"]) {
        (_: Kernel, cursor: WatchCursor) -> Verb<Void> in
        .divert(Diversion(watchLoopPipe(cursor), cursor))
    }
    .seal()
}
