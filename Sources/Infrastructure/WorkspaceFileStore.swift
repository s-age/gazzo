import Foundation
import Contract

/// Workspace file listing for the composer's `@`-mention picker.
///
/// Tracked + untracked-but-visible files under a git cwd: `git ls-files
/// --recurse-submodules` (tracked) unioned with `git ls-files --others
/// --exclude-standard` (untracked, gitignored entries excluded by
/// `--exclude-standard` itself — no separate respect-gitignore toggle).
/// Every ancestor directory of a listed file is synthesized as a
/// directory candidate too (`git ls-files` never lists directories on its
/// own). A non-git cwd — or any `git` invocation failure (not a repo, `git`
/// missing) — falls back to a plain `FileManager` recursive enumeration with
/// `.git`/`.svn`/`.hg`/`.bzr` pruned; no other hardcoded exclusions
/// (`node_modules` and friends are left to `.gitignore`, which only the git
/// path can see).
///
/// `git` lives at `/usr/bin/git` on every stock macOS + Xcode Command Line
/// Tools install, and `/usr/bin` is present even in a Finder-launched app's
/// minimal `PATH` — unlike `claude` (an npm/homebrew binary), so this
/// deliberately skips `ClaudeCLIAgent`'s login-shell probe (a deliberate
/// scope reduction).
///
/// Cache: keyed per-cwd (`[String: CacheEntry]`, key = the standardized cwd's
/// path) — gazzo's ordinary shape is several open tabs each pinned to its own
/// cwd, so a single-slot cache would evict on every tab switch and re-run
/// `git ls-files` on every re-focus. Capped at `cacheCap` entries, evicting
/// the least-recently-used one on overflow. Each entry additionally expires
/// after `cacheTTL` (default `Self.defaultCacheTTL`, ~20s): without a TTL, a
/// small, fixed set of tabs revisited repeatedly would hit the cache
/// indefinitely, so external changes to the workspace (a `git pull`,
/// an editor save) could otherwise never show up again for the session's
/// lifetime. TTL trades a little staleness for far fewer `git ls-files`
/// re-runs; no mtime-diff invalidation, no ripgrep bundling.
///
/// `internal` — the module's surface is the `FileListing` port (Contract) +
/// the `makeFileListing()` factory (see `Infrastructure.swift`).
actor WorkspaceFileStore {
    private struct CacheEntry {
        let files: [WorkspaceFile]
        var lastUsed: UInt64
        /// When this entry was (re)populated — compared against `cacheTTL` on
        /// every lookup via `clock`, a monotonic clock immune to wall-clock
        /// adjustments (unlike `Date`).
        let cachedAt: ContinuousClock.Instant
    }

    private static let excludedDirectoryNames: Set<String> = [".git", ".svn", ".hg", ".bzr"]
    /// A generous bound on distinct cwds kept resident at once — gazzo's tab
    /// count is user-driven but small in practice; this is a backstop against
    /// unbounded growth over a long-lived app session, not a tuned limit.
    private static let cacheCap = 10
    /// How long a per-cwd listing stays fresh before a lookup re-runs
    /// `git ls-files` instead of returning the cached array — a judgment call
    /// landing inside the
    /// 15–30s range considered: frequent enough that a `git pull`/editor save
    /// reaches the picker within a session without feeling stale, infrequent
    /// enough that ordinary fast-repeated re-focusing of a small set of tabs
    /// still mostly hits the cache rather than re-running `git` on every
    /// switch.
    private static let defaultCacheTTL: Duration = .seconds(20)

    /// `env`'s path — resolving `git` through it (`/usr/bin/env git`) rather
    /// than hardcoding `/usr/bin/git` tolerates the rare non-stock layout
    /// while staying inside the minimal PATH every process (GUI included)
    /// inherits.
    private let envExecutable: URL
    /// Injectable so tests can exercise expiry/no-expiry without a real
    /// 20-second sleep (mirrors `envExecutable`'s testability seam).
    private let cacheTTL: Duration
    private let clock = ContinuousClock()
    private var cache: [String: CacheEntry] = [:]
    /// A monotonically increasing tick, stamped onto each `CacheEntry` on
    /// access — cheap LRU without a linked-list/ordered-dictionary: eviction
    /// just scans for the minimum `lastUsed` (the cache is capped small, so
    /// an O(n) scan on overflow is negligible).
    private var accessClock: UInt64 = 0

    init(envExecutable: URL = URL(fileURLWithPath: "/usr/bin/env"), cacheTTL: Duration = WorkspaceFileStore.defaultCacheTTL) {
        self.envExecutable = envExecutable
        self.cacheTTL = cacheTTL
    }

    /// The agent sagas' spawn preflight (see the port doc): exists AND is a
    /// directory — a file at the path is just as unusable as nothing.
    func requireCwd(_ cwd: String) async throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw CwdNotFoundError(cwd: cwd)
        }
    }

    func listFiles(_ cwd: URL) async throws -> [WorkspaceFile] {
        guard FileManager.default.fileExists(atPath: cwd.path) else {
            throw CwdNotFoundError(cwd: cwd.path)
        }
        let standardized = cwd.standardizedFileURL
        let key = standardized.path
        // Reserve this request's LRU timestamp *before* any suspension point
        // below (the `await Self.listGitFiles` call on a cache miss). Reading
        // `accessClock` fresh *after* that await would let a concurrent
        // request for a different (also-uncached) cwd advance the clock first
        // — the first request to actually resume would then stamp its cache
        // entry with a timestamp *later* than requests that started after it,
        // corrupting LRU recency order. Capturing the increment here, once,
        // means every entry this call ever writes uses the tick from when
        // *this* request began, regardless of what else raced past it.
        accessClock += 1
        let ticket = accessClock
        // Whether `key` had ANY entry (fresh or stale) before this call — a
        // TTL-triggered re-list overwrites an existing key, so it must not
        // also run the cap-eviction below (the dictionary's size doesn't grow
        // in that case; evicting a *different* key would be a wrong, unforced
        // eviction of a genuinely-cached cwd).
        let hadEntry = cache[key] != nil
        if var entry = cache[key], clock.now - entry.cachedAt <= cacheTTL {
            entry.lastUsed = ticket
            cache[key] = entry
            return entry.files
        }
        let files = await Self.listGitFiles(cwd: standardized, envExecutable: envExecutable)
            ?? Self.listFileManagerFiles(cwd: standardized)
        if !hadEntry, cache.count >= Self.cacheCap, let lruKey = cache.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            cache.removeValue(forKey: lruKey)
        }
        cache[key] = CacheEntry(files: files, lastUsed: ticket, cachedAt: clock.now)
        return files
    }

    /// The `..`/absolute `@`-navigation branch's listing step: one
    /// non-recursive `contentsOfDirectory` call, no git invocation, no cache.
    /// `Compute.FileMention.resolveNavigation` has already worked out exactly
    /// which directory to browse, so this is a single cheap syscall — not
    /// worth the git-listing cache's TTL/LRU machinery (sized for the far
    /// costlier `git ls-files`/recursive-walk path, which this method never
    /// takes). **Never throws**: `dir` not existing, not a directory, or
    /// unreadable are all ordinary, constantly-occurring conditions while a
    /// `..`-path is still being typed — they degrade to `[]` (the picker's
    /// existing "No matching files"), never `searchFileMentions`'s catch-all
    /// error banner (contrast `requireCwd`'s throw, reserved for the
    /// session's OWN cwd going missing — a real precondition failure). No
    /// hidden-file filtering — a bare "@.." browsing into a dotfile-heavy
    /// directory like `.claude` must still see its own children.
    func listDirectory(_ dir: URL) async -> [WorkspaceFile] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [])
        else { return [] }
        return entries.compactMap { url in
            guard let entryIsDirectory = try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory else { return nil }
            guard let relativePath = Self.relativePath(of: url, under: dir) else { return nil }
            return WorkspaceFile(relativePath: relativePath, isDirectory: entryIsDirectory)
        }
    }

    // MARK: - git ls-files

    /// `nil` when `git` could not be run at all, or the cwd is not a repo —
    /// the caller falls back to the `FileManager` enumeration. A repo with
    /// no commits yet (both listings legitimately empty) is NOT a failure —
    /// it returns `[]`, not `nil`.
    ///
    /// `-z` (NUL-terminated, never C-quoted): without it, `git ls-files`
    /// quotes any path containing non-ASCII/non-printable bytes as a
    /// double-quoted, octal-escaped C string (`core.quotePath`'s default) —
    /// a Japanese filename comes back as `"\346\227\245\346\234\254\343\202\253.txt"`,
    /// which never matches the fuzzy scorer against the real characters the
    /// user types, and — if it reaches the prompt via the empty-query
    /// top-level listing — inserts that escaped garbage verbatim. `-z` both
    /// disables the quoting and switches the separator to `\0`, which is also
    /// more robust than newline-splitting for paths that legitimately contain
    /// a newline.
    private static func listGitFiles(cwd: URL, envExecutable: URL) async -> [WorkspaceFile]? {
        async let trackedTask = runGit(["git", "ls-files", "-z", "--recurse-submodules"], cwd: cwd, envExecutable: envExecutable)
        async let untrackedTask = runGit(["git", "ls-files", "-z", "--others", "--exclude-standard"], cwd: cwd, envExecutable: envExecutable)
        guard let tracked = await trackedTask, let untracked = await untrackedTask else { return nil }

        var seen = Set<String>()
        var files: [WorkspaceFile] = []
        var directories = Set<String>()
        for relativePath in tracked + untracked {
            guard !relativePath.isEmpty, seen.insert(relativePath).inserted else { continue }
            files.append(WorkspaceFile(relativePath: relativePath, isDirectory: false))
            var component = (relativePath as NSString).deletingLastPathComponent
            while !component.isEmpty, component != "." {
                directories.insert(component)
                component = (component as NSString).deletingLastPathComponent
            }
        }
        for directory in directories where !seen.contains(directory) {
            seen.insert(directory)
            files.append(WorkspaceFile(relativePath: directory, isDirectory: true))
        }
        return files
    }

    /// Run one `git` subcommand to completion and split its stdout on `\0`
    /// (the caller always passes `-z`). `nil` on any failure to launch or a
    /// nonzero exit (not a repo, `git` missing, a submodule/permission
    /// oddity) — never thrown, the caller degrades to the `FileManager`
    /// fallback instead.
    private static func runGit(_ arguments: [String], cwd: URL, envExecutable: URL) async -> [String]? {
        await Task.detached {
            let process = Process()
            process.executableURL = envExecutable
            process.arguments = arguments
            process.currentDirectoryURL = cwd
            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return nil
            }
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(decoding: data, as: UTF8.self)
                .split(separator: "\0", omittingEmptySubsequences: true)
                .map(String.init)
        }.value
    }

    // MARK: - FileManager fallback

    /// A plain recursive enumeration, pruning `.git`/`.svn`/`.hg`/`.bzr`
    /// (never descended into, never listed) — no other hardcoded exclusions.
    /// Symbolic links are not followed (`FileManager`'s default enumerator
    /// behavior), matching `git ls-files`.
    private static func listFileManagerFiles(cwd: URL) -> [WorkspaceFile] {
        guard let enumerator = FileManager.default.enumerator(
            at: cwd, includingPropertiesForKeys: [.isDirectoryKey], options: []
        ) else { return [] }
        var files: [WorkspaceFile] = []
        for case let url as URL in enumerator {
            guard let isDirectory = try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory else { continue }
            if isDirectory, excludedDirectoryNames.contains(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            guard let relativePath = relativePath(of: url, under: cwd) else { continue }
            files.append(WorkspaceFile(relativePath: relativePath, isDirectory: isDirectory))
        }
        return files
    }

    private static func relativePath(of url: URL, under root: URL) -> String? {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath) else { return nil }
        var relative = String(path.dropFirst(rootPath.count))
        if relative.hasPrefix("/") { relative.removeFirst() }
        return relative.isEmpty ? nil : relative
    }
}
