import Kernel
import Contract

/// Pipeline: `Infrastructure.Artifact.watch ▶ effect(ArtifactsState.watch) ▶ Bridge (divert → reload, the initial pass) ▶ [Circuit.Artifact.scan] ▶ Bridge (divert → loop) ▶ Infrastructure.Artifact.nextChange ▶ Switch(.changed → divert(reload) | .stopped → abort)`
///
/// The Artifact browser's images-directory watch —
/// `watchSubagentsPipe`'s shape applied to the single fixed `~/.gazzo/images`
/// directory (no per-session cursor needed: the watch handle alone is enough
/// state to carry). Long-running like the subagent directory watch and the
/// ImageGen MCP serve loop: `ArtifactViewModel` `dispatch`es it on the pane's
/// first appearance and does not wait for it to end (this watch runs for
/// the app's whole lifetime, so there is nothing meaningful to await);
/// `ArtifactCircuit.watch` itself fire-and-forgets this pipe into a detached
/// `Task` (see that method's doc comment in `Sources/Circuit/Circuit.swift`),
/// so the serial `CommandBus` is never parked for the watch's lifetime.
/// Quit-time teardown dispatches `Circuit.Artifact.unwatch` with the handle
/// read from `ArtifactsState.watch`, never `kernel.call`, which is test-only
/// now.
///
/// **Deliberately not shared `+Bridge`/`+Switch` part files**: both diverts
/// here are saga-internal (unlike `StreamLoopPipe+Bridge.swift`, shared by 3
/// different sagas) — inline stages labeled "Bridge:"/"Switch:" in their
/// `note:`, the same choice `WatchSubagents.swift` makes for its own
/// saga-internal diverts.

// MARK: - Arm

package func armArtifactWatchPipe() -> Pipe<Void, Void> {
    pipeline(Callable.Infrastructure.Artifact.watch)   // Void -> ArtifactWatchHandle
        .effect(note: "publish the watch handle (ArtifactsState.watch) — the executor's catch fetches it from the buffer to release the kqueue, never from a local") { kernel, handle in
            await kernel.buffer.mutate(ArtifactsState.self) { $0.watch = handle }
        }
        .pipe(note: "Bridge: enter the reload pipe — this IS the initial pass (Infrastructure.Artifact.watch armed its kqueue before returning, so nothing between arm and the first scan is missed)",
              divertsTo: ["Circuit.Artifact.reload"]) {
            (_: Kernel, handle: ArtifactWatchHandle) -> Verb<Void> in
            .divert(Diversion(artifactReloadPipe(handle), handle))
        }
        .seal()
}

/// Pipeline: `Circuit.Artifact.scan (the ordinary dispatch endpoint, called here as a nested composing call) ▶ Bridge (divert → loop, re-arm)`
///
/// Shared by the arm pipe above (the initial pass) and the loop's `.changed`
/// branch (every later re-arm). Reuses `Circuit.Artifact.scan` itself rather
/// than inlining `Infrastructure.Artifact.scan ▶ Compute.Artifact.pair` a
/// second time — a plain `kernel.call` (not a `.divert`), so this stage keeps
/// control to continue into the re-arm below (the `serveImageGenQueueJobPipe`
/// "run the ordinary saga, then continue" idiom).
package func artifactReloadPipe(_ handle: ArtifactWatchHandle) -> Pipe<ArtifactWatchHandle, Void> {
    pipeline(note: "re-scan via the ordinary Circuit.Artifact.scan endpoint's own executor — a same-device Swift call, not a kernel.call, since this pipe must continue afterward to re-arm the loop") {
        (kernel: Kernel, handle: ArtifactWatchHandle) -> Verb<ArtifactWatchHandle> in
        try await scanArtifacts(kernel)
        return .next(handle)
    }
    .pipe(note: "Bridge: re-arm the watch loop — a successful reload is not a reason to stop watching",
          divertsTo: ["Circuit.Artifact.watchLoop"]) {
        (_: Kernel, handle: ArtifactWatchHandle) -> Verb<Void> in
        .divert(Diversion(artifactWatchLoopPipe(handle), handle))
    }
    .seal()
}

/// Pipeline: `Infrastructure.Artifact.nextChange ▶ Switch(.changed → divert(reload) | .stopped → abort)`
///
/// The self-divert loop — every re-arm (the reload pipe's own tail) diverts
/// straight back in. The framework guarantees this is an iteration, not a
/// recursion (O(1) stack) — never rewrite it as a recursive call.
package func artifactWatchLoopPipe(_ handle: ArtifactWatchHandle) -> Pipe<ArtifactWatchHandle, Void> {
    pipeline(Callable.Infrastructure.Artifact.nextChange)   // ArtifactWatchHandle -> ArtifactWatchSignal (the flowing cursor IS the handle here, so no .map is needed before the .pipe; the Switch below still builds its Diversions from the captured `handle`, unaffected by this stage's own cursor)
    .pipe(note: "Switch: .changed re-scans via the reload pipe (a framework-guaranteed iteration, O(1) stack); .stopped ends the loop (unwatch, or the pane-lifetime Task was cancelled at quit/teardown)",
          divertsTo: ["Circuit.Artifact.reload"]) {
        (_: Kernel, signal: ArtifactWatchSignal) -> Verb<Void> in
        switch signal {
        case .changed:
            return .divert(Diversion(artifactReloadPipe(handle), handle))
        case .stopped:
            return .abort(())
        }
    }
    .seal()
}

// MARK: - Executor

/// Executor: the loop's normal end (`.stopped` after unwatch/quit-time
/// cancellation) returns without throwing — this `catch` covers everything
/// that can end it sideways (a listing I/O error, an unbound symbol):
/// release the kqueue via the buffer-held handle (never a local), and for
/// real failures raise the global banner. Cancellation (pane teardown, quit)
/// skips the banner.
package func watchArtifacts(_ kernel: Kernel) async throws {
    do {
        try await kernel.run(armArtifactWatchPipe(), ())
    } catch {
        await releaseArtifactWatch(kernel)
        if !(error is CancellationError) {
            await kernel.buffer.mutate(KernelErrorState.self) {
                $0.message = "\(Callable.Circuit.Artifact.watch.id): \(error.localizedDescription)"
            }
        }
        throw error
    }
}

/// The executor's release fallback — fetch (the buffer-held watch handle)
/// then release (dispatch the idempotent `Circuit.Artifact.unwatch` saga,
/// never awaited — release is always the last thing on this exit path), the
/// `releaseImageGenQueueWatch` shape.
func releaseArtifactWatch(_ kernel: Kernel) async {
    guard let handle = await kernel.buffer.read(ArtifactsState.self).watch else { return }
    kernel.dispatch(Callable.Circuit.Artifact.unwatch, handle)
    await kernel.buffer.mutate(ArtifactsState.self) { $0.watch = nil }
}

// MARK: - The unwatch saga (teardown-only)

/// Pipeline: `Infrastructure.Artifact.unwatch`
///
/// The idempotent release counterpart to `armArtifactWatchPipe`'s arm —
/// `releaseArtifactWatch` dispatches this (never `kernel.call`s it) so the
/// pane's teardown/error boundary can hand the kqueue back without awaiting
/// it. A thin one-stage pipe, the `exportArtifactPipe` shape: no `.effect`
/// here — the caller already cleared `ArtifactsState.watch` itself.
package func unwatchArtifactPipe(_ handle: ArtifactWatchHandle) -> Pipe<ArtifactWatchHandle, Void> {
    pipeline(Callable.Infrastructure.Artifact.unwatch)   // ArtifactWatchHandle -> Void
        .seal()
}

/// Executor: no pre-pipe state — the pipe releases the kqueue and nothing else.
package func unwatchArtifact(_ kernel: Kernel, _ handle: ArtifactWatchHandle) async throws {
    try await kernel.run(unwatchArtifactPipe(handle), handle)
}
