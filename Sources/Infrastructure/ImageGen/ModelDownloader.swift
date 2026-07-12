import Foundation
import Contract

// MARK: - ModelDownloader — the preset downloader
//
// Fetches a `ModelDownloadPreset`'s components sequentially into
// `~/.gazzo/models/.staging/<dir>/` and renames the whole directory into
// `~/.gazzo/models/<dir>/` only after EVERY component landed — a partial
// download must never surface as an incomplete model directory
// (`ImageModelCatalog` lists directories and fails them only at load time,
// so a torn install would be user-visible noise). `.staging` is dot-hidden;
// the catalog's `skipsHiddenFiles` scan never lists it.
//
// Leaf: no kernel, no orchestration — the divert loop in Circuit owns the
// cadence via `nextEvent` (the `SDEngine.nextEvent`/`GenEventQueue` shape).
// Only the `DownloadHandle` id and value-typed `ModelDownloadEvent`s leave
// the actor; the `URLSession`s and their download tasks never do.
actor ModelDownloader {
    private let modelsRoot: URL

    private struct Run {
        let queue: DownloadEventQueue
        let controller: DownloadCancelController
        let worker: Task<Void, Never>
    }

    private var runs: [DownloadHandle: Run] = [:]

    init(modelsRoot: URL) {
        self.modelsRoot = modelsRoot
    }

    // MARK: - Port surface

    /// Prechecks (existing install, stale staging residue, disk headroom),
    /// then spawns the sequential download worker and returns its handle —
    /// every later signal arrives via `nextEvent`.
    func start(_ preset: ModelDownloadPreset) async throws -> DownloadHandle {
        let finalDirectory = modelsRoot.appendingPathComponent(preset.directoryName, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: finalDirectory.path) else {
            throw ModelAlreadyInstalledError(directory: preset.directoryName)
        }
        // The models root may not exist yet (no model ever installed) — this
        // side owns `~/.gazzo`, so it creates what it writes under.
        try FileManager.default.createDirectory(at: modelsRoot, withIntermediateDirectories: true)
        // A residue from an earlier crashed/failed attempt: resume is out of
        // scope — every attempt starts clean.
        let stagingDirectory = modelsRoot
            .appendingPathComponent(".staging", isDirectory: true)
            .appendingPathComponent(preset.directoryName, isDirectory: true)
        try? FileManager.default.removeItem(at: stagingDirectory)
        // Disk headroom BEFORE any network I/O: estimated total × 1.1 (the
        // staging copy is moved, not duplicated, so 10% slack covers estimate
        // drift, not a second copy).
        let requiredBytes = Int64(Double(preset.estimatedTotalBytes) * 1.1)
        if let availableBytes = try? modelsRoot
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage,
            availableBytes < requiredBytes {
            throw ModelDownloadDiskFullError(requiredBytes: requiredBytes, availableBytes: availableBytes)
        }
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)

        let handle = DownloadHandle()
        let queue = DownloadEventQueue()
        let controller = DownloadCancelController()
        let worker = Task.detached {
            await Self.runDownload(
                preset: preset,
                stagingDirectory: stagingDirectory,
                finalDirectory: finalDirectory,
                queue: queue,
                controller: controller
            )
        }
        runs[handle] = Run(queue: queue, controller: controller, worker: worker)
        return handle
    }

    /// One sequential read off the run's event queue. A terminal chunk
    /// releases the run (the `SDEngine.nextEvent` discipline) — the loop
    /// stops there, so a correct loop never sees the unknown-handle throw.
    func nextEvent(_ handle: DownloadHandle) async throws -> ModelDownloadEvent {
        guard let run = runs[handle] else {
            throw ModelDownloadHandleUnknownError(handle: handle)
        }
        let event = await run.queue.next()
        switch event {
        case .completed, .failed, .cancelled:
            runs[handle] = nil
        case .progress, .componentDone:
            break
        }
        return event
    }

    /// Idempotent cancel: flips the controller's flag (checked between
    /// components) and aborts the in-flight transfer; the worker's own catch
    /// deletes the staging directory and pushes the terminal `.cancelled`
    /// through the run's queue.
    func cancel(_ handle: DownloadHandle) async {
        guard let run = runs[handle] else { return }
        run.controller.cancel()
    }

    // MARK: - The worker (off-actor: only the queue/controller/FS are touched)

    private static func runDownload(
        preset: ModelDownloadPreset,
        stagingDirectory: URL,
        finalDirectory: URL,
        queue: DownloadEventQueue,
        controller: DownloadCancelController
    ) async {
        do {
            for (index, component) in preset.components.enumerated() {
                if controller.isCancelled { throw CancellationError() }
                let gate = DownloadProgressGate()
                try await downloadComponent(
                    from: component.url,
                    to: stagingDirectory.appendingPathComponent(component.saveName),
                    controller: controller
                ) { receivedBytes, totalBytes in
                    // Throttled Infrastructure-side (≥1% growth or ≥300 ms)
                    // so the buffer is never mutated per network callback.
                    guard gate.shouldEmit(
                        receivedBytes: receivedBytes,
                        totalBytes: totalBytes > 0 ? totalBytes : component.estimatedBytes
                    ) else { return }
                    queue.push(.progress(ModelDownloadProgress(
                        componentIndex: index,
                        receivedBytes: receivedBytes,
                        totalBytes: totalBytes > 0 ? totalBytes : nil
                    )))
                }
                queue.push(.componentDone(componentIndex: index))
            }
            if controller.isCancelled { throw CancellationError() }
            // Every component landed — one rename exposes the finished
            // directory to the catalog atomically.
            try FileManager.default.moveItem(at: stagingDirectory, to: finalDirectory)
            queue.push(.completed)
        } catch {
            // Any exit but the rename above: no partial state survives.
            try? FileManager.default.removeItem(at: stagingDirectory)
            if controller.isCancelled || error is CancellationError || isURLCancellation(error) {
                queue.push(.cancelled)
            } else {
                queue.push(.failed(reason: error.localizedDescription))
            }
        }
    }

    /// One component transfer: a delegate-based `URLSessionDownloadTask`
    /// (progress needs `didWriteData` — the async `download(for:)`
    /// convenience has no progress surface), the finished temp file moved to
    /// its staging destination inside `didFinishDownloadingTo` (the temp
    /// file is deleted the moment that callback returns). The session is
    /// registered on the controller so `cancel` can abort it mid-transfer.
    private static func downloadComponent(
        from url: URL,
        to destination: URL,
        controller: DownloadCancelController,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let delegate = ComponentDownloadDelegate(
                destination: destination, onProgress: onProgress, continuation: continuation
            )
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            session.downloadTask(with: url).resume()
            // Registration AFTER the task started: a cancel that raced in
            // just before refuses the registration, and the invalidate here
            // resolves the continuation through the delegate's own
            // cancellation callback — resumed exactly once, always by the
            // delegate.
            if !controller.register(session) {
                session.invalidateAndCancel()
            }
        }
    }

    private static func isURLCancellation(_ error: any Error) -> Bool {
        (error as? URLError)?.code == .cancelled
            || ((error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled)
    }
}

// MARK: - Per-run event queue

/// The rendezvous between the download worker (producer: progress and
/// component completions, then exactly one terminal chunk) and the divert
/// loop's `nextEvent` reads (consumer, strictly sequential) — `GenEventQueue`
/// with `ModelDownloadEvent` chunks. `@unchecked Sendable`: every field is
/// guarded by `lock`.
final class DownloadEventQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var buffered: [ModelDownloadEvent] = []
    private var waiter: CheckedContinuation<ModelDownloadEvent, Never>?

    func push(_ event: ModelDownloadEvent) {
        lock.lock()
        if let waiter {
            self.waiter = nil
            lock.unlock()
            waiter.resume(returning: event)
        } else {
            buffered.append(event)
            lock.unlock()
        }
    }

    func next() async -> ModelDownloadEvent {
        await withCheckedContinuation { continuation in
            lock.lock()
            if buffered.isEmpty {
                waiter = continuation
                lock.unlock()
            } else {
                let event = buffered.removeFirst()
                lock.unlock()
                continuation.resume(returning: event)
            }
        }
    }
}

// MARK: - Cancellation controller

/// The bridge between the actor's `cancel` and the worker: a latched flag
/// (checked between components) plus the currently transferring session so
/// an in-flight component aborts immediately rather than at its own end.
/// `@unchecked Sendable`: every field is guarded by `lock`.
final class DownloadCancelController: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var currentSession: URLSession?

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// Register the component transfer now in flight. `false` when the run
    /// was already cancelled — the caller then invalidates the session it
    /// just started, and the cancellation error flows out through the
    /// delegate.
    func register(_ session: URLSession) -> Bool {
        lock.lock()
        if cancelled {
            lock.unlock()
            return false
        }
        currentSession = session
        lock.unlock()
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let session = currentSession
        currentSession = nil
        lock.unlock()
        session?.invalidateAndCancel()
    }
}

// MARK: - Progress throttle

/// Emit gate for one component's `didWriteData` stream: pass when the byte
/// growth since the last emit reaches 1% of the (known or estimated) total,
/// or 300 ms elapsed — whichever first. Callbacks arrive serially on the
/// session's delegate queue, but the lock keeps the gate honest regardless.
/// `@unchecked Sendable`: every field is guarded by `lock`.
private final class DownloadProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEmittedBytes: Int64 = -1
    private var lastEmittedAt: TimeInterval = 0

    func shouldEmit(receivedBytes: Int64, totalBytes: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date().timeIntervalSinceReferenceDate
        // Always emit the first callback — the row leaves 0 immediately.
        if lastEmittedBytes < 0 {
            lastEmittedBytes = receivedBytes
            lastEmittedAt = now
            return true
        }
        let byteThreshold = max(totalBytes / 100, 1)
        guard receivedBytes - lastEmittedBytes >= byteThreshold || now - lastEmittedAt >= 0.3 else {
            return false
        }
        lastEmittedBytes = receivedBytes
        lastEmittedAt = now
        return true
    }
}

// MARK: - Per-component download delegate

/// One component transfer's `URLSessionDownloadDelegate`: relays byte
/// progress, moves the finished temp file to its staging destination inside
/// `didFinishDownloadingTo` (mandatory — the temp file dies with the
/// callback), validates the HTTP status (a Hugging Face 404 downloads a tiny
/// error page "successfully"), and resumes the continuation exactly once
/// from `didCompleteWithError` (with `didBecomeInvalidWithError` as the
/// invalidation backstop). `@unchecked Sendable`: URLSession serializes its
/// delegate callbacks; `resumeOnce` guards the one cross-callback hand-off.
private final class ComponentDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Int64, Int64) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?
    private var deliveryError: (any Error)?

    init(
        destination: URL,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void,
        continuation: CheckedContinuation<Void, any Error>
    ) {
        self.destination = destination
        self.onProgress = onProgress
        self.continuation = continuation
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            deliveryError = ModelDownloadHTTPStatusError(
                url: downloadTask.originalRequest?.url, statusCode: http.statusCode
            )
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            deliveryError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        resumeOnce(with: error ?? deliveryError)
        session.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: (any Error)?) {
        // Backstop for an invalidation that never delivered a task
        // completion (e.g. `invalidateAndCancel` racing the task start) — a
        // parked continuation must never be stranded.
        resumeOnce(with: error ?? URLError(.cancelled))
    }

    private func resumeOnce(with error: (any Error)?) {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return
        }
        self.continuation = nil
        lock.unlock()
        if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume(returning: ())
        }
    }
}

/// A component URL that answered with a non-2xx status — without this check
/// the error page's bytes would be installed as model weights. Internal to
/// the downloader: it only ever travels as a `.failed(reason:)` string.
private struct ModelDownloadHTTPStatusError: LocalizedError {
    let url: URL?
    let statusCode: Int

    var errorDescription: String? {
        "Download failed with HTTP \(statusCode)\(url.map { ": \($0.absoluteString)" } ?? "")"
    }
}
