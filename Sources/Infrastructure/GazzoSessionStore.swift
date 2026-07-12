import Foundation
import Contract

/// The gazzo-managed session store: one JSON file per session under
/// `<root>/sessions/<id>.json`, where `<root>` is the `~/.gazzo` directory the
/// composition root resolves and injects (tests inject a temp directory).
///
/// Access is flock-guarded (`FileLock` on a sentinel file under the root) from
/// day one: the `GazzoMCP` executable shares this on-disk store from a
/// separate process. Writes must reload-inside-lock before mutating; the
/// catalog read below takes the same lock so it never observes a
/// half-written file.
///
/// `internal` — the module's surface is the `SessionStoring` port (Contract) +
/// the `makeSessionStore(root:)` factory (see `Infrastructure.swift`).
actor GazzoSessionStore {
    /// `<root>/sessions` — created on demand by the first operation.
    private let sessionsDirectory: URL
    /// Cross-process advisory lock, sentinel `.gazzo.lock` under the store root.
    private let lock: FileLock

    init(root: URL) {
        sessionsDirectory = root.appendingPathComponent("sessions", isDirectory: true)
        lock = FileLock(path: root.appendingPathComponent(".gazzo.lock"))
    }

    /// List every managed session's metadata. Defensive against drift: files
    /// that fail to read or decode are skipped, never thrown — one bad record
    /// must not kill the catalog. Sorted by recent activity
    /// (`SessionMeta.byRecentActivity` — last prompt first, `nil` group last
    /// by id) so the hydrated sidebar matches the in-session order the
    /// `SessionsState` writers maintain.
    func listManaged() async throws -> [SessionMeta] {
        try FileManager.default.createDirectory(at: sessionsDirectory, withIntermediateDirectories: true)
        let directory = sessionsDirectory
        return lock.withExclusiveLock {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let files = (try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            )) ?? []
            return files
                .filter { $0.pathExtension == "json" }
                .compactMap { file -> SessionMeta? in
                    guard let data = try? Data(contentsOf: file) else { return nil }
                    return try? decoder.decode(SessionMeta.self, from: data)
                }
                .sorted(by: SessionMeta.byRecentActivity)
        }
    }

    /// Persist one session's metadata: creates or overwrites
    /// `<root>/sessions/<id>.json`. Same flock-guarded read-modify-write
    /// discipline as `listManaged` (the write itself happens inside the
    /// lock's critical section, so a concurrent `listManaged`/`save` from this
    /// process — or the later `GazzoMCP` process sharing the store — never
    /// observes a half-written file), reusing the same `.iso8601` coder
    /// settings so every writer/reader agrees on the on-disk date format.
    func save(_ meta: SessionMeta) async throws {
        try FileManager.default.createDirectory(at: sessionsDirectory, withIntermediateDirectories: true)
        let directory = sessionsDirectory
        try lock.withExclusiveLock {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(meta)
            let file = directory.appendingPathComponent("\(meta.id).json")
            try data.write(to: file, options: .atomic)
        }
    }

    /// Resolve a `SessionRef` to its managed record — resolves by name or
    /// id. Both branches read through `listManaged` (rather than opening
    /// `<id>.json` directly for the `.id` case) so every lookup takes the
    /// same flock-guarded, defensively-skipping read path.
    ///
    /// Not one atomic critical section with the Circuit saga's later `save`
    /// (labels-append / `lastResumedAt`) — `resolve` and `save` are two
    /// separate flock acquisitions, read-modify-write across the *caller*,
    /// not inside this actor. A concurrent external writer to this store
    /// could in principle interleave between them; acceptable today, since
    /// gazzo is the on-disk store's only writer.
    /// Permanently remove one managed session's record. Same flock-guarded
    /// critical section as `save`/`listManaged`; idempotent — a missing file
    /// is a no-op rather than the `removeItem` throw Foundation would give
    /// (a stale UI affordance retried after a prior delete must not surface
    /// a spurious failure).
    func delete(_ id: SessionID) async throws {
        try FileManager.default.createDirectory(at: sessionsDirectory, withIntermediateDirectories: true)
        let directory = sessionsDirectory
        try lock.withExclusiveLock {
            let file = directory.appendingPathComponent("\(id).json")
            guard FileManager.default.fileExists(atPath: file.path) else { return }
            try FileManager.default.removeItem(at: file)
        }
    }

    /// The import preflight (contract on the port requirement): reads through
    /// `listManaged` — the same flock-guarded, defensively-skipping catalog
    /// path every other lookup takes — so the check is disk-fresh, never a
    /// buffer snapshot. Throws `SessionAlreadyManagedError` when a record
    /// already exists.
    func requireUnmanaged(_ id: SessionID) async throws {
        let managed = try await listManaged()
        guard !managed.contains(where: { $0.id == id }) else {
            throw SessionAlreadyManagedError(id: id)
        }
    }

    /// `nil` when neither an id nor a name matches — `SessionNameAmbiguousError`
    /// (a name matching MORE than one record) still throws: it is a distinct
    /// failure kind (found too much, not a miss), never folded into the
    /// Optional — the two failure kinds stay separate.
    func resolve(_ ref: SessionRef) async throws -> SessionMeta? {
        let all = try await listManaged()
        switch ref {
        case .id(let id):
            return all.first(where: { $0.id == id })
        case .name(let name):
            let matches = all.filter { $0.name == name }
            guard let only = matches.first else {
                return nil
            }
            guard matches.count == 1 else {
                throw SessionNameAmbiguousError(name: name, matches: matches.map(\.id))
            }
            return only
        }
    }
}
