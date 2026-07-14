import AppKit
import SwiftUI
import Kernel
import Contract
import Infrastructure
import Circuit
import Driver
import Presentation
#if DEBUG
// The kernel's dev tooling: monitor + wiring graph (KernelDebugUI, Kernel-only
// dependency). The impl-location resolver is NOT the in-process swift-syntax
// one (`KernelDebugUISyntaxTools`) — that target statically links swift-syntax,
// whose DWARF ballooned lldb-rpc-server in the debugged binary. Instead the
// graph reads impl sites from the pre-generated architecture index
// (`makeIndexBackedImplResolver`, backed by `gazzo-introspect`'s out-of-process
// scan), so the app links no swift-syntax. `KernelIntrospect` (the pure,
// swift-syntax-free index model) is what decodes that index.
import KernelDebugUI
#endif

/// Promotes the process to a foreground GUI app at launch, and — arch-app's
/// quit-cleanup fold-in — cancels every running session `Task` on quit so
/// `ClaudeCLIAgent` reaps its child processes before the app process exits.
///
/// Running the SwiftPM executable directly (e.g. `swift run`) produces an
/// *unbundled* process with no Info.plist, so AppKit leaves it as a background
/// tool and the window never appears. Forcing `.regular` activation makes the
/// window show; harmless in a bundled `.app` (already `.regular`).
///
/// The cancellation hook lives here (an `NSApplicationDelegate` method) rather
/// than a SwiftUI `.onDisappear`/scene-phase observer: quitting the app does
/// not reliably run a root view's `onDisappear` before process teardown, while
/// `applicationWillTerminate` is AppKit's dedicated "about to quit" signal.
/// `GazzoApp.init` wires `onWillTerminate` once `sessions` exists — this class
/// only knows "call the closure", never `SessionsViewModel` itself, keeping
/// the wiring App-side per arch-app ("App is the only ring that can see both
/// sides").
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var onWillTerminate: (() -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }
}

@main
struct GazzoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let kernel: Kernel
    // View models are constructed once here (not inline in `body`, which SwiftUI
    // may re-evaluate) so their identity — and UI-local state — survives across
    // re-renders, and so `appDelegate.onWillTerminate` below can reach `sessions`.
    private let sessions: SessionsViewModel
    private let spy: SpyViewModel
    private let conversation: ConversationViewModel
    private let globalError: GlobalErrorViewModel
    private let permissions: PermissionsViewModel
    private let choices: ChoicesViewModel
    private let search: CatalogSearchViewModel
    private let settings: SettingsViewModel
    private let artifact: ArtifactViewModel
    private let timeTravel: TimeTravelViewModel
    /// The permissions request-queue watcher — held here so the VFS monitor
    /// lives as long as the app (its debounced callback dispatches
    /// `Circuit.Permissions.ingest`; wired below, App being the only ring
    /// that sees both the watcher and the bus).
    private let permissionsWatcher: any QueueWatching
    /// The choices request-queue watcher — same lifetime rationale; its
    /// callback dispatches `Circuit.Choices.ingest`.
    private let choicesWatcher: any QueueWatching

    init() {
        do {
            // 1. Storage roots. `~/.gazzo` (managed sessions; created if absent)
            // and the Claude Code home (`~/.claude/projects`, read-only — never
            // created) are resolved here — nowhere else knows absolute paths.
            // The Infrastructure actors are built via the `package` factories.
            let home = FileManager.default.homeDirectoryForCurrentUser
            let gazzoRoot = home.appendingPathComponent(".gazzo", isDirectory: true)
            try FileManager.default.createDirectory(at: gazzoRoot, withIntermediateDirectories: true)
            let claudeProjectsRoot = home
                .appendingPathComponent(".claude", isDirectory: true)
                .appendingPathComponent("projects", isDirectory: true)

            // The GUI permission-prompt wiring: resolve the GazzoMCP server
            // binary (`GAZZO_MCP_PATH` env → sibling of this executable →
            // the executable's own `.build` tree — see
            // `resolveGazzoMCPServerBinary`). Unresolvable is never a boot
            // failure — sessions must still start — but it must never be
            // *silent* either (`swift run gazzo` builds only the `gazzo`
            // product, so a missing server is the common dev pitfall): the
            // hint below is seeded into `PermissionsState` and rendered as a
            // persistent warning above the composer.
            let permissionPromptPlan = resolveGazzoMCPServerBinary().map {
                PermissionPromptLaunchPlan(serverBinary: $0, gazzoRoot: gazzoRoot)
            }
            let promptToolUnavailableHint: String? = permissionPromptPlan == nil
                ? "The permission-prompt tool (GazzoMCP) was not found — sessions will run without "
                    + "permission prompts, and permission-requiring actions are auto-denied. Run "
                    + "`swift build --product GazzoMCP` (or a full `swift build`) and relaunch gazzo. "
                    + "A build in another location can be pointed to via the GAZZO_MCP_PATH environment variable."
                : nil

            // 2. Allocate the named containers of the typed, observable state
            // region — one `allocate` per *app* state type. The kernel-owned
            // states (`KernelErrorState`, and in DEBUG the monitor states) are
            // seeded by `build()` itself. `PermissionsState` is seeded with
            // the boot-time permission-prompt availability verdict (above) —
            // App is the only ring that resolves binaries, and allocation is
            // its one sanctioned buffer write.
            let bufferBuilder = BufferBuilder()
            bufferBuilder.allocate(SpyState())
            bufferBuilder.allocate(SessionsState())
            bufferBuilder.allocate(ConversationState())
            bufferBuilder.allocate(ActiveRunsState())
            bufferBuilder.allocate(WatchHandlesState())
            bufferBuilder.allocate(PermissionsState(promptToolUnavailableHint: promptToolUnavailableHint))
            bufferBuilder.allocate(ChoicesState())
            bufferBuilder.allocate(SearchState())
            bufferBuilder.allocate(SettingsState())
            bufferBuilder.allocate(FileMentionState())
            bufferBuilder.allocate(SubagentsState())
            bufferBuilder.allocate(ArtifactsState())
            bufferBuilder.allocate(ModelDownloadState())
            bufferBuilder.allocate(ImageModelsState())
            bufferBuilder.allocate(TurnImagesState())

            // 3. Bind every device onto the bus via the Driver gateway. The
            // Infrastructure actors (runtime deps: store roots, process
            // environment) are passed in; pure Compute/Circuit devices default
            // inside the gateway (swappable by parameter).

            let builder = KernelBuilder()
            wireAllDrivers(
                into: builder,
                historyStore: makeHistoryStore(projectsRoot: claudeProjectsRoot),
                sessionStore: makeSessionStore(root: gazzoRoot),
                agent: makeCLIAgent(permissionPrompt: permissionPromptPlan),
                permissionsStore: makePermissionsStore(root: gazzoRoot),
                choicesStore: makeChoicesStore(root: gazzoRoot),
                settingsStore: makeSettingsStore(root: gazzoRoot),
                fileListing: makeFileListing(),
                subagentStore: makeSubagentStore(projectsRoot: claudeProjectsRoot),
                // The image-generation engine. Generation lives in the
                // GazzoMCP process — this GUI instance stays wired for the
                // port surface but nothing drives it (no model is ever
                // loaded here), so it costs one dormant actor. The GUI is a
                // viewer: the Artifact pane watches ~/.gazzo/images for what
                // GazzoMCP writes.
                imageGen: makeImageGenEngine(root: gazzoRoot),
                // The Artifact browser's I/O device — reads/deletes
                // ~/.gazzo/images/<id>.png + sidecar pairs SDEngine writes,
                // plus the directory's kqueue watch.
                artifactStore: makeArtifactStore(root: gazzoRoot),
                // The image-model preset downloader — fetches the settings
                // imagegen tab's FLUX.1-schnell preset into ~/.gazzo/models
                // via a hidden staging directory.
                modelDownloader: makeModelDownloader(root: gazzoRoot),
                // The `.base64` turn-image disk cache: bytes are passed
                // across the bus as file paths, not raw data. Materialized
                // bytes land under ~/.gazzo/turn-image-cache/<sessionID>/,
                // swept on session delete.
                turnImageCacheStore: makeTurnImageCacheStore(root: gazzoRoot)
            )

            // 4. Build-then-freeze. The sinks are framework defaults (failures
            // render into `KernelErrorState`, traces into `TraceState`); inject
            // `onError`/`onTrace` only to deviate. `snapshotStates` is the state
            // side of time-travel — a new app state type is added *once*, here.
            kernel = builder.build(
                buffer: bufferBuilder.build(),
                snapshotStates: [
                    SpyState.self, SessionsState.self, ConversationState.self,
                    ActiveRunsState.self, WatchHandlesState.self, PermissionsState.self, ChoicesState.self,
                    SearchState.self, SettingsState.self, FileMentionState.self, SubagentsState.self,
                    ArtifactsState.self, ModelDownloadState.self, ImageModelsState.self,
                    TurnImagesState.self, KernelErrorState.self,
                ]
            )

            // 5. Boot-time hydration: load the on-disk managed-session store
            // into SessionsState (the Sessions pane and the spy's managed
            // exclusion both read it), and ingest the permissions queue (its
            // leading sweep doubles as the startup stale-file sweep).
            // Fire-and-forget — the pipelines write the buffer; failures
            // surface via the error sink.
            kernel.dispatch(Callable.Circuit.Sessions.hydrate, ())
            kernel.dispatch(Callable.Circuit.Permissions.ingest, ())
            kernel.dispatch(Callable.Circuit.Choices.ingest, ())
            // Settings hydration: the same fire-and-forget dispatch as the
            // three sagas above. `SettingsState` starts at its allocated
            // defaults (`GazzoSettings()`), so hydration order among these
            // four is not load-bearing. Effectively infallible besides — the
            // store falls back to `GazzoSettings()` on a missing/undecodable
            // file — so a load failure safely leaves the allocated defaults
            // in place either way.
            kernel.dispatch(Callable.Circuit.Settings.load, ())

            // 5b. The queue FS watchers (one per file queue): the GazzoMCP
            // server writing a request (or withdrawing one) re-ingests that
            // queue into its buffer state, which raises/advances the prompt.
            // App is the only ring that may see both the Infrastructure
            // watchers and the bus — the closures are the entire coupling.
            let permissionsWatcher = makePermissionsWatcher(root: gazzoRoot)
            self.permissionsWatcher = permissionsWatcher
            let watcherKernel = kernel
            permissionsWatcher.start {
                watcherKernel.dispatch(Callable.Circuit.Permissions.ingest, ())
            }
            let choicesWatcher = makeChoicesWatcher(root: gazzoRoot)
            self.choicesWatcher = choicesWatcher
            choicesWatcher.start {
                watcherKernel.dispatch(Callable.Circuit.Choices.ingest, ())
            }

            // 6. View models — the kernel is their only injected dependency.
            // The composer itself is not built here: every "+" (new-session)
            // pane gets its own independent `ComposerViewModel` from
            // `SessionsViewModel.startComposer(for:)`, built with the same
            // settings-driven provider-closure seam as `modelCatalog` below
            // — the *resume* composers remain per-session, from
            // `SessionsViewModel.composer(for:)`. `modelCatalog` is still
            // built here for `ConversationViewModel`, which is unrelated to
            // how composers are split per pane.
            let catalogKernel = kernel
            let modelCatalog: @MainActor () -> ModelCatalog.Lineup = {
                ModelCatalog.effective(catalogKernel.buffer.read(SettingsState.self).settings)
            }
            let sessions = SessionsViewModel(kernel: kernel)
            self.sessions = sessions
            self.spy = SpyViewModel(kernel: kernel)
            self.conversation = ConversationViewModel(kernel: kernel, modelCatalog: modelCatalog)
            self.globalError = GlobalErrorViewModel(kernel: kernel)
            self.permissions = PermissionsViewModel(kernel: kernel)
            self.choices = ChoicesViewModel(kernel: kernel)
            self.search = CatalogSearchViewModel(kernel: kernel)
            self.settings = SettingsViewModel(kernel: kernel)
            let artifact = ArtifactViewModel(kernel: kernel)
            self.artifact = artifact
            self.timeTravel = TimeTravelViewModel(kernel: kernel)

            // 7. Quit-cleanup fold-in (arch-app): cancel every running session
            // Task so ClaudeCLIAgent reaps its child processes before the app
            // process exits. Wired last, once `sessions` exists.
            appDelegate.onWillTerminate = { [sessions, artifact] in
                sessions.cancelAllRuns()
                sessions.cancelAllWatches()
                // The Artifact pane's images-directory watch: cancelling
                // resolves the parked nextChange wait as .stopped.
                artifact.cancelWatch()
            }
        } catch {
            fatalError("Initialization failed: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView(
                sessions: sessions, spy: spy, conversation: conversation,
                error: globalError, permissions: permissions,
                choices: choices, search: search,
                artifact: artifact, timeTravel: timeTravel
            )
        }
        .commands {
            // The Sessions menu (Hide Thoughts/Hide Tool Use) —
            // Presentation-side (`SessionsMenuCommands`), App only mounts it.
            // Mounted before the DEBUG menu so it sits next to View in the
            // menu bar; always active, Release included.
            SessionsMenuCommands()
            #if DEBUG
            CommandMenu("Debug") {
                Button("Toggle Kernel Monitor") {
                    KernelMonitorWindow.toggle(kernel: kernel)
                }
                .keyboardShortcut("m", modifiers: [.command, .option])
                Button("Toggle Wiring Graph") {
                    // Introspect the real Circuit pipes here (App is the
                    // composition root that can see Circuit) and inject the
                    // derived shape — already in the kernel's canonical carrier
                    // (`[PipeDescriptor]`), so no mapping. The conventions
                    // bundle: style defaults match this repo's layers; the
                    // impl-jump resolver reads sites from the pre-generated
                    // `.claude/introspect/index.json` (see
                    // `makeIndexBackedImplResolver`) rather than parsing
                    // swift-syntax in-process — no swift-syntax link in the app.
                    WiringGraphWindow.toggle(
                        pipelines: circuitWiringIntrospection(),
                        configuration: WiringGraphConfiguration(
                            resolveImplLocation: makeIndexBackedImplResolver()
                        )
                    )
                }
                .keyboardShortcut("w", modifiers: [.command, .option])
            }
            #endif
        }
        // The settings window: a standard macOS Settings scene (⌘, and the
        // toolbar gear), Presentation-side (`SettingsView`, a four-tab
        // TabView — models / tools / prompt / display) — App only mounts it.
        Settings {
            SettingsView(model: settings)
        }
    }
}
