import Kernel
import Contract

/// Bridge — *connects only* (`.claude/rules/arch-circuit-bridge.md`): a
/// single verb stage whose body is the one `.divert` into `streamLoopPipe()`.
/// No guards, no effects, no logic — the moment any grow here, this stops
/// being a Bridge and must be promoted to a saga stage.
///
/// The shared entry every agent saga forward-drives: `startAgent`,
/// `resumeAgent` and `rewindAgent` all end with
/// `kernel.run(streamLoopBridgePipe(), cursor)`. One shared part, never
/// per-saga copies — `Diversion` is plain data, so sharing is free. Entering
/// via `.divert` (rather than the executors running `streamLoopPipe()`
/// directly) keeps the run *a divert* per the architecture: `runStages`
/// replaces its stage list on the jump, releasing this stage and its captures
/// on the spot (O(1) stack, no back-references), and the wiring graph shows
/// the jump.
package func streamLoopBridgePipe() -> Pipe<StreamCursor, AgentResult> {
    pipeline(note: "Bridge: enter the shared stream loop (start, resume and rewind divert into the same pipe)",
             divertsTo: ["Circuit.Agent.streamLoop"]) {
        (_: Kernel, cursor: StreamCursor) -> Verb<AgentResult> in
        .divert(Diversion(streamLoopPipe(), cursor))
    }
    .seal()
}
