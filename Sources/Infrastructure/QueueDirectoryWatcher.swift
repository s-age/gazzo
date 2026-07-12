import Foundation
import os
import Synchronization
#if canImport(Darwin)
import Darwin
#endif

/// Watches one file-queue request directory (`<root>/permissions/requests`,
/// `<root>/choices/requests`) for writes from the **other** process (the
/// `GazzoMCP` server submitting an `ask_permission`/`ask_choice` request) and
/// fires a debounced callback so the app can re-ingest that queue. Pure
/// mechanism — it knows nothing about permissions or choices; it just reports
/// "the requests directory changed". One instance per queue — App holds both.
///
/// An atomic save (temp + rename) mutates the *enclosing directory*, so one
/// `.write`-masked monitor on the requests directory catches every submit —
/// and every delete (an answered or withdrawn request), which is equally an
/// ingest trigger (the pending set shrank). No write-ledger self-echo filter:
/// the app's own mutations of a requests directory are only `respond`/`sweep`
/// deletes, and the re-ingest they trigger is an idempotent replace of the
/// queue's buffer slot — a harmless no-op render.
///
/// The non-`Sendable` DispatchSource lives behind a `Mutex`, which is what
/// keeps the watcher `Sendable` without `@unchecked`.
final class QueueDirectoryWatcher: Sendable {
    private static let logger = Logger(subsystem: "com.gazzo.app", category: "queue-watcher")

    private let requestsDirectory: URL
    private let queue = DispatchQueue(label: "com.gazzo.queue.watcher")
    private let sources: Mutex<[any DispatchSourceFileSystemObject]> = Mutex([])
    /// Monotonic event generation used to debounce: each event bumps it and
    /// schedules a delayed fire that runs only if it is still the latest. A
    /// plain `Int` (vs a stored `DispatchWorkItem`) keeps the box
    /// `Sendable`-clean.
    private let generation: Mutex<Int> = Mutex(0)
    private let debounceInterval: TimeInterval

    /// `requestsDirectory` is the concrete `…/requests` directory to monitor
    /// — the factories in `Infrastructure.swift` derive it from the shared
    /// root, so this class stays queue-agnostic.
    init(requestsDirectory: URL, debounceInterval: TimeInterval = 0.2) {
        self.requestsDirectory = requestsDirectory
        self.debounceInterval = debounceInterval
    }

    /// Begins watching. `onChange` runs on a private queue, debounced, after
    /// the requests directory changes. Calling again replaces the monitor
    /// (cancelling the previous one).
    func start(onChange: @escaping @Sendable () -> Void) {
        // The directory may not exist until the first submit — create it so
        // the monitor can open (the store creates it on demand too, but the
        // watcher may start first).
        do {
            try FileManager.default.createDirectory(
                at: requestsDirectory, withIntermediateDirectories: true
            )
        } catch {
            Self.logger.error(
                """
                queue watcher: could not create \(self.requestsDirectory.path, privacy: .public); \
                live prompts for this queue are disabled (\(error, privacy: .public))
                """
            )
        }
        sources.withLock { existing in
            existing.forEach { $0.cancel() }
            existing = [makeSource(onChange: onChange)].compactMap { $0 }
        }
    }

    func stop() {
        sources.withLock { existing in
            existing.forEach { $0.cancel() }
            existing = []
        }
        generation.withLock { $0 += 1 }
    }

    private func makeSource(
        onChange: @escaping @Sendable () -> Void
    ) -> (any DispatchSourceFileSystemObject)? {
        let descriptor = open(requestsDirectory.path, O_EVTONLY)
        guard descriptor >= 0 else {
            // No VFS monitor → a spawned child's request never raises its
            // prompt. Say so rather than look like "claude hangs".
            Self.logger.error(
                "queue watcher: could not open \(self.requestsDirectory.path, privacy: .public) for monitoring (errno \(errno)); this queue's prompts will not appear"
            )
            return nil
        }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete],
            queue: queue
        )
        source.setEventHandler { [weak self] in self?.scheduleFire(onChange) }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    private func scheduleFire(_ onChange: @escaping @Sendable () -> Void) {
        let mine = generation.withLock { current -> Int in
            current += 1
            return current
        }
        queue.asyncAfter(deadline: .now() + debounceInterval) { [weak self] in
            guard let self, self.generation.withLock({ $0 == mine }) else { return }
            onChange()
        }
    }
}
