import Foundation
import Contract

/// The shared permissions queue: `<root>/permissions/requests/<id>.json` and
/// `<root>/permissions/responses/<id>.json`, where `<root>` is the `~/.gazzo`
/// directory the composition root (or the `GazzoMCP` bootstrap) resolves and
/// injects — tests inject a temp directory.
///
/// One actor serves both processes' surfaces:
/// - **app side** (`PermissionsStoring`, over the kernel bus):
///   `listRequests` / `respond` / `sweep` — the dialog's read and answer path;
/// - **MCP side** (`PermissionsRequesting`, process-local — `GazzoMCP` has no
///   kernel): `submit` / `awaitResponse` / `withdraw` — the tool call's write
///   and wait path.
///
/// **Atomicity — temp+rename, no flock.** Every file here is *write-once with
/// a unique basename* (the request id): the server writes `requests/<id>`,
/// the app writes `responses/<id>`, and each side only ever deletes.
/// `Data.write(options: .atomic)` (write-temp-then-rename — rename(2) is
/// atomic on the same volume) guarantees a reader never observes a torn file;
/// with no read-modify-write anywhere there is nothing left for an flock to
/// serialize (the sessions store needs one because two processes rewrite the
/// *same* file — this queue never does). Deletes race benignly: `removeItem`
/// on an already-gone file is swallowed.
///
/// **Cleanup ownership.** The app deletes a request when it answers it; the
/// server deletes a response when it consumes it, and withdraws its own
/// request when it gives up (timeout). `sweep` (app side, every ingest) is
/// the backstop for crashed counterparts: files older than `staleAfter` —
/// beyond the server's await window, so no live call can still be waiting on
/// them — are removed from both directories.
///
/// `internal` — the module's surface is the two ports + the factories in
/// `Infrastructure.swift`.
actor PermissionsQueueStore {
    /// How old a queue file must be before `sweep` removes it. Comfortably
    /// beyond `awaitResponse`'s production timeout (5 min — see
    /// `GazzoMCP`), so a swept request/response can never belong to a tool
    /// call that is still waiting.
    static let staleAfter: TimeInterval = 600

    /// The deny message `respond(approved: false)` persists — the one place
    /// the wording lives.
    static let userDeniedMessage = "User denied permission in gazzo."

    private let requestsDirectory: URL
    private let responsesDirectory: URL

    init(root: URL) {
        let permissions = root.appendingPathComponent("permissions", isDirectory: true)
        requestsDirectory = permissions.appendingPathComponent("requests", isDirectory: true)
        responsesDirectory = permissions.appendingPathComponent("responses", isDirectory: true)
    }

    // MARK: - App side (PermissionsStoring)

    /// Decode every `requests/*.json`, oldest first. Defensive: unreadable /
    /// undecodable files are skipped (a torn or foreign file must not hide
    /// the queue), never thrown.
    func listRequests() async throws -> [PermissionRequest] {
        try ensureDirectories()
        let decoder = Self.makeDecoder()
        let files = (try? FileManager.default.contentsOfDirectory(
            at: requestsDirectory, includingPropertiesForKeys: nil
        )) ?? []
        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { file -> PermissionRequest? in
                guard let data = try? Data(contentsOf: file) else { return nil }
                return try? decoder.decode(PermissionRequest.self, from: data)
            }
            .sorted {
                ($0.requestedAt, $0.id) < ($1.requestedAt, $1.id)
            }
    }

    /// Write `responses/<id>.json` (atomic), then drop `requests/<id>.json`
    /// (best effort — the response is the answer; a lingering request is only
    /// a duplicate dialog candidate until the next ingest/sweep).
    func respond(_ payload: RespondPermissionPayload) async throws {
        try ensureDirectories()
        let response = PermissionResponse(
            behavior: payload.approved ? .allow : .deny,
            message: payload.approved ? nil : Self.userDeniedMessage
        )
        let data = try Self.makeEncoder().encode(response)
        try data.write(to: responsesDirectory.appendingPathComponent("\(payload.id).json"), options: .atomic)
        try? FileManager.default.removeItem(
            at: requestsDirectory.appendingPathComponent("\(payload.id).json")
        )
    }

    /// Remove queue files older than `staleAfter` from both directories —
    /// leftovers of a crashed counterpart (a server that died awaiting, an
    /// app that answered after the server gave up).
    func sweep() async throws {
        try ensureDirectories()
        let cutoff = Date(timeIntervalSinceNow: -Self.staleAfter)
        for directory in [requestsDirectory, responsesDirectory] {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
            )) ?? []
            for file in files {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate
                guard let modified, modified < cutoff else { continue }
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    // MARK: - MCP side (PermissionsRequesting)

    /// Persist one request (atomic) — the app's FS watcher sees the directory
    /// mutate and ingests it into the dialog queue.
    func submit(_ request: PermissionRequest) async throws {
        try ensureDirectories()
        let data = try Self.makeEncoder().encode(request)
        try data.write(to: requestsDirectory.appendingPathComponent("\(request.id).json"), options: .atomic)
    }

    /// Poll for `responses/<id>.json` until it appears or `timeout` elapses.
    /// The response file is *consumed* (deleted) on first read — decodable or
    /// not — so a malformed answer cannot be re-read into a different verdict.
    /// Polling over a second DispatchSource watcher: the server has one
    /// in-flight wait per tool call and a bounded lifetime, so a
    /// 10-per-second stat is simpler and plenty.
    func awaitResponse(
        id: String,
        timeout: TimeInterval,
        pollInterval: TimeInterval
    ) async -> PermissionResponseOutcome {
        let file = responsesDirectory.appendingPathComponent("\(id).json")
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: file.path) {
                let data = try? Data(contentsOf: file)
                try? FileManager.default.removeItem(at: file)
                guard let data,
                      let response = try? Self.makeDecoder().decode(PermissionResponse.self, from: data)
                else { return .malformed }
                return .responded(response)
            }
            do {
                try await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
            } catch {
                // Cancellation (client hung up mid-wait): treat as a timeout —
                // the caller's deny result goes nowhere, but the request must
                // still be withdrawn.
                return .timedOut
            }
        }
        return .timedOut
    }

    /// Remove `requests/<id>.json` — the server giving up on its own request
    /// (timeout) so the app's dialog drops it instead of prompting for a
    /// verdict nobody is waiting on. Idempotent.
    func withdraw(id: String) async {
        try? FileManager.default.removeItem(
            at: requestsDirectory.appendingPathComponent("\(id).json")
        )
    }

    // MARK: - Shared plumbing

    private func ensureDirectories() throws {
        try FileManager.default.createDirectory(at: requestsDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: responsesDirectory, withIntermediateDirectories: true)
    }

    /// Same on-disk date convention as the sessions store (`.iso8601`) — every
    /// writer/reader of the queue, in either process, agrees on the format.
    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
