import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// The async cross-process lock around the image-generation engine —
/// `~/.gazzo/imagegen/engine.lock`, held by one `GazzoMCP` process from lazy
/// model load through generation end so N per-session servers' Metal-heavy
/// sections never overlap.
///
/// Why not `FileLock`: its `withExclusiveLock` takes a *synchronous* closure
/// and parks a cooperative-pool thread on the blocking `flock(LOCK_EX)` —
/// unusable around a minutes-long `async` load+generate section. This actor
/// polls `LOCK_EX | LOCK_NB` instead (a sleep between attempts, never a
/// blocked thread), checks `Task.checkCancellation()` between retries, and
/// answers a deadline miss as data (`false`) so the caller's tool timeout —
/// which covers lock wait — stays the one arbiter.
///
/// In-process serialization is built in: an flock belongs to the *open file
/// description*, so a second acquire through this same actor's descriptor
/// would spuriously succeed — the `heldInProcess` gate keeps local callers in
/// the same wait loop as remote processes (the `FileLock` `Mutex` rationale,
/// actor-shaped).
///
/// `internal` — the module's surface is the `ImageGenEngineLocking` port +
/// `makeImageGenEngineLock` in `Infrastructure.swift`.
actor ImageGenEngineLock {
    private let path: URL
    private let pollInterval: TimeInterval
    /// Lazily opened on first acquire (O_CREAT — this side owns `~/.gazzo`);
    /// stays open for the actor's lifetime. -1 = not yet opened, -2 = open
    /// failed (degraded: acquire succeeds unlocked, matching `FileLock`'s
    /// best-effort degradation).
    private var descriptor: Int32 = -1
    private var heldInProcess = false

    init(path: URL, pollInterval: TimeInterval) {
        self.path = path
        self.pollInterval = pollInterval
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }

    /// See `ImageGenEngineLocking.acquire(until:)`.
    func acquire(until deadline: Date) async throws -> Bool {
        openIfNeeded()
        while true {
            try Task.checkCancellation()
            if !heldInProcess, tryAcquireOnce() {
                heldInProcess = true
                return true
            }
            guard Date() < deadline else { return false }
            try await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
    }

    /// See `ImageGenEngineLocking.release()`.
    func release() {
        guard heldInProcess else { return }
        heldInProcess = false
        if descriptor >= 0 {
            flock(descriptor, LOCK_UN)
        }
    }

    /// One non-blocking attempt. EINTR retries immediately (a signal must
    /// not count as contention); EWOULDBLOCK is the contended case; any
    /// other failure — including a descriptor that never opened — degrades
    /// to "acquired, unlocked" rather than wedging generation forever (the
    /// `FileLock` degradation policy; the open failure was already reported).
    private func tryAcquireOnce() -> Bool {
        guard descriptor >= 0 else { return true }
        while true {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return true }
            switch errno {
            case EINTR: continue
            case EWOULDBLOCK: return false
            default: return true
            }
        }
    }

    private func openIfNeeded() {
        guard descriptor == -1 else { return }
        // O_CLOEXEC: a spawned child must not inherit the lock fd.
        try? FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        descriptor = open(path.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        if descriptor < 0 {
            descriptor = -2
            FileHandle.standardError.write(Data(
                "gazzo: failed to open engine lock \(path.path) (errno \(errno)); proceeding without cross-process locking\n"
                    .utf8
            ))
        }
    }
}
