import Foundation
import Contract

// MARK: - Infrastructure catalog
//
// The representative file of the Infrastructure module: the concrete actors'
// port conformances + the `package` factories that build them — the
// self-descriptive index of what this I/O layer exposes.
//
// The actors themselves stay `internal`. Only the factories name concrete
// types; callers hold existentials (`any …Storing` / `any …Processing`). App
// resolves the `~/.gazzo` root and passes it in — tests pass a temp directory.

extension ClaudeHistoryStore: HistoryStoring {}
extension ClaudeHistoryStore: SubagentStoring {}
extension GazzoSessionStore: SessionStoring {}
extension GazzoSettingsStore: SettingsStoring {}
extension ClaudeCLIAgent: AgentProcessing {}
extension PermissionsQueueStore: PermissionsStoring {}
extension PermissionsQueueStore: PermissionsRequesting {}
extension ChoicesQueueStore: ChoicesStoring {}
extension ChoicesQueueStore: ChoicesRequesting {}
extension QueueDirectoryWatcher: QueueWatching {}
extension WorkspaceFileStore: FileListing {}
extension SDEngine: ImageGenProcessing {}
extension ImageGenEngineLock: ImageGenEngineLocking {}
extension ArtifactStore: ArtifactStoring {}
extension ModelDownloader: ModelDownloading {}
extension TurnImageCacheStore: TurnImageCaching {}

// MARK: - Process-local ports (never on the kernel bus)
//
// The `GazzoMCP` executable and the App composition root consume these
// directly (both import Infrastructure): `GazzoMCP` has no kernel, and the
// watcher's callback *feeds* the bus rather than living on it. They are
// declared here — not in Contract/Ports — because Contract's ports are the
// `@callable` bus surface; these are plain in-process seams.

/// The MCP-side surface of the shared permissions queue — what the `GazzoMCP`
/// server's `ask_permission` tool drives: write a request, wait for the GUI's
/// answer, withdraw on timeout. Same on-disk queue `PermissionsStoring`
/// serves the app from; see `PermissionsQueueStore` for the file protocol.
package protocol PermissionsRequesting: Sendable {
    /// Persist one request file (atomic temp+rename) into `requests/`.
    func submit(_ request: PermissionRequest) async throws
    /// Poll `responses/<id>.json` until it appears (consumed on first read)
    /// or `timeout` elapses.
    func awaitResponse(
        id: String, timeout: TimeInterval, pollInterval: TimeInterval
    ) async -> PermissionResponseOutcome
    /// Remove the request file — the server giving up (timeout) so the app's
    /// dialog drops it. Idempotent.
    func withdraw(id: String) async
}

/// What `awaitResponse` observed — the input to the tool's pure decision core
/// (`GazzoMCP`'s `askPermissionResultJSON`): a decoded answer, a torn or
/// undecodable response file, or nothing within the window.
package enum PermissionResponseOutcome: Sendable, Equatable {
    case responded(PermissionResponse)
    case malformed
    case timedOut
}

/// The MCP-side surface of the shared choices queue — what the `GazzoMCP`
/// server's `ask_choice` tool drives: write a request, wait for the user's
/// selection, withdraw on timeout. Same on-disk queue `ChoicesStoring`
/// serves the app from; see `ChoicesQueueStore` for the file protocol.
package protocol ChoicesRequesting: Sendable {
    /// Persist one request file (atomic temp+rename) into `requests/`.
    func submit(_ request: ChoiceRequest) async throws
    /// Poll `responses/<id>.json` until it appears (consumed on first read)
    /// or `timeout` elapses.
    func awaitResponse(
        id: String, timeout: TimeInterval, pollInterval: TimeInterval
    ) async -> ChoiceResponseOutcome
    /// Remove the request file — the server giving up (timeout) so the app's
    /// card drops it. Idempotent.
    func withdraw(id: String) async
}

/// What the choices queue's `awaitResponse` observed — the input to the
/// tool's pure decision core (`GazzoMCP`'s `askChoiceResult`): a decoded
/// selection, a torn or undecodable response file, or nothing within the
/// window.
package enum ChoiceResponseOutcome: Sendable, Equatable {
    case responded(ChoiceResponse)
    case malformed
    case timedOut
}

/// The cross-process exclusive lock around the image-generation engine —
/// what the `GazzoMCP` server's `generate_image` tool holds from lazy model
/// load through generation end (`engine.lock`). N
/// per-session `GazzoMCP` processes each hold their own in-process `SDEngine`
/// instance; this flock is what keeps their Metal-heavy load+generate
/// sections from overlapping. Process-local (never on the kernel bus) — the
/// `PermissionsRequesting` precedent.
package protocol ImageGenEngineLocking: Sendable {
    /// Acquire the exclusive lock, polling `flock(LOCK_EX | LOCK_NB)` (never
    /// the blocking `flock`) with a sleep between attempts until it succeeds
    /// or `deadline` passes — `false` means the deadline expired without
    /// acquisition (the caller's tool timeout covers lock wait, so this is
    /// its verdict, not an error). Throws `CancellationError` when the
    /// calling Task is cancelled mid-wait. In-process callers are serialized
    /// by the same wait loop: an flock is owned by the *open file
    /// description*, so without in-process gating a second local acquire
    /// would spuriously succeed.
    func acquire(until deadline: Date) async throws -> Bool
    /// Release the lock (idempotent — releasing an unheld lock is a no-op).
    func release() async
}

/// A debounced VFS monitor on one file-queue request directory. `start`'s
/// callback is wired **in App** (the only ring that sees both sides) to
/// `kernel.dispatch(Callable.Circuit.Permissions.ingest, ())` /
/// `…Choices.ingest` — one watcher instance per queue.
package protocol QueueWatching: Sendable {
    func start(onChange: @escaping @Sendable () -> Void)
    func stop()
}

/// Everything `ClaudeCLIAgent` needs to route a spawned child's permission
/// prompts through the GUI: where the `GazzoMCP` server binary lives and
/// which `~/.gazzo` root it must share. Built by App (the ring that knows
/// paths) and injected at factory time; `nil` at the factory (hermetic
/// tests, unresolvable binary) disables the flags entirely.
package struct PermissionPromptLaunchPlan: Sendable {
    package let serverBinary: URL
    package let gazzoRoot: URL

    package init(serverBinary: URL, gazzoRoot: URL) {
        self.serverBinary = serverBinary
        self.gazzoRoot = gazzoRoot
    }
}

/// Read-only access to Claude Code's native session storage rooted at
/// `projectsRoot` (`~/.claude/projects` in production; a fixture directory in
/// tests). Never writes.
package func makeHistoryStore(projectsRoot: URL) -> any HistoryStoring {
    ClaudeHistoryStore(projectsRoot: projectsRoot)
}

/// The subagent-detection device, rooted at the SAME
/// `projectsRoot` `makeHistoryStore` uses. A second, independent
/// `ClaudeHistoryStore` instance — not a cast, not a shared instance: the
/// actor holds only an immutable `projectsRoot` plus its own private
/// watchers, `~/.claude/projects` is read-only so two readers never
/// conflict, and the `HistoryStoring`/`SubagentStoring` ports need no shared
/// mutable state between them.
package func makeSubagentStore(projectsRoot: URL) -> any SubagentStoring {
    ClaudeHistoryStore(projectsRoot: projectsRoot)
}

/// The flock-guarded managed-session store rooted at `root` (`~/.gazzo` in
/// production; a temp directory in tests). `root` must exist — the composition
/// root creates it.
package func makeSessionStore(root: URL) -> any SessionStoring {
    GazzoSessionStore(root: root)
}

/// The flock-guarded settings store rooted at `root` (`~/.gazzo` in
/// production; a temp directory in tests) — one `settings.json` file, same
/// `.gazzo.lock` sentinel as the sessions store. `legacyDefaultsSuiteName`
/// names the `UserDefaults` suite the one-shot keymap migration reads the
/// pre-settings toggle from (`nil` = `.standard`, the production default;
/// tests inject a scratch suite name so `swift test` never observes — or
/// pollutes — real preferences).
package func makeSettingsStore(root: URL, legacyDefaultsSuiteName: String? = nil) -> any SettingsStoring {
    GazzoSettingsStore(root: root, legacyDefaultsSuiteName: legacyDefaultsSuiteName)
}

/// The `claude` CLI child-process device. `launchCommand` is how the
/// executable is reached — `nil` (the production default) makes the actor
/// resolve `claude` and the spawn environment through the user's **login
/// shell** (probed once, lazily, cached): a Finder/Dock launch inherits
/// loginwindow's minimal PATH, where an npm/homebrew `claude` doesn't exist —
/// see `ClaudeCLIAgent`'s doc comment. Tests inject a hermetic stand-in
/// (e.g. `["/bin/sh", script]`), which skips the probe entirely (no real
/// shell, no real `claude` is ever touched by `swift test`).
/// `permissionPrompt` is the GUI-permission wiring (see
/// `PermissionPromptLaunchPlan`): with a plan, every spawn whose
/// `SpawnSpec.permissionPrompt` is true gets `--mcp-config` +
/// `--permission-prompt-tool mcp__gazzo__ask_permission`; `nil` (tests,
/// binary not found) spawns exactly as before.
package func makeCLIAgent(
    launchCommand: [String]? = nil,
    permissionPrompt: PermissionPromptLaunchPlan? = nil
) -> any AgentProcessing {
    ClaudeCLIAgent(launchCommand: launchCommand, permissionPrompt: permissionPrompt)
}

/// The shared permissions queue's app-side surface, rooted at `root`
/// (`~/.gazzo` in production; a temp directory in tests).
package func makePermissionsStore(root: URL) -> any PermissionsStoring {
    PermissionsQueueStore(root: root)
}

/// The same queue's MCP-side surface — what the `GazzoMCP` bootstrap builds
/// (over the root `GAZZO_ROOT` hands it).
package func makePermissionsRequester(root: URL) -> any PermissionsRequesting {
    PermissionsQueueStore(root: root)
}

/// The shared choices queue's app-side surface, rooted at `root`
/// (`~/.gazzo` in production; a temp directory in tests).
package func makeChoicesStore(root: URL) -> any ChoicesStoring {
    ChoicesQueueStore(root: root)
}

/// The same queue's MCP-side surface — what the `GazzoMCP` bootstrap builds
/// (over the root `GAZZO_ROOT` hands it).
package func makeChoicesRequester(root: URL) -> any ChoicesRequesting {
    ChoicesQueueStore(root: root)
}

/// The debounced permissions request-queue watcher, rooted at `root`
/// (`~/.gazzo`).
package func makePermissionsWatcher(root: URL) -> any QueueWatching {
    QueueDirectoryWatcher(
        requestsDirectory: root
            .appendingPathComponent("permissions", isDirectory: true)
            .appendingPathComponent("requests", isDirectory: true)
    )
}

/// The composer's `@`-mention workspace-file listing device. Takes no root
/// (unlike the stores above — it resolves `git`/`FileManager` fresh per cwd,
/// not a fixed directory), but stays an Infrastructure port like the others
/// (required in `wireAllDrivers`, not defaulted) for manifest consistency.
package func makeFileListing() -> any FileListing {
    WorkspaceFileStore()
}

/// The local image-generation engine, rooted at `root` (`~/.gazzo` in
/// production; a temp directory in
/// tests/introspect): models are enumerated read-only from `<root>/models`,
/// outputs land under `<root>/images` (created on first write). **Single
/// instance per process** — the engine registers the process-global
/// `sd_set_progress_callback`; cross-process exclusion is the engine lock's
/// job (`makeImageGenEngineLock`). `idleUnloadProvider` yields the
/// idle-unload lease in seconds (`nil` = never): the loaded context is freed
/// once that long passes with no load/generate activity. It is a *provider*,
/// re-evaluated at every arming, so the running process tracks live settings
/// changes — the `GazzoMCP` bootstrap injects "settings.json's
/// `imageGen.idleUnloadSeconds`, falling back to
/// `GAZZO_IMAGEGEN_IDLE_UNLOAD_SEC`" (settings/env reads stay out of
/// Infrastructure). Without the sd.cpp static libs (`scripts/build-sdcpp.sh`
/// never ran) this returns the stub variant: listing works, load/generate
/// throw `ImageGenUnavailableError`.
package func makeImageGenEngine(
    root: URL, idleUnloadProvider: @escaping @Sendable () async -> TimeInterval? = { nil }
) -> any ImageGenProcessing {
    SDEngine(
        modelsRoot: root.appendingPathComponent("models", isDirectory: true),
        imagesRoot: root.appendingPathComponent("images", isDirectory: true),
        idleUnloadProvider: idleUnloadProvider
    )
}

/// The engine's cross-process lock, backed by `<root>/imagegen/engine.lock`
/// (created if absent). `pollInterval` tunes the `LOCK_NB` retry cadence —
/// production keeps the default; tests shrink it.
package func makeImageGenEngineLock(
    root: URL, pollInterval: TimeInterval = 0.25
) -> any ImageGenEngineLocking {
    ImageGenEngineLock(
        path: root
            .appendingPathComponent("imagegen", isDirectory: true)
            .appendingPathComponent("engine.lock"),
        pollInterval: pollInterval
    )
}

/// The Artifact browser's I/O device, rooted at `root`
/// (`~/.gazzo` in production; a temp directory in tests) — reads/deletes
/// `<root>/images/<id>.png` + sidecar pairs `SDEngine` writes, plus the
/// directory's kqueue watch. `watchDebounce` tunes the watch — production
/// keeps the default; tests shrink it.
package func makeArtifactStore(root: URL, watchDebounce: TimeInterval = 0.2) -> any ArtifactStoring {
    ArtifactStore(root: root, watchDebounce: watchDebounce)
}

/// The `.base64` turn-image disk cache, rooted at `root` (`~/.gazzo` in
/// production; a temp directory in tests) — writes materialized bytes under
/// `<root>/turn-image-cache/<sessionID>/` and sweeps a session's whole
/// subdirectory on delete.
package func makeTurnImageCacheStore(root: URL) -> any TurnImageCaching {
    TurnImageCacheStore(root: root)
}

/// The image-model preset downloader, rooted at
/// `root` (`~/.gazzo` in production; a temp directory in tests) — downloads
/// preset components into `<root>/models/.staging/<dir>/` and renames the
/// finished set to `<root>/models/<dir>/`, the same models root
/// `makeImageGenEngine` enumerates.
package func makeModelDownloader(root: URL) -> any ModelDownloading {
    ModelDownloader(modelsRoot: root.appendingPathComponent("models", isDirectory: true))
}

/// The debounced choices request-queue watcher, rooted at `root` (`~/.gazzo`).
package func makeChoicesWatcher(root: URL) -> any QueueWatching {
    QueueDirectoryWatcher(
        requestsDirectory: root
            .appendingPathComponent("choices", isDirectory: true)
            .appendingPathComponent("requests", isDirectory: true)
    )
}

/// Locate the `GazzoMCP` server binary for the running app. Resolution order
/// (first executable hit wins):
///
/// 1. **`GAZZO_MCP_PATH` env override** — explicit escape hatch for setups
///    where the two products live apart.
/// 2. **Sibling of the running executable** — `swift build`/`swift run`
///    places both products in the same `.build/<triple>/<config>/` directory
///    (a bundled `.app` will copy `GazzoMCP` into `Contents/MacOS/` for the
///    same reason), so the default just works — *once `GazzoMCP` has been
///    built*: note `swift run gazzo` builds only the `gazzo` product; the
///    server needs `swift build` (all products) or
///    `swift build --product GazzoMCP` explicitly.
/// 3. **The executable's own `.build` tree** — from the executable directory,
///    walk up to the nearest `.build` ancestor and try
///    `<.build>/<config>/GazzoMCP` and `<.build>/<triple>/<config>/GazzoMCP`
///    (`<config>` = the executable's own parent directory name when it is
///    `debug`/`release`, else both). Catches layouts where the running
///    binary was moved within the build tree and the plain sibling lookup
///    misses.
/// 4. **DEBUG builds only: this package's own `.build` tree**, located from
///    `#filePath` at compile time (`ownPackageBuildTree`'s default). An
///    Xcode-launched dev run executes from DerivedData
///    (`…/Build/Products/Debug/gazzo`), where Xcode builds only the app
///    product — no sibling `GazzoMCP`, no `.build` ancestor anywhere (live
///    incident 2026-07-02: plan nil → prompt-less spawns → the headless CLI
///    auto-denied every tool). The source checkout on the same machine still
///    has the server at `<package>/.build/<config>/GazzoMCP` after a
///    `swift build`, so the dev app falls back to it — possibly stale, a
///    dev-only tradeoff. Compiled to `nil` in release: `#filePath` only
///    means something on the build machine.
///
/// `nil` when nothing resolves. Callers must NOT degrade silently: App seeds
/// `PermissionsState.promptToolUnavailableHint` so the Sessions pane shows a
/// persistent warning — sessions still start, but `ask_permission` prompts
/// are auto-denied by the CLI until the server is built and gazzo relaunched.
package func resolveGazzoMCPServerBinary(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    executableURL: URL? = Bundle.main.executableURL,
    ownPackageBuildTree: URL? = debugOwnPackageBuildTree
) -> URL? {
    func ifExecutable(_ url: URL) -> URL? {
        FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }
    // Probe one `.build` tree: `<tree>/<config>/GazzoMCP` (SwiftPM's
    // convenience symlink) and `<tree>/<triple>/<config>/GazzoMCP` under each
    // triple subdirectory (`.build/arm64-apple-macosx/debug/…`), deterministic
    // order.
    func probe(buildTree: URL, configs: [String]) -> URL? {
        let tripleDirs = ((try? FileManager.default.contentsOfDirectory(
            at: buildTree, includingPropertiesForKeys: nil
        )) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
        for root in [buildTree] + tripleDirs {
            for config in configs {
                let candidate = root
                    .appendingPathComponent(config)
                    .appendingPathComponent("GazzoMCP")
                    .resolvingSymlinksInPath()
                if let hit = ifExecutable(candidate) { return hit }
            }
        }
        return nil
    }
    // 1. Env override.
    if let override = environment["GAZZO_MCP_PATH"], !override.isEmpty,
       let url = ifExecutable(URL(fileURLWithPath: override)) {
        return url
    }
    if let executable = executableURL?.resolvingSymlinksInPath() {
        let executableDir = executable.deletingLastPathComponent()
        // 2. Sibling.
        if let sibling = ifExecutable(executableDir.appendingPathComponent("GazzoMCP")) {
            return sibling
        }
        // 3. Nearest `.build` ancestor.
        var ancestor = executableDir
        while ancestor.pathComponents.count > 1 {
            ancestor.deleteLastPathComponent()
            guard ancestor.lastPathComponent == ".build" else { continue }
            let ownConfig = executableDir.lastPathComponent
            let configs = ["debug", "release"].contains(ownConfig) ? [ownConfig] : ["debug", "release"]
            if let hit = probe(buildTree: ancestor, configs: configs) { return hit }
            break
        }
    }
    // 4. The package's own `.build` (DEBUG default / injected by tests).
    if let ownTree = ownPackageBuildTree {
        return probe(buildTree: ownTree, configs: ["debug", "release"])
    }
    return nil
}

/// The default for `resolveGazzoMCPServerBinary`'s step 4: this package's
/// `.build` directory, derived from this file's compile-time path
/// (`Sources/Infrastructure/Infrastructure.swift` → three levels up). DEBUG
/// only — a release binary must never reach for a build-machine path.
#if DEBUG
package let debugOwnPackageBuildTree: URL? = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent() // Infrastructure/
    .deletingLastPathComponent() // Sources/
    .deletingLastPathComponent() // the package root
    .appendingPathComponent(".build", isDirectory: true)
#else
package let debugOwnPackageBuildTree: URL? = nil
#endif
