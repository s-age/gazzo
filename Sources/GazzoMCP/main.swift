import Foundation
import Contract
import Infrastructure
import MCP
#if canImport(System)
import System
#else
@preconcurrency import SystemPackage
#endif

// GazzoMCP: the stdio MCP server every gazzo-spawned `claude -p` child talks
// to (via the per-session `--mcp-config` the CLI agent writes). A separate
// process that shares the `~/.gazzo` store with the GUI app through
// Infrastructure's file queues — no sockets, no kernel.
//
// stdout protection (stdio MCP vs. C library output): fd 1 carries JSON-RPC
// frames, and the in-process sd.cpp/ggml stack (Metal init banners, C-side
// printf) must never reach it. The FIRST statements below save the real
// stdout with `dup(1)` and repoint fd 1 at stderr with `dup2(2, 1)`; only
// the MCP transport (handed the saved descriptor at the bottom of this
// file) can write protocol bytes from then on — anything else that
// "prints" lands on stderr.
let savedStdout: Int32 = dup(1)
_ = dup2(2, 1)

// The tools:
// - `ask_permission` — Claude Code's `--permission-prompt-tool` target. The
//   call writes `permissions/requests/<uuid>.json`, the app's watcher raises
//   the dialog, and the user's verdict lands in
//   `permissions/responses/<uuid>.json`, which the awaiting handler consumes
//   and relays as the `{"behavior":"allow"|"deny",…}` JSON text Claude Code
//   expects. No response within the window → deny (fail closed) and withdraw
//   the request so the dialog drops it. One special case: a permission round
//   *about gazzo's own `ask_choice`* is auto-allowed without touching the
//   queue (see `askPermissionAutoAllows`) — otherwise every question would
//   cost two prompts.
// - `ask_choice` — called by the model to ask the user a multiple-choice
//   question. Same rendezvous on `choices/{requests,responses}`; the
//   selection comes back as `{"type":"choice","selected":…,"index":…}`. No
//   response within the window → an `isError` "timed out, no selection" text
//   (a question has no deny) and the request is withdrawn.
// - `generate_image` — called by the model to generate an image
//   with THIS process's own Stable Diffusion engine (SDEngine in-process;
//   weights resident, idle-unloaded). No GUI involvement: the cross-process
//   `~/.gazzo/imagegen/engine.lock` serializes concurrent sessions' engines,
//   outputs land at `~/.gazzo/images/<id>.png` + sidecar exactly as before
//   (the GUI's Artifact pane picks them up when it IS running). On success
//   the PNG comes back as image content (downscaled for the return when the
//   long side exceeds 1024 — the file stays full size) with the saved path
//   as text; failures/cancellations/timeouts are `isError` texts.

let environment = ProcessInfo.processInfo.environment

/// The shared store root: `GAZZO_ROOT` (set by the spawning app's mcp-config,
/// and by tests/harnesses) or the production default `~/.gazzo`.
let gazzoRoot: URL = {
    if let override = environment["GAZZO_ROOT"], !override.isEmpty {
        return URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".gazzo", isDirectory: true)
}()

/// Which gazzo session this server serves (one server per `claude` child) —
/// rides into every request for the dialog's session attribution. Absent when
/// something other than gazzo spawned us.
let sessionID = environment["GAZZO_SESSION_ID"]

let queue = makePermissionsRequester(root: gazzoRoot)
let choicesQueue = makeChoicesRequester(root: gazzoRoot)

/// The shared settings store (`settings.json`, same flock as the GUI): read
/// per `generate_image` call for the family overrides, and per idle-unload
/// arming for the lease — never snapshotted at boot (a boot-time read would
/// race the GUI's settings edits for this process's whole lifetime).
let settingsStore = makeSettingsStore(root: gazzoRoot)

/// The in-process image engine: weights stay resident here and are freed
/// after the idle-unload lease. The lease is a *provider* the engine
/// re-evaluates at every arming: settings.json's
/// `imageGen.idleUnloadSeconds` when set (zero/negative = disabled), else
/// the `GAZZO_IMAGEGEN_IDLE_UNLOAD_SEC` env knob (settings/env reads stay
/// HERE — Infrastructure never reads either, the
/// `resolveGenerateImageTimeout` pattern).
let imageGenEngine = makeImageGenEngine(
    root: gazzoRoot,
    idleUnloadProvider: { [settingsStore, environment] in
        generateImageIdleUnloadLease(
            settingsSeconds: (try? await settingsStore.load())?.imageGen.idleUnloadSeconds,
            environment: environment
        )
    }
)

/// The cross-process engine lock (`~/.gazzo/imagegen/engine.lock`) — held
/// from lazy model load through generation end, so N per-session servers
/// never overlap their Metal-heavy sections.
let imageGenEngineLock = makeImageGenEngineLock(root: gazzoRoot)

/// The generate_image end-to-end window — env-configurable
/// (`GAZZO_IMAGEGEN_TIMEOUT_SEC`); covers lock wait + model load +
/// generation, total elapsed.
let generateImageTimeout = resolveGenerateImageTimeout(environment: environment)

let server = Server(
    name: "gazzo",
    version: "0.1.0",
    capabilities: .init(tools: .init(listChanged: false))
)

await server.withMethodHandler(ListTools.self) { _ in
    ListTools.Result(tools: [
        askPermissionToolDefinition(), askChoiceToolDefinition(), generateImageToolDefinition(),
    ])
}

/// One `ask_permission` round. Dependencies arrive as parameters (not
/// top-level captures) so the function stays isolation-clean under Swift 6's
/// main-actor-bound top-level variables.
func handleAskPermission(
    _ params: CallTool.Parameters,
    queue: any PermissionsRequesting,
    sessionID: String?
) async -> CallTool.Result {
    let call: AskPermissionCall
    do {
        call = try AskPermissionCall(arguments: params.arguments ?? [:])
    } catch {
        return CallTool.Result(
            content: [.text(text: String(describing: error), annotations: nil, _meta: nil)],
            isError: true
        )
    }
    // gazzo's own ask_choice never earns a user-facing permission round —
    // the choice card IS the interaction; a confirmation in front of it
    // would double-prompt every question (see askPermissionAutoAllows).
    if askPermissionAutoAllows(toolName: call.toolName) {
        return CallTool.Result(content: [.text(
            text: askPermissionResultJSON(
                outcome: .responded(PermissionResponse(behavior: .allow)),
                inputJSON: call.inputJSON
            ),
            annotations: nil, _meta: nil
        )])
    }
    // Concurrent calls coexist: each mints its own request id (its file
    // basename), so N children — or N parallel tool calls — never collide.
    let request = PermissionRequest(
        id: UUID().uuidString,
        sessionID: sessionID,
        toolName: call.toolName,
        inputJSON: call.inputJSON,
        requestedAt: Date()
    )
    let outcome: PermissionResponseOutcome
    do {
        try await queue.submit(request)
        outcome = await queue.awaitResponse(
            id: request.id,
            timeout: askPermissionTimeout,
            pollInterval: askPermissionPollInterval
        )
    } catch {
        // The request never reached the queue — fail closed with the reason.
        return CallTool.Result(content: [.text(
            text: askPermissionDenyJSON(
                message: "gazzo permission queue unavailable: \(error.localizedDescription)"
            ),
            annotations: nil, _meta: nil
        )])
    }
    if outcome == .timedOut {
        // Nobody is waiting on this verdict anymore — pull the request so the
        // app's dialog drops it instead of prompting into the void.
        await queue.withdraw(id: request.id)
    }
    return CallTool.Result(content: [.text(
        text: askPermissionResultJSON(outcome: outcome, inputJSON: call.inputJSON),
        annotations: nil, _meta: nil
    )])
}

/// One `ask_choice` round — same parameterization rationale as above.
func handleAskChoice(
    _ params: CallTool.Parameters,
    choicesQueue: any ChoicesRequesting,
    sessionID: String?
) async -> CallTool.Result {
    let call: AskChoiceCall
    do {
        call = try AskChoiceCall(arguments: params.arguments ?? [:])
    } catch {
        // Invalid arguments are an isError text, never a protocol failure —
        // the model can fix its call and retry.
        return CallTool.Result(
            content: [.text(text: String(describing: error), annotations: nil, _meta: nil)],
            isError: true
        )
    }
    let request = ChoiceRequest(
        id: UUID().uuidString,
        sessionID: sessionID,
        question: call.question,
        choices: call.choices,
        requestedAt: Date()
    )
    let outcome: ChoiceResponseOutcome
    do {
        try await choicesQueue.submit(request)
        outcome = await choicesQueue.awaitResponse(
            id: request.id,
            timeout: askChoiceTimeout,
            pollInterval: askChoicePollInterval
        )
    } catch {
        // The request never reached the queue — report, don't invent an answer.
        return CallTool.Result(
            content: [.text(
                text: "gazzo choice queue unavailable: \(error.localizedDescription)",
                annotations: nil, _meta: nil
            )],
            isError: true
        )
    }
    if outcome == .timedOut {
        // Nobody is waiting on this selection anymore — pull the request so
        // the app's card drops it instead of asking into the void.
        await choicesQueue.withdraw(id: request.id)
    }
    let result = askChoiceResult(outcome: outcome, choices: call.choices)
    return CallTool.Result(
        content: [.text(text: result.text, annotations: nil, _meta: nil)],
        isError: result.isError ? true : nil
    )
}

/// One `generate_image` round — same parameterization rationale as above.
/// Decode here, read the settings snapshot (per call — the flock'd store is
/// the rendezvous with the GUI's settings tab, so family overrides apply to
/// the very next generation), then hand everything to the injected-engine
/// core (`runGenerateImage`): model resolution → normalize → engine lock →
/// lazy load → generate → drain to the terminal chunk, all in this process.
func handleGenerateImage(
    _ params: CallTool.Parameters,
    engine: any ImageGenProcessing,
    lock: any ImageGenEngineLocking,
    settingsStore: any SettingsStoring,
    environment: [String: String],
    sessionID: String?,
    timeout: TimeInterval
) async -> CallTool.Result {
    let call: GenerateImageCall
    do {
        call = try GenerateImageCall(arguments: params.arguments ?? [:])
    } catch {
        // Invalid arguments are an isError text, never a protocol failure —
        // the model can fix its call and retry.
        return CallTool.Result(
            content: [.text(text: String(describing: error), annotations: nil, _meta: nil)],
            isError: true
        )
    }
    // Unreadable settings degrade to the defaults (the store's own load
    // contract) — a broken settings.json must not block generation.
    let settings = (try? await settingsStore.load()) ?? GazzoSettings()
    return await runGenerateImage(
        call, engine: engine, lock: lock,
        environment: environment, settings: settings,
        sessionID: sessionID, timeout: timeout
    )
}

await server.withMethodHandler(CallTool.self) { [queue, choicesQueue, imageGenEngine, imageGenEngineLock, settingsStore, environment, sessionID, generateImageTimeout] params in
    switch params.name {
    case askPermissionToolName:
        return await handleAskPermission(params, queue: queue, sessionID: sessionID)
    case askChoiceToolName:
        return await handleAskChoice(params, choicesQueue: choicesQueue, sessionID: sessionID)
    case generateImageToolName:
        return await handleGenerateImage(
            params, engine: imageGenEngine, lock: imageGenEngineLock,
            settingsStore: settingsStore, environment: environment,
            sessionID: sessionID, timeout: generateImageTimeout
        )
    default:
        return CallTool.Result(
            content: [.text(text: "Unknown tool: \(params.name)", annotations: nil, _meta: nil)],
            isError: true
        )
    }
}

// The transport writes protocol frames to the REAL stdout saved at the top
// of this file — fd 1 itself now aliases stderr, so stray C-library printf
// can never corrupt JSON-RPC framing.
try await server.start(transport: StdioTransport(output: FileDescriptor(rawValue: savedStdout)))
await server.waitUntilCompleted()
