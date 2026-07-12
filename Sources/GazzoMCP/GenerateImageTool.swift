import Foundation
import Contract
import Infrastructure
import Compute
import MCP

// The generate_image tool — the engine runs in THIS process. `main.swift`
// builds one `SDEngine` (weights resident in-process, idle-unloaded after
// `GAZZO_IMAGEGEN_IDLE_UNLOAD_SEC`) plus the cross-process
// `~/.gazzo/imagegen/engine.lock`, and each call runs the whole job here —
// resolve the model, take the engine lock, lazy-load, generate, write
// `~/.gazzo/images/<id>.png` + sidecar (SDEngine's own temp+rename outputs
// — the GUI's Artifact pane picks them up via its kqueue watch), then
// return the PNG (downscaled for the return when the long side exceeds
// 1024; the file stays full size) plus the saved path as text. The GUI is
// not involved: `generate_image` works with gazzo closed.
//
// Factored around pure, unit-tested pieces exactly like
// `AskPermissionTool`/`AskChoiceTool`: the advertised schema, the argument
// decode, the env-knob resolutions and the model-resolution rule are all
// kernel-free and covered by `Tests/GazzoMCPTests`; `runGenerateImage` takes
// the engine/lock as injected existentials so the drain loop is testable
// against scripted actors.

/// The tool's stable name. With the server registered as `gazzo` in the
/// mcp-config, the model addresses it as `mcp__gazzo__generate_image`.
package let generateImageToolName = "generate_image"

/// The default end-to-end window: 10 minutes — generation is minutes-long on
/// consumer hardware, and the window also covers the engine-lock wait
/// (another session generating) and a cold model load. Total elapsed time is
/// the one arbiter.
package let generateImageDefaultTimeout: TimeInterval = 600

/// The env-configurable window's hard cap — a sanity bound: one hour
/// comfortably covers a cold multi-minute model load plus a large
/// generation, while still preventing a typo'd value from parking a tool
/// call for days.
package let generateImageMaxTimeout: TimeInterval = 3600

/// Resolve the end-to-end window from the environment —
/// `GAZZO_IMAGEGEN_TIMEOUT_SEC`, clamped to 30…`generateImageMaxTimeout` so
/// a typo can neither spin-fail instantly nor park a call for days.
package func resolveGenerateImageTimeout(environment: [String: String]) -> TimeInterval {
    guard let raw = environment["GAZZO_IMAGEGEN_TIMEOUT_SEC"], let seconds = TimeInterval(raw)
    else { return generateImageDefaultTimeout }
    return min(max(seconds, 30), generateImageMaxTimeout)
}

/// The default idle-unload lease: 5 minutes after the last generation the
/// resident model is freed (the `GAZZO_IMAGEGEN_IDLE_UNLOAD_SEC` default).
package let generateImageDefaultIdleUnload: TimeInterval = 300

/// Resolve the idle-unload lease from the environment —
/// `GAZZO_IMAGEGEN_IDLE_UNLOAD_SEC`. Unset/unparseable → the 300 s default;
/// zero or negative → `nil` (idle unload disabled — the model stays resident
/// for the process's lifetime).
package func resolveGenerateImageIdleUnload(environment: [String: String]) -> TimeInterval? {
    guard let raw = environment["GAZZO_IMAGEGEN_IDLE_UNLOAD_SEC"], let seconds = TimeInterval(raw)
    else { return generateImageDefaultIdleUnload }
    return seconds > 0 ? seconds : nil
}

/// The idle-unload lease's full ladder: `settingsSeconds` is
/// `GazzoSettings.imageGen.idleUnloadSeconds`
/// as read *at evaluation time* (the engine's provider closure re-reads
/// settings.json per arming, so GUI changes reach a running server). A set
/// value wins — positive as the lease, zero/negative as "disabled" (`nil`);
/// only an *absent* setting falls back to the env knob
/// (`resolveGenerateImageIdleUnload`).
package func generateImageIdleUnloadLease(
    settingsSeconds: Double?, environment: [String: String]
) -> TimeInterval? {
    if let settingsSeconds {
        return settingsSeconds > 0 ? settingsSeconds : nil
    }
    return resolveGenerateImageIdleUnload(environment: environment)
}

/// The tool definition advertised in `tools/list`. The optional fields
/// mirror `GenRequestDraft`'s optionals — defaults live in
/// `Compute.ImageGen.normalize` (per model family), so the description
/// states the family table without duplicating the clamp rules.
package func generateImageToolDefinition() -> Tool {
    Tool(
        name: generateImageToolName,
        description: "Generate an image locally with a Stable Diffusion / FLUX.1 model from ~/.gazzo/models. "
            + "Blocks until the image is ready (typically tens of seconds to minutes; the first call "
            + "also loads the model). Returns the image plus the absolute path of the saved full-size PNG. "
            + "Runs entirely in this MCP server — the gazzo app does not need to be running.",
        inputSchema: [
            "type": "object",
            "properties": .object([
                "prompt": .object([
                    "type": "string",
                    "description": "The image prompt.",
                ]),
                "negative_prompt": .object([
                    "type": "string",
                    "description": .string(
                        "What to avoid in the image (optional). Note: has no effect at cfg 1.0 — "
                            + "the FLUX default; on a FLUX model pass cfg > 1.0 alongside it."
                    ),
                ]),
                "model": .object([
                    "type": "string",
                    "description": .string(
                        "Model file name under ~/.gazzo/models, or a FLUX model directory name there "
                            + "(a subdirectory holding one diffusion gguf/safetensors plus ae.*, clip_l*, "
                            + "t5xxl* companions). Optional; defaults to gazzo's settings default model "
                            + "(imagegen tab), then the GAZZO_IMAGEGEN_MODEL environment variable, or the "
                            + "only installed model."
                    ),
                ]),
                "width": .object([
                    "type": "integer",
                    "description": "Image width in pixels (optional; default 512, rounded to a multiple of 64, 256-2048).",
                ]),
                "height": .object([
                    "type": "integer",
                    "description": "Image height in pixels (optional; default 512, rounded to a multiple of 64, 256-2048).",
                ]),
                "steps": .object([
                    "type": "integer",
                    "description": .string(
                        "Sampler steps (optional; 1-150; default depends on the model family — "
                            + "sd: 20, flux-dev: 28, flux-schnell: 4)."
                    ),
                ]),
                "seed": .object([
                    "type": "integer",
                    "description": "Random seed for reproducibility (optional; default randomized).",
                ]),
                "cfg": .object([
                    "type": "number",
                    "description": .string(
                        "Classifier-free guidance scale (optional; 1-30; default depends on the model "
                            + "family — sd: 7.0, flux-dev/flux-schnell: 1.0). FLUX models are "
                            + "guidance-distilled: raising cfg above 1.0 enables negative_prompt but "
                            + "roughly doubles the generation time."
                    ),
                ]),
                "distilled_guidance": .object([
                    "type": "number",
                    "description": .string(
                        "Distilled-guidance strength for FLUX.1-dev (optional; 0-30; default 3.5 on "
                            + "flux-dev). Ignored by sd and flux-schnell models."
                    ),
                ]),
            ]),
            "required": .array([.string("prompt")]),
        ]
    )
}

/// A malformed `tools/call` — surfaced to the model as an `isError` text
/// result (never a protocol failure), so the model can fix its arguments
/// and retry.
package struct GenerateImageArgumentError: Error, CustomStringConvertible {
    package let description: String

    package init(_ description: String) {
        self.description = description
    }
}

/// One decoded `generate_image` call. Only the prompt is validated (required,
/// non-empty) — numeric fields pass through as-is; `Compute.ImageGen.normalize`
/// owns the clamp/rounding rules, so garbage numbers become clamped values
/// there rather than argument errors here.
package struct GenerateImageCall: Sendable, Equatable {
    package let prompt: String
    package let negativePrompt: String?
    package let model: String?
    package let width: Int?
    package let height: Int?
    package let steps: Int?
    package let seed: Int64?
    package let cfg: Double?
    package let distilledGuidance: Double?

    package init(arguments: [String: Value]) throws {
        guard let prompt = arguments["prompt"]?.stringValue,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw GenerateImageArgumentError("generate_image requires a non-empty string prompt argument")
        }
        // JSON "number" arrives as `.double` OR `.int` (a model sending
        // `"cfg": 2` means 2.0) — accept both spellings.
        func number(_ value: Value?) -> Double? {
            value.flatMap { $0.doubleValue ?? $0.intValue.map(Double.init) }
        }
        self.prompt = prompt
        negativePrompt = arguments["negative_prompt"]?.stringValue
        model = arguments["model"]?.stringValue
        width = arguments["width"]?.intValue
        height = arguments["height"]?.intValue
        steps = arguments["steps"]?.intValue
        seed = arguments["seed"]?.intValue.map(Int64.init)
        cfg = number(arguments["cfg"])
        distilledGuidance = number(arguments["distilled_guidance"])
    }
}

// MARK: - Model resolution (the new precheck: "can a model be resolved?")

/// The model-resolution verdict — a `ModelRef` to lazy-load, or the
/// actionable `isError` text (always naming the available models).
package enum GenerateImageModelResolution: Sendable, Equatable {
    case resolved(ModelRef)
    case unresolved(message: String)
}

/// Resolve which model this call generates with. Pure — the catalog arrives
/// already listed. Resolution order:
/// 1. the call's `model` argument;
/// 2. `GazzoSettings.imageGen.defaultModel` (`settingsDefault`);
/// 3. the `GAZZO_IMAGEGEN_MODEL` environment variable;
/// 4. the *only* model under `~/.gazzo/models`;
/// 5. otherwise unresolved — the message lists what IS available.
/// A named model matches by file name or absolute path, exact — and, for a
/// multi-component (FLUX) spec, by its model *directory*'s name or path too
/// (`fileName` is the diffusion component's basename, but the user installed
/// — and thinks in — the directory).
///
/// A rung that names a model the catalog doesn't have is a dead end, never a
/// silent fall-through to the next rung — a mistyped tool argument, a stale
/// settings default, and an unset env variable are three different mistakes,
/// so each earns its own actionable message naming which rung misfired
/// (masking a settings typo behind a coincidentally-matching env value, or
/// vice versa, would hide a configuration error rather than surface it).
package func resolveGenerateImageModel(
    requested: String?, settingsDefault: String? = nil, envModel: String?, available: [ModelRef]
) -> GenerateImageModelResolution {
    func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }
    /// Every spelling that addresses `ref`: file name, absolute path, and —
    /// for a directory-shaped (non-.sd) spec — the containing directory's
    /// basename/path (which for an *incomplete* spec is `path`/`fileName`
    /// itself, so the aliases coincide harmlessly).
    func matches(_ ref: ModelRef, _ wanted: String) -> Bool {
        if ref.fileName == wanted || ref.path == wanted { return true }
        guard ref.family != .sd else { return false }
        let directory = URL(fileURLWithPath: ref.path).deletingLastPathComponent()
        return directory.lastPathComponent == wanted || directory.path == wanted
    }
    let catalog = available.isEmpty
        ? "no models are installed under ~/.gazzo/models"
        : "available models: \(available.map(\.fileName).joined(separator: ", "))"
    if let wanted = nonEmpty(requested) {
        if let hit = available.first(where: { matches($0, wanted) }) {
            return .resolved(hit)
        }
        return .unresolved(message: "generate_image: model \"\(wanted)\" not found — \(catalog).")
    }
    if let wanted = nonEmpty(settingsDefault) {
        if let hit = available.first(where: { matches($0, wanted) }) {
            return .resolved(hit)
        }
        return .unresolved(message: "generate_image: settings default model \"\(wanted)\" not found "
            + "— \(catalog).")
    }
    if let wanted = nonEmpty(envModel) {
        if let hit = available.first(where: { matches($0, wanted) }) {
            return .resolved(hit)
        }
        return .unresolved(message: "generate_image: model \"\(wanted)\" not found — \(catalog).")
    }
    switch available.count {
    case 0:
        return .unresolved(message: "generate_image: \(catalog) — download a gguf/safetensors "
            + "model into ~/.gazzo/models and retry.")
    case 1:
        return .resolved(available[0])
    default:
        return .unresolved(message: "generate_image: several models are installed — pass the "
            + "model parameter, set a default model in gazzo's settings, or set "
            + "GAZZO_IMAGEGEN_MODEL; \(catalog).")
    }
}

// MARK: - The negative-prompt × distilled-cfg gate

/// The one request shape sd.cpp silently swallows: a FLUX family running at
/// cfg 1.0 skips the unconditional pass entirely, so a non-empty negative
/// prompt does nothing. Silent ignore is forbidden — return the actionable
/// `isError` text instead (`nil` = no conflict, generate). Judged on the
/// *normalized* `GenRequest` + resolved family: only after the draft has
/// been folded with the settings override and the family constants is
/// "effective cfg" real (a draft-side check would misread, e.g., a settings
/// override raising flux cfg to 2.0).
package func generateImageNegativePromptConflict(
    request: GenRequest, family: ImageModelFamily
) -> String? {
    guard family != .sd, !request.negativePrompt.isEmpty, request.cfg == 1.0 else { return nil }
    return "generate_image: negative_prompt has no effect at cfg 1.0 — \(family.rawValue) models "
        + "are guidance-distilled and skip the unconditional pass there. Pass cfg above 1.0 "
        + "(e.g. 2.0; roughly doubles the generation time) to enable it, or drop negative_prompt."
}

// MARK: - The in-process generation run

/// One `generate_image` end to end, engine in-process. `settings` is the
/// caller's read-at-call snapshot of `GazzoSettings` (the handler loads the
/// flock-guarded store per call, so GUI edits apply to the very next
/// generation): its `imageGen.familyOverrides` rung rides into `normalize`.
/// The `timeout` window covers the WHOLE call — engine-lock wait (another
/// session generating), lazy model load, and the generation itself — total
/// elapsed is the one arbiter. On a generation-phase timeout,
/// `SDEngine.cancelGeneration` is fired and the error returns only after the
/// engine's terminal chunk (the worker thread has exited and the lock is
/// released, guaranteeing cancellation completes before the call returns).
package func runGenerateImage(
    _ call: GenerateImageCall,
    engine: any ImageGenProcessing,
    lock: any ImageGenEngineLocking,
    environment: [String: String],
    settings: GazzoSettings = GazzoSettings(),
    sessionID: String?,
    timeout: TimeInterval
) async -> CallTool.Result {
    // Precheck: can a model be resolved? (The engine runs in this process,
    // so there is nothing else to check.)
    let available = (try? await engine.listModels()) ?? []
    let model: ModelRef
    switch resolveGenerateImageModel(
        requested: call.model, settingsDefault: settings.imageGen.defaultModel,
        envModel: environment["GAZZO_IMAGEGEN_MODEL"], available: available
    ) {
    case .unresolved(let message):
        return generateImageErrorResult(message)
    case .resolved(let ref):
        model = ref
    }

    // Normalize BEFORE the lock (pure — no reason to hold the engine for
    // it): the resolved model's family selects the defaults table, the
    // settings snapshot supplies the middle override rung, and the fallback
    // seed is minted here so Compute stays deterministic.
    let request = ImageGenCompute().normalize(NormalizeGenRequestComputePayload(
        draft: GenRequestDraft(
            prompt: call.prompt,
            negativePrompt: call.negativePrompt ?? "",
            width: call.width,
            height: call.height,
            steps: call.steps,
            seed: call.seed,
            cfg: call.cfg,
            distilledGuidance: call.distilledGuidance
        ),
        fallbackSeed: Int64.random(in: 0...Int64(UInt32.max)),
        family: model.family,
        settingsOverride: settings.imageGen.familyOverrides[model.family] ?? ImageGenFamilyOverride()
    ))
    // The FLUX negative-prompt gate — on the *effective* request, before any
    // lock/load work is spent on a generation that would silently ignore it.
    if let conflict = generateImageNegativePromptConflict(request: request, family: model.family) {
        return generateImageErrorResult(conflict)
    }

    let deadline = Date(timeIntervalSinceNow: timeout)
    // The cross-process engine lock — held from lazy load through generation
    // end. A deadline miss here is the tool timeout's verdict, not an error
    // of the lock's.
    do {
        guard try await lock.acquire(until: deadline) else {
            return generateImageErrorResult(
                "generate_image timed out after \(Int(timeout))s waiting for the image engine lock "
                    + "— another session is loading or generating; try again later."
            )
        }
    } catch {
        return generateImageErrorResult(
            "generate_image was cancelled while waiting for the image engine lock — no image was generated."
        )
    }
    let result: CallTool.Result
    do {
        result = try await generateHoldingEngineLock(
            request: request, model: model, engine: engine,
            sessionID: sessionID, deadline: deadline, timeout: timeout
        )
    } catch {
        // Contract's DescribedError bridges description →
        // localizedDescription, so this reads the real message.
        result = generateImageErrorResult("generate_image failed: \(error.localizedDescription)")
    }
    await lock.release()
    return result
}

/// The lock-held section: lazy load ▶ start ▶ drain to the terminal chunk ▶
/// compose the result (the request arrives already normalized — pure work
/// happened before the lock). Throws only for engine-level failures (spec /
/// load errors, the stub's `ImageGenUnavailableError`) — the caller
/// translates those into an `isError` text and releases the lock.
private func generateHoldingEngineLock(
    request: GenRequest,
    model: ModelRef,
    engine: any ImageGenProcessing,
    sessionID: String?,
    deadline: Date,
    timeout: TimeInterval
) async throws -> CallTool.Result {
    // Lazy load — a no-op when the same model is already resident
    // (`ImageGenProcessing.loadModel`'s idempotence contract); a different
    // model switches via unload→load inside the engine. An incomplete FLUX
    // directory fails HERE with the named `ImageGenModelSpecError`, whose
    // message the caller relays as the actionable isError text.
    logGenerateImage("ensuring model loaded: \(model.fileName)")
    try await engine.loadModel(model)
    guard Date() < deadline else {
        return generateImageErrorResult(
            "generate_image timed out after \(Int(timeout))s — the model load consumed the whole "
                + "window before generation could start; retry (the model is now resident), or raise "
                + "GAZZO_IMAGEGEN_TIMEOUT_SEC."
        )
    }

    let jobID = UUID().uuidString
    try await engine.startGeneration(StartGenerationPayload(
        jobID: jobID, request: request, origin: .mcp, originSessionID: sessionID
    ))

    // The timeout watchdog: `nextEvent` parks until the engine speaks, so
    // the deadline must be enforced from the side — flipping sd.cpp's cancel
    // flag makes the run surface as a `.cancelled` terminal chunk, which the
    // drain below still waits for (cancel completes before we return).
    let watchdog = Task {
        let remaining = deadline.timeIntervalSinceNow
        if remaining > 0 {
            try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
        }
        try? await engine.cancelGeneration()
    }
    defer { watchdog.cancel() }

    // The drain loop (the former GenLoop, MCP-side): progress chunks go to
    // stderr only (v1), the terminal chunk ends the read.
    while true {
        let chunk = try await engine.nextEvent(jobID)
        switch chunk {
        case .progress(let progress):
            logGenerateImage(
                "job \(jobID) step \(progress.step)/\(progress.steps) "
                    + "(\(String(format: "%.1f", progress.elapsedSeconds))s)"
            )
        case .finished(let genResult):
            return generateImageSuccessResult(genResult, jobID: jobID)
        case .failed(let reason):
            return generateImageErrorResult("generate_image failed: \(reason)")
        case .cancelled:
            if Date() >= deadline {
                return generateImageErrorResult(
                    "generate_image timed out after \(Int(timeout))s — the generation was cancelled "
                        + "and no image was produced. Try fewer steps / a smaller size, or raise "
                        + "GAZZO_IMAGEGEN_TIMEOUT_SEC."
                )
            }
            return generateImageErrorResult(
                "generate_image was cancelled — no image was generated."
            )
        }
    }
}

/// Success: the terminal result names the full-size PNG on disk. The image
/// content is downscaled for the return only (long side ≤ 1024 —
/// context-bloat protection); the file keeps its full resolution, and the
/// text block carries its path.
private func generateImageSuccessResult(_ result: GenResult, jobID: String) -> CallTool.Result {
    guard let pngData = try? Data(contentsOf: URL(fileURLWithPath: result.imagePath)) else {
        return generateImageErrorResult(
            "generate_image finished but the saved image file could not be read back "
                + "— check ~/.gazzo/images for \(jobID).png."
        )
    }
    let returnData = imageReturnPNGData(pngData)
    return CallTool.Result(content: [
        .image(
            data: returnData.base64EncodedString(),
            mimeType: "image/png",
            annotations: nil, _meta: nil
        ),
        .text(
            text: "Saved full-size image to \(result.imagePath) "
                + "(model: \(result.model), \(String(format: "%.1f", result.durationSeconds))s).",
            annotations: nil, _meta: nil
        ),
    ])
}

private func generateImageErrorResult(_ text: String) -> CallTool.Result {
    CallTool.Result(
        content: [.text(text: text, annotations: nil, _meta: nil)],
        isError: true
    )
}

/// Progress and lifecycle notes go to stderr — NEVER stdout, which carries
/// JSON-RPC frames (and is dup2-redirected to stderr at boot anyway; this
/// keeps intent explicit).
private func logGenerateImage(_ message: String) {
    FileHandle.standardError.write(Data("gazzo generate_image: \(message)\n".utf8))
}
