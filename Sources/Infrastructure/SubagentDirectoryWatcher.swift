import Foundation
import Contract
#if canImport(Darwin)
import Darwin
#endif

/// The staged directory watcher backing `SubagentStoring.watchSubagents`/
/// `nextSubagentChange`/`unwatchSubagents`. A separate actor — not
/// `SessionFileWatcher` (per-file kqueue) nor `QueueDirectoryWatcher`
/// (creates its directory if missing, which `~/.claude/projects` being
/// read-only rules out here): this is effectively a third kind of watcher,
/// for "watch a directory that may not exist yet, escalating through the
/// levels that DO appear".
///
/// **Staging, made simple**: rather than track "which of the 3 levels is
/// currently armed" as a state machine that reacts differently per level,
/// every delivered kqueue event re-runs the SAME "which is the deepest
/// currently-existing level" check (`currentTarget`) that `watch(...)` uses
/// to pick the STARTING level. If the deepest existing level changed (a
/// deeper directory just appeared), the old `DispatchSourceFileSystemObject`
/// is swapped for a new one on the new target; either way the caller is told
/// `.entriesChanged` — `Infrastructure.Subagent.listSubagents` re-resolves
/// `subagents/` fresh on every call, so an escalation-only event (that finds
/// nothing new yet) is a harmless no-op re-list, never a wrong signal. This
/// is what lets the whole 3-level staging live behind ONE handle with no
/// per-level vocabulary leaking out to the caller.
///
/// **`.vanished` is terminal at every level**: if the CURRENTLY watched
/// directory itself disappears (rename/delete), the watch reports
/// `.vanished` and does not re-arm a shallower level — the same "no
/// step-down" discipline `SessionFileWatcher`'s single-file watch already
/// established, applied here across levels instead of just to one file.
///
/// Per-handle state lives behind actor isolation (this actor's own mutual
/// exclusion, not a separate lock): a pending `nextSubagentChange`
/// continuation, a `dirty` latch for a signal that arrived with no waiter,
/// and a debounce generation — the exact `SessionFileWatcher` idiom. The
/// DispatchSource's event/cancel handlers run on a private `DispatchQueue`
/// (off the actor), hopping back in via `Task { await self... }`.
///
/// `internal` — the module's surface is the `SubagentStoring` port
/// (Contract); `ClaudeHistoryStore` holds one instance and delegates to it.
actor SubagentDirectoryWatcher {
    /// Which of the 3 levels is currently the deepest one that exists — kept
    /// only for logging/introspection inside this actor; never surfaces on
    /// the port (Circuit never sees it by design).
    private enum Stage: Sendable {
        case awaitingSessionDir
        case awaitingSubagentsDir
        case watchingEntries
    }

    private struct Watch {
        /// `<projectDir>/<sessionId>/` — never itself watched directly at
        /// the topmost stage (its PARENT, `<projectDir>`, is), but always
        /// the reference point `currentTarget` checks existence against.
        let sessionDir: URL
        /// `<projectDir>/<sessionId>/subagents/`.
        let subagentsDir: URL
        var stage: Stage
        /// The directory currently open for events — `subagentsDir`,
        /// `sessionDir`, or `sessionDir`'s parent (`<projectDir>`),
        /// depending on `stage`.
        var target: URL
        var source: (any DispatchSourceFileSystemObject)?
        var pending: CheckedContinuation<SubagentWatchSignal, Error>?
        var dirty: SubagentWatchSignal?
        var isUnwatched: Bool = false
        /// Debounce generation (the `SessionFileWatcher`/`QueueDirectoryWatcher`
        /// idiom): each event bumps it; a delayed fire only takes effect if
        /// it is still the latest, coalescing a burst of writes (e.g. the
        /// temp+rename pair) into one dirty-latch/resume.
        var generation: Int = 0
    }

    private var watches: [SubagentWatchHandle: Watch] = [:]
    private let queue = DispatchQueue(label: "com.gazzo.subagent.directory.watcher")
    private let debounceInterval: TimeInterval

    init(debounceInterval: TimeInterval = 0.2) {
        self.debounceInterval = debounceInterval
    }

    /// Arm a staged watch over `sessionDir`/`subagentsDir` (both pre-resolved
    /// by the caller — `ClaudeHistoryStore.watchSubagents`, from the
    /// session's own native `SessionFileRef.path`). Picks the deepest
    /// currently-existing level and opens its `DispatchSourceFileSystemObject`
    /// BEFORE returning — watch-then-list ordering is the caller's
    /// responsibility to preserve (list only AFTER this returns).
    func watch(sessionDir: URL, subagentsDir: URL) -> SubagentWatchHandle {
        let handle = SubagentWatchHandle()
        let (stage, target) = Self.currentTarget(sessionDir: sessionDir, subagentsDir: subagentsDir)
        watches[handle] = Watch(sessionDir: sessionDir, subagentsDir: subagentsDir, stage: stage, target: target)
        openSource(handle, target: target)
        return handle
    }

    /// Await the handle's next signal. Same order-of-checks discipline as
    /// `SessionFileWatcher.nextChange`: unknown/unwatched → immediate
    /// `.stopped`; a latched `dirty` signal → immediate (cleared); otherwise
    /// park a continuation, guarded by `withTaskCancellationHandler` with a
    /// pre-registration `Task.isCancelled` check.
    func nextChange(_ handle: SubagentWatchHandle) async throws -> SubagentWatchSignal {
        guard let watch = watches[handle], !watch.isUnwatched else { return .stopped }
        if let latched = watch.dirty {
            watches[handle]?.dirty = nil
            return latched
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SubagentWatchSignal, Error>) in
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

    /// End one watch (idempotent). Cancels the currently-open DispatchSource,
    /// resolves any pending `nextChange` with `.stopped`, and latches every
    /// later call on this handle to answer `.stopped` too.
    func unwatch(_ handle: SubagentWatchHandle) async {
        guard let watch = watches[handle], !watch.isUnwatched else { return }
        watches[handle] = nil
        watch.source?.cancel()
        watch.pending?.resume(returning: .stopped)
    }

    // MARK: - Private

    /// The deepest level that currently exists, deepest-first:
    /// `subagents/` → `<sessionId>/` → `<projectDir>` (the topmost anchor,
    /// watched while awaiting `<sessionId>/`'s own appearance).
    private static func currentTarget(sessionDir: URL, subagentsDir: URL) -> (stage: Stage, target: URL) {
        if FileManager.default.fileExists(atPath: subagentsDir.path) {
            return (.watchingEntries, subagentsDir)
        } else if FileManager.default.fileExists(atPath: sessionDir.path) {
            return (.awaitingSubagentsDir, sessionDir)
        } else {
            return (.awaitingSessionDir, sessionDir.deletingLastPathComponent())
        }
    }

    private func openSource(_ handle: SubagentWatchHandle, target: URL) {
        let descriptor = open(target.path, O_EVTONLY)
        guard descriptor >= 0 else {
            // The target vanished between the existence check and the open
            // (a tight race) — surface as vanished immediately rather than
            // silently watching nothing.
            deliver(handle, .vanished)
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .delete, .rename], queue: queue
        )
        watches[handle]?.source = source
        source.setEventHandler { [weak self] in
            Task { await self?.scheduleFire(handle) }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
    }

    /// The event handler's actor-isolated half: bump the handle's debounce
    /// generation and schedule a delayed fire that only takes effect if it
    /// is still the latest by the time it runs.
    private func scheduleFire(_ handle: SubagentWatchHandle) {
        guard watches[handle] != nil else { return }
        watches[handle]!.generation += 1
        let mine = watches[handle]!.generation
        let interval = debounceInterval
        Task {
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            self.fireIfCurrent(handle, generation: mine)
        }
    }

    /// The debounced fire: re-check whether the CURRENTLY watched target
    /// still exists (→ `.vanished`, terminal, if not); otherwise re-run
    /// `currentTarget` (which may escalate to a deeper level that just
    /// appeared), swap the DispatchSource if the target changed, and
    /// deliver `.entriesChanged` either way.
    private func fireIfCurrent(_ handle: SubagentWatchHandle, generation: Int) {
        guard let watch = watches[handle], watch.generation == generation, !watch.isUnwatched else { return }
        guard FileManager.default.fileExists(atPath: watch.target.path) else {
            deliver(handle, .vanished)
            return
        }
        let (newStage, newTarget) = Self.currentTarget(sessionDir: watch.sessionDir, subagentsDir: watch.subagentsDir)
        if newTarget != watch.target {
            watch.source?.cancel()
            watches[handle]?.stage = newStage
            watches[handle]?.target = newTarget
            watches[handle]?.source = nil
            openSource(handle, target: newTarget)
        }
        deliver(handle, .entriesChanged)
    }

    private func deliver(_ handle: SubagentWatchHandle, _ signal: SubagentWatchSignal) {
        guard var watch = watches[handle], !watch.isUnwatched else { return }
        if let continuation = watch.pending {
            watch.pending = nil
            watches[handle] = watch
            continuation.resume(returning: signal)
        } else {
            watch.dirty = signal
            watches[handle] = watch
        }
    }

    /// The cancellation handler's half: resume a pending waiter with
    /// `.stopped` (a no-op if none is pending).
    private func resumePendingAsStopped(_ handle: SubagentWatchHandle) {
        guard let continuation = watches[handle]?.pending else { return }
        watches[handle]?.pending = nil
        continuation.resume(returning: .stopped)
    }
}
