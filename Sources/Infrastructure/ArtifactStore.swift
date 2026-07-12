import Foundation
import Contract
#if canImport(Darwin)
import Darwin
#endif

/// The Artifact browser's I/O device — enumerates and deletes
/// `~/.gazzo/images/<id>.png` + `<id>.json` pairs `SDEngine` writes, plus a
/// single-level kqueue watch over the whole directory.
///
/// **Deliberately NOT `SubagentDirectoryWatcher`'s staged 3-level escalation**:
/// there is only ONE directory to watch here (`~/.gazzo/images` itself, not a
/// path built from a per-session id), so this actor creates it up front (the
/// `Infrastructure.ImageGenQueue.watchRequests` precedent — "this side owns
/// `~/.gazzo`, so it creates what it watches") and arms directly, no staging
/// state machine needed.
///
/// **No `.vanished` signal (a deliberate v1 simplification)**:
/// `SubagentDirectoryWatcher`/`SessionFileWatcher`
/// treat their watched path disappearing as terminal because there is a
/// specific *session* the watch is scoped to — re-arming would need a brand
/// new resolve. Here the watched path is the fixed `~/.gazzo/images`; if a
/// user manually deletes the whole directory while the pane is open, the next
/// `.changed`-triggered scan simply finds nothing (`scan()`'s "missing
/// directory → `[]`, never a throw" rule) and the catalog empties out — an
/// acceptable v1 outcome for a case `SDEngine` itself would just recreate on
/// the next generation. A future watch could re-arm on top-level directory
/// recreation the way `SubagentDirectoryWatcher` steps UP a level; out of
/// scope here.
actor ArtifactStore {
    private let imagesDirectory: URL
    private let watchDebounce: TimeInterval

    init(root: URL, watchDebounce: TimeInterval = 0.2) {
        imagesDirectory = root.appendingPathComponent("images", isDirectory: true)
        self.watchDebounce = watchDebounce
    }

    // MARK: - scan / delete

    /// Enumerate `<id>.png` files (temp+rename staging files — `.tmp-*` —
    /// filtered out) paired with their sidecar's raw bytes and the PNG's own
    /// modification date. A missing images directory (no generation has ever
    /// completed) yields `[]`, never a throw.
    func scan() async throws -> [ArtifactFileEntry] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: imagesDirectory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        return entries
            .filter { $0.pathExtension == "png" && !$0.lastPathComponent.hasPrefix(".tmp-") }
            .map { pngURL -> ArtifactFileEntry in
                let id = pngURL.deletingPathExtension().lastPathComponent
                let metaURL = imagesDirectory.appendingPathComponent("\(id).json")
                let modified = (try? pngURL.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? Date()
                return ArtifactFileEntry(
                    id: id,
                    imagePath: pngURL.path,
                    metaData: try? Data(contentsOf: metaURL),
                    fileCreatedAt: modified
                )
            }
    }

    /// Delete `<id>.png` + `<id>.json` (sidecar removal best-effort — a
    /// metadata-less entry has none). A missing PNG is a no-op, not a throw.
    func delete(_ id: ArtifactID) async throws {
        try? FileManager.default.removeItem(at: imagesDirectory.appendingPathComponent("\(id).png"))
        try? FileManager.default.removeItem(at: imagesDirectory.appendingPathComponent("\(id).json"))
    }

    /// Copy `<id>.png` to `payload.destination`. Overwrite is `removeItem`
    /// then `copyItem` — deliberately NOT `replaceItemAt(_:withItemAt:)`,
    /// whose `withItemAt:` argument is MOVED to perform the replace; passing
    /// the gallery's own original there would delete it out from under the
    /// catalog. Throws if the source PNG has gone missing (e.g. deleted by a
    /// concurrent gesture moments earlier) — `removeItem`/`copyItem` surface
    /// that as a thrown `CocoaError`, never silently.
    func export(_ payload: ExportArtifactPayload) async throws {
        let source = imagesDirectory.appendingPathComponent("\(payload.id).png")
        if FileManager.default.fileExists(atPath: payload.destination.path) {
            try FileManager.default.removeItem(at: payload.destination)
        }
        try FileManager.default.copyItem(at: source, to: payload.destination)
    }

    // MARK: - Watch (single-level kqueue on the images directory)

    private struct Watch {
        var source: (any DispatchSourceFileSystemObject)?
        var pending: CheckedContinuation<ArtifactWatchSignal, Error>?
        var dirty = false
        var isUnwatched = false
        /// Debounce generation (the `SubagentDirectoryWatcher`/`ImageGenQueueStore`
        /// idiom): each event bumps it; a delayed fire only takes effect if it
        /// is still the latest, coalescing a burst of writes (PNG + sidecar,
        /// each its own temp+rename) into one dirty-latch/resume.
        var generation = 0
    }

    private var watches: [ArtifactWatchHandle: Watch] = [:]
    private let watchQueue = DispatchQueue(label: "com.gazzo.artifact.watcher")

    /// Arm the kqueue on `~/.gazzo/images` (created if absent) BEFORE
    /// returning, so a caller that scans immediately after this returns
    /// cannot miss a write that landed in between.
    func watch() async throws -> ArtifactWatchHandle {
        try FileManager.default.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)
        let handle = ArtifactWatchHandle()
        watches[handle] = Watch()
        openSource(handle)
        return handle
    }

    /// Await the next signal. Order of checks (the `SubagentDirectoryWatcher`
    /// discipline): unknown/unwatched → immediate `.stopped`; a latched dirty
    /// signal → immediate `.changed` (cleared); otherwise park, guarded by
    /// `withTaskCancellationHandler`.
    func nextChange(_ handle: ArtifactWatchHandle) async throws -> ArtifactWatchSignal {
        guard let watch = watches[handle], !watch.isUnwatched else { return .stopped }
        if watch.dirty {
            watches[handle]?.dirty = false
            return .changed
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ArtifactWatchSignal, Error>) in
                guard let current = watches[handle], !current.isUnwatched, !Task.isCancelled else {
                    continuation.resume(returning: .stopped)
                    return
                }
                watches[handle]?.pending = continuation
            }
        } onCancel: {
            Task { await self.resumePending(handle, with: .stopped) }
        }
    }

    /// End one watch (idempotent). Cancels the DispatchSource, resolves any
    /// pending `nextChange` with `.stopped`, and latches every later call on
    /// this handle to answer `.stopped` too.
    func unwatch(_ handle: ArtifactWatchHandle) async {
        guard let watch = watches[handle], !watch.isUnwatched else { return }
        watches[handle] = nil
        watch.source?.cancel()
        watch.pending?.resume(returning: .stopped)
    }

    private func openSource(_ handle: ArtifactWatchHandle) {
        let descriptor = open(imagesDirectory.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .delete, .rename], queue: watchQueue
        )
        watches[handle]?.source = source
        source.setEventHandler { [weak self] in
            Task { await self?.scheduleFire(handle) }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
    }

    private func scheduleFire(_ handle: ArtifactWatchHandle) {
        guard watches[handle] != nil else { return }
        watches[handle]!.generation += 1
        let mine = watches[handle]!.generation
        let interval = watchDebounce
        Task {
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            self.fireIfCurrent(handle, generation: mine)
        }
    }

    private func fireIfCurrent(_ handle: ArtifactWatchHandle, generation: Int) {
        guard let watch = watches[handle], watch.generation == generation, !watch.isUnwatched else { return }
        if watch.pending != nil {
            resumePending(handle, with: .changed)
        } else {
            watches[handle]?.dirty = true
        }
    }

    private func resumePending(_ handle: ArtifactWatchHandle, with signal: ArtifactWatchSignal) {
        guard let continuation = watches[handle]?.pending else { return }
        watches[handle]?.pending = nil
        continuation.resume(returning: signal)
    }
}
