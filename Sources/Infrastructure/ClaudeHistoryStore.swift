import Foundation
import Contract

/// **Read-only** device over Claude Code's native session storage
/// (`<projectsRoot>/<cwd-slug>/*.jsonl`, `~/.claude/projects` in production —
/// tests inject a fixture directory). It enumerates and reads another tool's
/// files — it never writes, and treats format drift defensively: unreadable
/// entries are skipped rather than failing the whole listing.
///
/// The cwd → project-slug mapping lives here, in one place (`projectSlug`).
/// Reads are shaped to need: `list` is stat-only (no contents); `read` streams
/// one file's lines sequentially through a `FileHandle`.
///
/// `internal` — the module's surface is the `HistoryStoring` port (Contract) +
/// the `makeHistoryStore(projectsRoot:)` factory (see `Infrastructure.swift`).
actor ClaudeHistoryStore {
    /// The projects root (`~/.claude/projects` in production).
    private let projectsRoot: URL
    /// The kqueue watch device backing `watch`/`nextChange`/`unwatch` —
    /// surfaces external writes to the file — a separate actor so its
    /// per-handle continuation bookkeeping stays isolated from this actor's
    /// file-reading methods.
    private let fileWatcher = SessionFileWatcher()
    /// The staged directory watch device backing `SubagentStoring`'s
    /// `watchSubagents`/`nextSubagentChange`/`unwatchSubagents` — its own
    /// actor for the same isolation reason as `fileWatcher`, sharing this
    /// actor's `projectsRoot`/`list` machinery to resolve a `SessionID` to
    /// its `<sessionId>/subagents/` directories.
    private let subagentWatcher = SubagentDirectoryWatcher()

    init(projectsRoot: URL) {
        self.projectsRoot = projectsRoot
    }

    /// List the scope's session files as path + stat refs. Only a project
    /// directory's top level is scanned — nested directories (subagent
    /// transcripts) are not sessions. Missing/unreadable directories yield an
    /// empty contribution instead of throwing.
    func list(_ scope: HistoryScope) async throws -> [SessionFileRef] {
        let directories: [URL]
        switch scope {
        case .project(let cwd):
            directories = [projectsRoot.appendingPathComponent(Self.projectSlug(for: cwd), isDirectory: true)]
        case .all:
            let entries = (try? FileManager.default.contentsOfDirectory(
                at: projectsRoot, includingPropertiesForKeys: [.isDirectoryKey]
            )) ?? []
            directories = entries.filter {
                (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
        }
        return directories.flatMap(Self.sessionRefs(in:))
    }

    /// Resolve one session id to its file ref (the behavioral contract —
    /// slug-fallback rationale, UUID root-wide uniqueness, `nil` semantics —
    /// lives on the port requirement): list the payload's scope first, and
    /// on a miss sweep `.all` when `sweepsAll` allows. Both paths reuse
    /// `list` verbatim, so the defensive skip-unreadable behavior is
    /// identical; a scope that already *is* `.all` never re-lists.
    func resolveRef(_ payload: ResolveHistoryRefPayload) async throws -> SessionFileRef? {
        let scoped = try await list(payload.scope)
        if let ref = scoped.first(where: { $0.id == payload.id }) {
            return ref
        }
        guard payload.sweepsAll, payload.scope != .all else { return nil }
        let swept = try await list(HistoryScope.all)
        return swept.first(where: { $0.id == payload.id })
    }

    /// Read one session file's lines sequentially (FileHandle, no whole-file
    /// `String` materialization). `nil` if the file has gone away since it
    /// was listed — a genuine mid-read I/O error (the `for try await` loop)
    /// still throws; only the vanished-file open failure is modeled as a
    /// value instead of a throw.
    func read(_ ref: SessionFileRef) async throws -> SessionRaw? {
        guard let handle = FileHandle(forReadingAtPath: ref.path) else {
            return nil
        }
        defer { try? handle.close() }
        var lines: [String] = []
        for try await line in handle.bytes.lines {
            lines.append(line)
        }
        return SessionRaw(ref: ref, lines: lines)
    }

    /// Read one session file's lines *with byte ranges* — the windowed
    /// hydration's read. The split is a raw `0x0A` scan over the whole `Data`
    /// (not `.bytes.lines`, whose separator interpretation cannot be inverted
    /// into offsets); each line decodes lossily so one undecodable byte run
    /// degrades one line, never the read. Throws `SessionNotFoundError` if
    /// the file has gone away since it was listed.
    func index(_ ref: SessionFileRef) async throws -> SessionRawIndexed {
        guard let data = FileManager.default.contents(atPath: ref.path) else {
            throw SessionNotFoundError(id: ref.id)
        }
        let attributes = try? FileManager.default.attributesOfItem(atPath: ref.path)
        let modifiedAt = attributes?[.modificationDate] as? Date ?? ref.modifiedAt
        var lines: [String] = []
        var ranges: [ByteRange] = []
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            lines.append(String(decoding: data[start..<end], as: UTF8.self))
            ranges.append(ByteRange(offset: Int64(start - data.startIndex), length: end - start))
            start = end < data.endIndex ? data.index(after: end) : data.endIndex
        }
        return SessionRawIndexed(
            ref: ref,
            stamp: IndexStamp(size: Int64(data.count), modifiedAt: modifiedAt),
            lines: lines,
            ranges: ranges
        )
    }

    /// Read specific byte ranges back from a previously indexed file — the
    /// older-page / lazy-payload read. A file *shrunken* below the stamp's
    /// size was rewritten (every indexed offset is void) →
    /// `StaleHistoryIndexError`; growth is fine, the jsonl is append-only.
    func readSlices(_ payload: ReadSlicesPayload) async throws -> [String] {
        guard let handle = FileHandle(forReadingAtPath: payload.ref.path) else {
            throw SessionNotFoundError(id: payload.ref.id)
        }
        defer { try? handle.close() }
        let currentSize = Int64(try handle.seekToEnd())
        guard currentSize >= payload.stamp.size else {
            throw StaleHistoryIndexError(id: payload.ref.id)
        }
        return try payload.ranges.map { range in
            try handle.seek(toOffset: UInt64(range.offset))
            let data = try handle.read(upToCount: range.length) ?? Data()
            return String(decoding: data, as: UTF8.self)
        }
    }

    // MARK: - Watch (external file-change notifications)

    /// Begin watching one session file for external writes — delegates to
    /// `SessionFileWatcher`, this actor's own kqueue device.
    func watch(_ ref: SessionFileRef) async throws -> WatchHandle? {
        try await fileWatcher.watch(ref)
    }

    /// Await the handle's next low-level change signal.
    func nextChange(_ handle: WatchHandle) async throws -> SessionFileChangeSignal {
        try await fileWatcher.nextChange(handle)
    }

    /// End one watch (idempotent).
    func unwatch(_ handle: WatchHandle) async {
        await fileWatcher.unwatch(handle)
    }

    // MARK: - Subagent detection

    /// List one session's `subagents/` directory entries. A session whose
    /// `<sessionId>/` (or its `subagents/` child) does not exist yet — the
    /// staged-appearance case — yields an empty list, never a throw.
    func listSubagents(_ sessionID: SessionID) async throws -> [SubagentFileRef] {
        guard let subagentsDir = try await resolveSubagentDirectories(for: sessionID)?.subagentsDir else { return [] }
        return Self.subagentRefs(in: subagentsDir)
    }

    /// Read one `agent-<id>.meta.json` file's raw bytes. `nil` when the file
    /// has gone away since it was listed — `FileManager.contents` already
    /// answers that as an Optional, so there is nothing left to catch.
    func readSubagentMeta(_ ref: SubagentFileRef) async throws -> Data? {
        FileManager.default.contents(atPath: ref.metaPath)
    }

    /// Begin a staged watch over one session's subagent directory tree —
    /// resolves `<projectDir>`/`<sessionId>/subagents/` from the session's
    /// OWN native file ref (never re-derived from cwd — the same
    /// symlink-mismatch reason `resolveRef`'s `sweepsAll` sweep exists for),
    /// then delegates the staged escalation to `subagentWatcher`.
    func watchSubagents(_ sessionID: SessionID) async throws -> SubagentWatchHandle {
        guard let (sessionDir, subagentsDir) = try await resolveSubagentDirectories(for: sessionID) else {
            throw SessionNotFoundError(id: sessionID)
        }
        return await subagentWatcher.watch(sessionDir: sessionDir, subagentsDir: subagentsDir)
    }

    /// Await the handle's next staged-watch signal.
    func nextSubagentChange(_ handle: SubagentWatchHandle) async throws -> SubagentWatchSignal {
        try await subagentWatcher.nextChange(handle)
    }

    /// End one subagent watch (idempotent).
    func unwatchSubagents(_ handle: SubagentWatchHandle) async {
        await subagentWatcher.unwatch(handle)
    }

    // MARK: - Private

    /// Resolve one session id to its `<sessionId>/` and
    /// `<sessionId>/subagents/` directories, derived from the session's own
    /// native `SessionFileRef.path`'s dirname (the `<projectDir>`) —
    /// reusing this actor's own `list(.all)`/`sessionRefs(in:)` machinery
    /// directly (a plain in-actor call, not a round trip through the kernel
    /// bus: this is the same actor calling its own method). `nil` when the
    /// session has no native jsonl anywhere under the history root yet — the
    /// pathological case a session whose tab is already open should not hit.
    private func resolveSubagentDirectories(
        for sessionID: SessionID
    ) async throws -> (sessionDir: URL, subagentsDir: URL)? {
        guard let ref = try await list(.all).first(where: { $0.id == sessionID }) else { return nil }
        let projectDir = URL(fileURLWithPath: ref.path).deletingLastPathComponent()
        let sessionDir = projectDir.appendingPathComponent(sessionID, isDirectory: true)
        let subagentsDir = sessionDir.appendingPathComponent("subagents", isDirectory: true)
        return (sessionDir, subagentsDir)
    }

    /// One `subagents/` directory's meta refs: top-level `agent-*.meta.json`
    /// files with a readable modification date.
    ///
    /// The suffix filter is EXACT (`hasSuffix(".meta.json")`, never
    /// `hasPrefix`/`contains`) — load-bearing for torn-read safety. Claude
    /// Code writes `meta.json` via temp+rename
    /// (`agent-<id>.meta.json.tmp.<random>` → `agent-<id>.meta.json`,
    /// confirmed by direct observation with a busy-poll finer than the
    /// rename latency, 2026-07-05), so the final name is only ever observed
    /// fully written — `rename(2)` is atomic within one directory. A
    /// `hasPrefix`/`contains` filter would ALSO catch the `.tmp.<random>`
    /// intermediate name and risk reading a partial write; the strict suffix
    /// match is what keeps this listing safe without needing a separate
    /// "pending" state. This is an external contract (Claude Code's own
    /// write strategy), not something gazzo controls — if a future Claude
    /// Code version changes it, this comment is the tripwire to revisit.
    private static func subagentRefs(in directory: URL) -> [SubagentFileRef] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        return files.compactMap { file in
            let name = file.lastPathComponent
            guard name.hasPrefix("agent-"), name.hasSuffix(".meta.json"),
                  let modifiedAt = try? file.resourceValues(forKeys: [.contentModificationDateKey])
                      .contentModificationDate
            else { return nil }
            let agentID = String(name.dropFirst("agent-".count).dropLast(".meta.json".count))
            return SubagentFileRef(agentID: agentID, metaPath: file.path, modifiedAt: modifiedAt)
        }
    }

    /// The cwd → project-slug mapping (Claude Code's own convention): every
    /// character outside ASCII alphanumerics becomes `-`. Lossy on purpose —
    /// it is never inverted; a session's real cwd comes from its own records.
    static func projectSlug(for cwd: String) -> String {
        String(cwd.map { character in
            character.isASCII && (character.isLetter || character.isNumber) ? character : "-"
        })
    }

    /// One project directory's session refs: top-level `*.jsonl` files with a
    /// readable modification date. Anything else is skipped, never thrown.
    private static func sessionRefs(in directory: URL) -> [SessionFileRef] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        return files.compactMap { file in
            guard file.pathExtension == "jsonl",
                  let modifiedAt = try? file.resourceValues(forKeys: [.contentModificationDateKey])
                      .contentModificationDate
            else { return nil }
            return SessionFileRef(
                id: file.deletingPathExtension().lastPathComponent,
                path: file.path,
                modifiedAt: modifiedAt
            )
        }
    }
}
