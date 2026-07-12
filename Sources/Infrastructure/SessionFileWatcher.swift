import Foundation
import Contract
#if canImport(Darwin)
import Darwin
#endif

/// Per-file kqueue watcher backing `HistoryStoring.watch`/`nextChange`/
/// `unwatch` (reflects external file changes). One
/// `DispatchSourceFileSystemObject` per `WatchHandle`, attached to the
/// file's own FD (never a directory, unlike
/// `QueueDirectoryWatcher` — mirrors its DispatchSource lifecycle otherwise:
/// same debounce-by-generation idiom, same resume/cancel discipline).
///
/// Each handle's state lives behind actor isolation (the "lock" the design
/// calls for — an actor's mutual exclusion, not a separate `Mutex`, since
/// every mutation here already happens on this actor): a pending
/// `nextChange` continuation, a `dirty` latch for an event that arrived with
/// no waiter, and an `isUnwatched` flag. The DispatchSource's event/cancel
/// handlers run on a private `DispatchQueue` — off the actor — so they hop
/// back in via `Task { await self... }`, the same shape
/// `ClaudeCLIAgent.markExited`'s `terminationHandler` uses.
///
/// `internal` — the module's surface is the `HistoryStoring` port (Contract);
/// `ClaudeHistoryStore` holds one instance and delegates its 3 new methods.
actor SessionFileWatcher {
    /// One handle's live state. `path` is kept (not just the open
    /// descriptor) so a delivered event can be resolved to `.changed`/
    /// `.vanished` by a fresh `fileExists` check at the moment of delivery —
    /// simpler and more current than trying to remember which of
    /// `.write`/`.extend`/`.delete`/`.rename` fired.
    private struct Watch {
        let path: String
        let source: any DispatchSourceFileSystemObject
        var pending: CheckedContinuation<SessionFileChangeSignal, Error>?
        var dirty: Bool = false
        var isUnwatched: Bool = false
        /// Debounce generation (the `QueueDirectoryWatcher.generation`
        /// idiom): each event bumps it; a delayed fire only takes effect if
        /// it is still the latest, coalescing a burst of writes into one
        /// dirty-latch/resume.
        var generation: Int = 0
    }

    private var watches: [WatchHandle: Watch] = [:]
    private let queue = DispatchQueue(label: "com.gazzo.session.file.watcher")
    private let debounceInterval: TimeInterval

    init(debounceInterval: TimeInterval = 0.2) {
        self.debounceInterval = debounceInterval
    }

    /// Open `ref.path` for event-only monitoring and start a
    /// `DispatchSourceFileSystemObject` watching writes/extends/deletes/
    /// renames. `nil` if the file cannot be opened (already gone, or never
    /// existed) — this is the ONLY failure mode `open` has here, so the
    /// inversion is total: no other throw source remains in this function.
    func watch(_ ref: SessionFileRef) async throws -> WatchHandle? {
        let descriptor = open(ref.path, O_EVTONLY)
        guard descriptor >= 0 else {
            return nil
        }
        let handle = WatchHandle()
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .delete, .rename],
            queue: queue
        )
        watches[handle] = Watch(path: ref.path, source: source)
        source.setEventHandler { [weak self] in
            Task { await self?.scheduleFire(handle) }
        }
        source.setCancelHandler {
            close(descriptor)
        }
        source.resume()
        return handle
    }

    /// Await the handle's next signal. Order of checks (load-bearing, per
    /// the port's contract): `isUnwatched`/unknown handle → immediate
    /// `.stopped`; a latched `dirty` event → immediate `.changed`/`.vanished`
    /// (cleared); otherwise park a continuation. Cancellation is guarded by
    /// `withTaskCancellationHandler`, with a pre-registration
    /// `Task.isCancelled` check (inside the continuation closure — still
    /// synchronous, still actor-isolated, no suspension has happened yet) so
    /// a cancel racing the call can never leave a continuation registered
    /// that nothing will ever resume.
    func nextChange(_ handle: WatchHandle) async throws -> SessionFileChangeSignal {
        guard let watch = watches[handle], !watch.isUnwatched else {
            return .stopped
        }
        if watch.dirty {
            watches[handle]?.dirty = false
            return currentSignal(forPath: watch.path)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SessionFileChangeSignal, Error>) in
                guard let current = watches[handle], !current.isUnwatched, !Task.isCancelled else {
                    continuation.resume(returning: .stopped)
                    return
                }
                watches[handle]?.pending = continuation
            }
        } onCancel: {
            Task { await self.resumePendingAsStopped(handle) }
        }
    }

    /// End one watch (idempotent — an unknown/already-ended handle is a
    /// no-op). Cancels the DispatchSource, resolves any pending `nextChange`
    /// with `.stopped`, and latches `isUnwatched` so every later `nextChange`
    /// on this handle also answers `.stopped` immediately. This actor has no
    /// way to synchronize the resume with a caller's own buffer write —
    /// callers (Circuit) that need that ordering must write their buffer
    /// state BEFORE calling this.
    func unwatch(_ handle: WatchHandle) async {
        guard let watch = watches[handle], !watch.isUnwatched else { return }
        watches[handle] = nil
        watch.source.cancel()
        watch.pending?.resume(returning: .stopped)
    }

    // MARK: - Private

    private func currentSignal(forPath path: String) -> SessionFileChangeSignal {
        FileManager.default.fileExists(atPath: path) ? .changed : .vanished
    }

    /// The event handler's actor-isolated half: bump the handle's debounce
    /// generation and schedule a delayed fire that only takes effect if it
    /// is still the latest by the time it runs.
    private func scheduleFire(_ handle: WatchHandle) {
        guard watches[handle] != nil else { return }
        watches[handle]!.generation += 1
        let mine = watches[handle]!.generation
        let interval = debounceInterval
        Task {
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            self.fireIfCurrent(handle, generation: mine)
        }
    }

    /// The debounced fire: resume a pending waiter immediately, or latch
    /// `dirty` for the next `nextChange` to pick up. A generation that no
    /// longer matches (a later write already rescheduled) or an ended watch
    /// is silently dropped — the newer scheduled fire (or nothing, if
    /// unwatched) is authoritative.
    private func fireIfCurrent(_ handle: WatchHandle, generation: Int) {
        guard var watch = watches[handle], watch.generation == generation, !watch.isUnwatched else { return }
        if let continuation = watch.pending {
            watch.pending = nil
            watches[handle] = watch
            continuation.resume(returning: currentSignal(forPath: watch.path))
        } else {
            watch.dirty = true
            watches[handle] = watch
        }
    }

    /// The cancellation handler's half: resume a pending waiter with
    /// `.stopped` (a no-op if none is pending — e.g. the pre-registration
    /// `Task.isCancelled` check already answered inline).
    private func resumePendingAsStopped(_ handle: WatchHandle) {
        guard let continuation = watches[handle]?.pending else { return }
        watches[handle]?.pending = nil
        continuation.resume(returning: .stopped)
    }
}
