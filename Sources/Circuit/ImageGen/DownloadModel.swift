import Kernel
import Contract

/// Pipeline: `Infrastructure.ModelDownload.start (preset rides alongside the minted handle) ▶ effect(ModelDownloadState.begin) ▶ Bridge (divert → loop) ▶ Infrastructure.ModelDownload.nextEvent ▶ effect(publish the event via the state's named transitions) ▶ Switch(progress/componentDone → self-divert | completed/failed/cancelled → abort)`
///
/// The model downloader's saga pair:
/// `downloadModelPipe` is the long-running event loop — `streamLoopPipe`'s
/// shape applied to `Infrastructure.ModelDownload`'s event stream, entered
/// once per "Get …" click. A ~12 GB transfer runs for minutes:
/// `SettingsViewModel` `dispatch`es it from a VM-held `Task` (started by the
/// imagegen tab's download button) and observes completion via
/// `ModelDownloadState.phase` (`awaitModelDownloadSettled`, never
/// `kernel.call`, which is test-only now); `ModelDownloadCircuit.download`
/// itself fire-and-forgets this pipe into a detached `Task` (see that
/// method's doc comment in `Sources/Circuit/Circuit.swift`), so the serial
/// `CommandBus` is never parked for the transfer's whole lifetime.
/// `cancelModelDownloadPipe` is the short command on the normal `dispatch`
/// path (the `Circuit.Agent.stop` shape — settle before the Infrastructure
/// cancel).
///
/// **Deliberately not shared `+Bridge`/`+Switch` part files**: both diverts
/// here are saga-internal (the `WatchArtifacts.swift` choice) — inline
/// stages labeled "Bridge:"/"Switch:" in their `note:`. The Switch only
/// translates `ModelDownloadEvent` — decision *data* from the Infrastructure
/// actor, the one party that knows how the run ended — onto verbs; every
/// state transition is a named `ModelDownloadState` method, so the publish
/// effect stays fetch + place.

// MARK: - The download saga

package func downloadModelPipe(_ preset: ModelDownloadPreset) -> Pipe<ModelDownloadPreset, Void> {
    pipeline(Callable.Infrastructure.ModelDownload.start)   // ModelDownloadPreset -> DownloadHandle (prechecks throw here: already installed, disk full — before any network I/O)
    .map(note: "→ ModelDownloadCursor (presetID from the captured preset — the handle-only output no longer carries it)") {
        ModelDownloadCursor(presetID: preset.id, handle: $0)
    }
    .effect(note: "publish the run into ModelDownloadState (begin: pending component rows + the handle — the cancel saga and the executor's release fetch the handle from the buffer, never a local)") { kernel, cursor in
        await kernel.buffer.mutate(ModelDownloadState.self) {
            $0.begin(preset, handle: cursor.handle)
        }
    }
    .pipe(note: "Bridge: enter the event loop — the run's first nextEvent read",
          divertsTo: ["Circuit.ModelDownload.loop"]) {
        (_: Kernel, cursor: ModelDownloadCursor) -> Verb<Void> in
        .divert(Diversion(modelDownloadLoopPipe(cursor), cursor))
    }
    .seal()
}

/// Pipeline: `Infrastructure.ModelDownload.nextEvent ▶ effect(publish) ▶ Switch(non-terminal → self-divert | terminal → abort)`
///
/// The self-divert loop — the framework guarantees this is an iteration, not
/// a recursion (O(1) stack); never rewrite it as a recursive call.
package func modelDownloadLoopPipe(_ cursor: ModelDownloadCursor) -> Pipe<ModelDownloadCursor, Void> {
    pipeline(note: "project the run's handle — the Switch below still builds its Diversions from the captured cursor, not this stage's own flowing value") {
        (_: Kernel, cursor: ModelDownloadCursor) -> Verb<DownloadHandle> in
        .next(cursor.handle)
    }
    .pipe(Callable.Infrastructure.ModelDownload.nextEvent)   // DownloadHandle -> ModelDownloadEvent
    .effect(note: "publish into ModelDownloadState — every transition is a named state method (terminal ones clear the handle; .cancelled publishes nothing: the cancel saga already settled .idle before the Infrastructure cancel)") { kernel, event in
        switch event {
        case .progress(let progress):
            await kernel.buffer.mutate(ModelDownloadState.self) { $0.applyProgress(progress) }
        case .componentDone(let componentIndex):
            await kernel.buffer.mutate(ModelDownloadState.self) { $0.markComponentDone(componentIndex) }
        case .completed:
            await kernel.buffer.mutate(ModelDownloadState.self) { $0.complete() }
        case .failed(let reason):
            await kernel.buffer.mutate(ModelDownloadState.self) {
                $0.fail(presetID: cursor.presetID, reason: reason)
            }
        case .cancelled:
            break
        }
    }
    .pipe(note: "Switch: progress/componentDone re-arm the loop (self-divert — an iteration, not a recursion); completed/failed/cancelled end it. Translation only — the ending decision is the Infrastructure actor's, arriving as event data",
          divertsTo: ["Circuit.ModelDownload.loop"]) {
        (_: Kernel, event: ModelDownloadEvent) -> Verb<Void> in
        switch event {
        case .progress, .componentDone:
            return .divert(Diversion(modelDownloadLoopPipe(cursor), cursor))
        case .completed, .failed, .cancelled:
            return .abort(())
        }
    }
    .seal()
}

/// Executor: a stateless error boundary. The loop's normal ends (terminal
/// event → abort) return without throwing — this catch covers everything
/// sideways: the start prechecks (already installed, disk full), an unbound
/// symbol, a nextEvent on a released handle, and the caller's Task being
/// cancelled at quit. Release fetches the handle from the buffer (never a
/// local) and cancels idempotently; a real failure lands in
/// `ModelDownloadState` (the section renders it) AND the global banner (the
/// call site's Task drops the throw via `try?`); cancellation settles back
/// to `.idle` with no banner.
package func downloadModel(_ kernel: Kernel, _ preset: ModelDownloadPreset) async throws {
    do {
        try await kernel.run(downloadModelPipe(preset), preset)
    } catch {
        await releaseModelDownload(kernel, preset: preset, error: error)
        throw error
    }
}

/// The executor's release fallback — fetch (the buffer-held handle) then
/// release (dispatch the idempotent `Circuit.ModelDownload.release` saga,
/// never awaited — Infrastructure cancel also deletes staging), then publish
/// how it ended (identity is the captured `preset`, never a resolve) — the
/// `releaseArtifactWatch` shape.
func releaseModelDownload(_ kernel: Kernel, preset: ModelDownloadPreset, error: any Error) async {
    if let handle = await kernel.buffer.read(ModelDownloadState.self).handle {
        kernel.dispatch(Callable.Circuit.ModelDownload.release, handle)
    }
    if error is CancellationError {
        await kernel.buffer.mutate(ModelDownloadState.self) { $0.settleCancelled() }
    } else {
        await kernel.buffer.mutate(ModelDownloadState.self) {
            $0.fail(presetID: preset.id, reason: error.localizedDescription)
        }
        await kernel.buffer.mutate(KernelErrorState.self) {
            $0.message = "\(Callable.Circuit.ModelDownload.download.id): \(error.localizedDescription)"
        }
    }
}

// MARK: - The cancel saga

/// Pipeline: `Switch(ModelDownloadState.handle — none → abort) ▶ effect(settleCancelled — BEFORE the Infrastructure cancel) ▶ Infrastructure.ModelDownload.cancel (tap)`
///
/// Ordering is load-bearing (the `stopAgentPipe` settle-before-SIGTERM
/// shape): `.idle` is settled *before* `Infrastructure.ModelDownload.cancel`
/// aborts the transfer, so the loop's own `.cancelled` event — which can
/// only follow the abort — finds the settle already done and publishes
/// nothing; a user cancel never flashes a failure.
package func cancelModelDownloadPipe() -> Pipe<Void, Void> {
    pipeline(note: "Switch: resolve the live download handle (ModelDownloadState) — no handle → abort (the download already ended; a stale Cancel is silently done)") {
        (kernel: Kernel, _: Void) -> Verb<DownloadHandle> in
        guard let handle = await kernel.buffer.read(ModelDownloadState.self).handle else {
            return .abort(())
        }
        return .next(handle)
    }
    .effect(note: "settle back to .idle BEFORE the Infrastructure cancel — a cancelled download is not a failure, nothing renders red") { kernel, _ in
        await kernel.buffer.mutate(ModelDownloadState.self) { $0.settleCancelled() }
    }
    .tap(Callable.Infrastructure.ModelDownload.cancel, note: "abort the transfer + delete staging (idempotent)")
    .map(note: "Void out — everything published already") { _ in () }
    .seal()
}

/// Executor: no pre-pipe state — the pipe publishes everything itself.
package func cancelModelDownload(_ kernel: Kernel) async throws {
    try await kernel.run(cancelModelDownloadPipe(), ())
}

// MARK: - The release saga (teardown-only)

/// Pipeline: `Infrastructure.ModelDownload.cancel`
///
/// The idempotent low-level release `releaseModelDownload` dispatches from
/// its teardown fallback — distinct from the user-facing
/// `cancelModelDownloadPipe` above, which settles `ModelDownloadState`
/// itself; this saga does not (the caller already decided, and will
/// publish, how the run ended). A thin one-stage pipe, the
/// `exportArtifactPipe` shape.
package func releaseModelDownloadHandlePipe(_ handle: DownloadHandle) -> Pipe<DownloadHandle, Void> {
    pipeline(Callable.Infrastructure.ModelDownload.cancel)   // DownloadHandle -> Void
        .seal()
}

/// Executor: no pre-pipe state — the pipe aborts the transfer (+ deletes
/// staging) and nothing else.
package func releaseModelDownloadHandle(_ kernel: Kernel, _ handle: DownloadHandle) async throws {
    try await kernel.run(releaseModelDownloadHandlePipe(handle), handle)
}
