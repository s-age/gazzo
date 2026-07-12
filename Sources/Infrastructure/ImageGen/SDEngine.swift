import Foundation
import Contract
#if canImport(CStableDiffusion)
import CStableDiffusion
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#endif

// MARK: - SDEngine — the stable-diffusion.cpp device
//
// The one owner of the `sd_ctx_t*`. Everything C stays inside this file
// (plus the family→params seam in `ModelFamily.swift`): the context pointer,
// the raw RGB buffers, the Unmanaged callback trampolines (the pattern
// sd-spike proved). Only `Contract` value types leave. Companions in this
// directory: `GenEventQueue` (the worker↔drain rendezvous),
// `ImageModelCatalog` (disk convention — family detection + component
// resolution, alive in the stub build too), `ModelFamily` (the
// `sd_ctx_params_t` weight-path fill, `#if`-guarded with the C API).
//
// Two variants behind `#if canImport(CStableDiffusion)`:
// - the real actor (this machine — `scripts/build-sdcpp.sh` has produced the
//   static libs, so Package.swift declared the CStableDiffusion target);
// - a stub that still lists `~/.gazzo/models` but throws
//   `ImageGenUnavailableError` for load/generate — a fresh clone stays
//   `swift build`-green and the GUI's model card explains what is missing.
//
// Threading model: `generate_image` and `new_sd_ctx` are synchronous,
// seconds-to-minutes blocking calls — each runs on its own dedicated
// `Thread` (never a cooperative-pool thread; the AsyncBytes starvation
// lesson) and reports back through a continuation (load) or the per-job
// event queue (generate). The actor itself never blocks, so `cancelGeneration`
// and `nextEvent` stay responsive mid-run. Strictly serial: ONE generation at
// a time (`sd_set_progress_callback` is process-global — single-engine
// assumption, held by Wiring's single instance).

#if canImport(CStableDiffusion)

// MARK: - C-side support types

/// Carries the context pointer across a `Thread` boundary. `@unchecked
/// Sendable`: the actor guarantees the pointer outlives the worker (unload is
/// refused while generating) and only one worker exists at a time.
private struct SDContextBox: @unchecked Sendable {
    let ptr: OpaquePointer
}

/// Receives the process-global progress callback and relays each step into
/// the running job's queue. `@unchecked Sendable`: `lock`-guarded; the C
/// callback fires on the generation worker thread.
private final class ProgressRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var queue: GenEventQueue?
    private var startedAt: Date?

    func begin(_ queue: GenEventQueue) {
        lock.lock()
        self.queue = queue
        startedAt = Date()
        lock.unlock()
    }

    func end() {
        lock.lock()
        queue = nil
        startedAt = nil
        lock.unlock()
    }

    func report(step: Int32, steps: Int32) {
        lock.lock()
        let queue = queue
        let elapsed = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        lock.unlock()
        // sd.cpp emits sentinel calls outside the sampler loop (e.g. a
        // `step 0/…` before the VAE pass) — only real steps flow.
        guard step > 0, steps > 0 else { return }
        queue?.push(.progress(GenProgress(step: Int(step), steps: Int(steps), elapsedSeconds: elapsed)))
    }
}

/// The cancel path's shared state: which context a cancel should hit, and
/// whether one was requested (so the worker can classify a no-image outcome
/// as `.cancelled` rather than `.failed`). `sd_cancel_generation` only flips
/// an atomic flag inside the library — calling it from any thread while
/// `generate_image` runs is its intended use (sd-spike-proven).
private final class SDCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var ctx: OpaquePointer?
    private var requested = false

    func arm(_ ctx: OpaquePointer) {
        lock.lock()
        self.ctx = ctx
        requested = false
        lock.unlock()
    }

    func disarm() {
        lock.lock()
        ctx = nil
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        requested = true
        let ctx = ctx
        lock.unlock()
        if let ctx {
            sd_cancel_generation(ctx, SD_CANCEL_ALL)
        }
    }

    var wasRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return requested
    }
}

// MARK: - The real engine

actor SDEngine {
    private let modelsRoot: URL
    private let imagesRoot: URL
    /// Seconds of load/generate inactivity after which the loaded context is
    /// freed (`nil` = never) — evaluated afresh on every `scheduleIdleUnload`
    /// via a provider closure: a boot-time snapshot would race the GUI's
    /// settings edits for the process's whole lifetime. The timer itself
    /// lives inside the actor so a fire during a generation is naturally
    /// serialized against it.
    private let idleUnloadProvider: @Sendable () async -> TimeInterval?
    private var ctx: OpaquePointer?
    private var loadedModel: ModelRef?
    private var isLoading = false
    private var isGenerating = false
    private var queues: [GenJobID: GenEventQueue] = [:]
    /// Idle-timer generation: every load/generate activity bumps it, so a
    /// previously scheduled unload firing late finds itself stale and does
    /// nothing (the debounce-generation idiom).
    private var idleGeneration = 0
    /// Lives as long as the engine (which lives as long as the app), so the
    /// `Unmanaged.passUnretained` trampoline registration is safe.
    private let relay = ProgressRelay()
    private let cancelBox = SDCancelBox()
    private var callbacksRegistered = false

    init(
        modelsRoot: URL, imagesRoot: URL,
        idleUnloadProvider: @escaping @Sendable () async -> TimeInterval? = { nil }
    ) {
        self.modelsRoot = modelsRoot
        self.imagesRoot = imagesRoot
        self.idleUnloadProvider = idleUnloadProvider
    }

    // MARK: Catalog

    func listModels() async throws -> [ModelRef] {
        ImageModelCatalog.listModels(under: modelsRoot)
    }

    // MARK: Load / unload

    func loadModel(_ ref: ModelRef) async throws {
        guard !isGenerating, !isLoading else { throw ImageGenEngineBusyError() }
        // A multi-component spec must be complete BEFORE the C boundary —
        // an incomplete directory throws the named `ImageGenModelSpecError`
        // here instead of surfacing as an opaque `new_sd_ctx` NULL.
        try ImageModelCatalog.validateLoadable(ref)
        // Idempotent on the same path (the port's lazy-load contract): the
        // requested weights are already resident — only refresh the idle
        // timer's lease.
        if ctx != nil, loadedModel?.path == ref.path {
            scheduleIdleUnload()
            return
        }
        idleGeneration += 1  // activity — a pending idle unload is stale now
        registerGlobalCallbacksIfNeeded()
        // Replace: free the previous context BEFORE the (long) load, so at no
        // point do two Metal-resident models coexist.
        if let ctx {
            free_sd_ctx(ctx)
            self.ctx = nil
            loadedModel = nil
        }
        isLoading = true
        defer { isLoading = false }
        let box = try await Self.createContext(model: ref)
        ctx = box.ptr
        loadedModel = ref
        scheduleIdleUnload()
    }

    func unloadModel() async throws {
        guard !isGenerating, !isLoading else { throw ImageGenEngineBusyError() }
        idleGeneration += 1
        if let ctx {
            free_sd_ctx(ctx)
        }
        ctx = nil
        loadedModel = nil
    }

    // MARK: Idle unload

    /// Arm (or re-arm) the idle-unload timer — called after a completed load
    /// and after every generation settles. The lease is asked of the
    /// provider HERE, per arming (never cached), so a settings change lands
    /// on the very next activity; `nil` arms nothing. Any newer activity
    /// bumps `idleGeneration`, so this sleep's eventual fire
    /// self-invalidates.
    private func scheduleIdleUnload() {
        idleGeneration += 1
        let mine = idleGeneration
        let provider = idleUnloadProvider
        Task { [weak self] in
            guard let lease = await provider() else { return }
            try? await Task.sleep(nanoseconds: UInt64(lease * 1_000_000_000))
            await self?.idleUnloadIfCurrent(mine, lease: lease)
        }
    }

    private func idleUnloadIfCurrent(_ generation: Int, lease: TimeInterval) {
        guard generation == idleGeneration, !isGenerating, !isLoading else { return }
        guard let ctx else { return }
        free_sd_ctx(ctx)
        self.ctx = nil
        loadedModel = nil
        FileHandle.standardError.write(Data(
            "gazzo: image model unloaded after \(Int(lease))s idle\n".utf8
        ))
    }

    /// `new_sd_ctx` on a dedicated thread — it blocks for seconds to minutes
    /// (weight upload to Metal), and holding the actor (or a cooperative-pool
    /// thread) that long would stall every other engine call.
    private static func createContext(model: ModelRef) async throws -> SDContextBox {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread {
                var params = sd_ctx_params_t()
                sd_ctx_params_init(&params)
                // Family-dependent weight paths (`model_path` vs
                // `diffusion_model_path` + companions) — ModelFamily.swift's
                // one job; the returned C strings must outlive `new_sd_ctx`.
                let cPaths = ModelFamilyContextParams.fillWeightPaths(&params, model: model)
                defer { for cPath in cPaths { free(cPath) } }
                params.n_threads = sd_get_num_physical_cores()
                // Measured on M1 (SD1.5 Q8_0, 512x512/20 steps): ~2.75 s/it
                // with flash attention vs ~10.9 s/it without — default ON.
                // TODO(FLUX benchmark): the header also has a separate
                // `diffusion_flash_attn` field; whether flash attention
                // helps (or even applies) to the FLUX DiT is unmeasured on
                // this hardware — left at the library defaults, and
                // `flash_attn` kept ON exactly as the SD1.5-measured
                // behavior, until a FLUX benchmark says otherwise.
                params.flash_attn = true
                if let ptr = new_sd_ctx(&params) {
                    continuation.resume(returning: SDContextBox(ptr: ptr))
                } else {
                    continuation.resume(throwing: ImageGenModelLoadError(path: model.path))
                }
            }
            thread.name = "gazzo.SDEngine.load"
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    // MARK: Generation

    func startGeneration(_ payload: StartGenerationPayload) async throws {
        guard let ctx, let loadedModel else { throw ImageGenEngineNotReadyError() }
        guard !isGenerating, !isLoading else { throw ImageGenEngineBusyError() }
        isGenerating = true
        idleGeneration += 1  // activity — a pending idle unload is stale now
        let queue = GenEventQueue()
        queues[payload.jobID] = queue
        // A cancel aborted the *previous* run after its worker exited? The
        // library flag may still be set — reset before arming this run.
        sd_cancel_generation(ctx, SD_CANCEL_RESET)
        cancelBox.arm(ctx)
        relay.begin(queue)

        let box = SDContextBox(ptr: ctx)
        let model = loadedModel
        let imagesRoot = imagesRoot
        let cancelBox = cancelBox
        let relay = relay
        let thread = Thread { [weak self] in
            let outcome = SDEngine.runGeneration(
                context: box, payload: payload, model: model,
                imagesRoot: imagesRoot, cancelBox: cancelBox
            )
            relay.end()
            cancelBox.disarm()
            queue.push(outcome)
            if let self {
                Task { await self.generationDidFinish() }
            }
        }
        thread.name = "gazzo.SDEngine.generate"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func generationDidFinish() {
        isGenerating = false
        scheduleIdleUnload()
    }

    func nextEvent(_ jobID: GenJobID) async throws -> ImageGenChunk {
        guard let queue = queues[jobID] else { throw ImageGenJobUnknownError(jobID: jobID) }
        let cancelBox = cancelBox
        // Terminate-on-cancel, the `ClaudeCLIAgent.readLine` contract: a
        // cancelled caller Task (quit-time teardown) flips the library's
        // cancel flag AND unblocks this read, then the cancellation
        // propagates as a throw.
        let chunk = await withTaskCancellationHandler {
            await queue.next()
        } onCancel: {
            cancelBox.cancel()
            queue.push(.cancelled)
        }
        switch chunk {
        case .finished, .failed, .cancelled:
            queues.removeValue(forKey: jobID)
        case .progress:
            break
        }
        try Task.checkCancellation()
        return chunk
    }

    func cancelGeneration() async throws {
        guard isGenerating else { return }
        cancelBox.cancel()
    }

    // MARK: The blocking run (worker thread — no actor state)

    /// Everything between "the actor said go" and "one terminal chunk":
    /// build params, run `generate_image`, copy the RGB out, free the C
    /// images immediately, write the PNG + sidecar (both temp+rename).
    private static func runGeneration(
        context: SDContextBox,
        payload: StartGenerationPayload,
        model: ModelRef,
        imagesRoot: URL,
        cancelBox: SDCancelBox
    ) -> ImageGenChunk {
        let request = payload.request
        var params = sd_img_gen_params_t()
        sd_img_gen_params_init(&params)
        let cPrompt = strdup(request.prompt)
        let cNegative = strdup(request.negativePrompt)
        defer {
            free(cPrompt)
            free(cNegative)
        }
        params.prompt = UnsafePointer(cPrompt)
        params.negative_prompt = UnsafePointer(cNegative)
        params.width = Int32(request.width)
        params.height = Int32(request.height)
        params.seed = request.seed
        params.batch_count = 1
        params.sample_params.sample_steps = Int32(request.steps)
        params.sample_params.guidance.txt_cfg = Float(request.cfg)
        // FLUX.1-dev's steering knob. `nil` = the family doesn't use it and
        // nothing overrode it — leave `sd_sample_params_init`'s own default
        // untouched (never write a sentinel of our own).
        if let distilled = request.distilledGuidance {
            params.sample_params.guidance.distilled_guidance = Float(distilled)
        }
        if let method = cSampleMethod(request.sampler) {
            params.sample_params.sample_method = method
        }

        let startedAt = Date()
        var images: UnsafeMutablePointer<sd_image_t>?
        var imageCount: Int32 = 0
        let ok = generate_image(context.ptr, &params, &images, &imageCount)
        let duration = Date().timeIntervalSince(startedAt)

        guard ok, let images, imageCount > 0 else {
            // Cancelled runs surface exactly here: generate_image returns
            // false / no images (sd-spike-proven).
            if let images { free_sd_images(images, imageCount) }
            return cancelBox.wasRequested
                ? .cancelled
                : .failed(reason: "generate_image produced no image (model/request rejected, or out of memory)")
        }
        // RGB8 → owned Data copy → free the C images at once.
        let image = images[0]
        guard image.channel == 3, let bytes = image.data else {
            free_sd_images(images, imageCount)
            return .failed(reason: "unexpected image format (channel=\(image.channel))")
        }
        let width = Int(image.width)
        let height = Int(image.height)
        let rgb = Data(bytes: bytes, count: width * height * 3)
        free_sd_images(images, imageCount)

        do {
            let imagePath = try writeOutputs(
                rgb: rgb, width: width, height: height,
                payload: payload, model: model,
                durationSeconds: duration, imagesRoot: imagesRoot
            )
            return .finished(GenResult(
                jobID: payload.jobID,
                imagePath: imagePath,
                request: request,
                model: model.fileName,
                durationSeconds: duration,
                createdAt: Date()
            ))
        } catch {
            return .failed(reason: "image write failed: \(error.localizedDescription)")
        }
    }

    private static func cSampleMethod(_ sampler: GenSampler) -> sample_method_t? {
        switch sampler {
        case .automatic: return nil  // keep sd_sample_params_init's model-default sentinel
        case .euler: return EULER_SAMPLE_METHOD
        case .eulerA: return EULER_A_SAMPLE_METHOD
        case .heun: return HEUN_SAMPLE_METHOD
        case .dpmpp2m: return DPMPP2M_SAMPLE_METHOD
        case .lcm: return LCM_SAMPLE_METHOD
        }
    }

    /// PNG + sidecar, both atomic (temp in the same directory, then
    /// rename(2)) — a concurrent reader (the GUI's Artifact pane, or the MCP
    /// server's FS watcher) must never see a torn file. PNG first, sidecar
    /// second: a crash between the two leaves an image without meta
    /// (sweepable), never meta pointing at nothing.
    private static func writeOutputs(
        rgb: Data, width: Int, height: Int,
        payload: StartGenerationPayload, model: ModelRef,
        durationSeconds: Double, imagesRoot: URL
    ) throws -> String {
        try FileManager.default.createDirectory(at: imagesRoot, withIntermediateDirectories: true)

        struct ImageWriteFailure: Error, LocalizedError {
            let step: String
            var errorDescription: String? { step }
        }

        // PNG via ImageIO (the sd-spike path).
        guard
            let provider = CGDataProvider(data: rgb as CFData),
            let cgImage = CGImage(
                width: width, height: height,
                bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: width * 3,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent)
        else { throw ImageWriteFailure(step: "CGImage construction failed") }

        let pngURL = imagesRoot.appendingPathComponent("\(payload.jobID).png")
        let pngStaging = imagesRoot.appendingPathComponent(".tmp-\(payload.jobID).png")
        guard let destination = CGImageDestinationCreateWithURL(
            pngStaging as CFURL, UTType.png.identifier as CFString, 1, nil
        ) else { throw ImageWriteFailure(step: "PNG destination creation failed") }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: pngStaging)
            throw ImageWriteFailure(step: "PNG encode failed")
        }
        guard rename(pngStaging.path, pngURL.path) == 0 else {
            try? FileManager.default.removeItem(at: pngStaging)
            throw ImageWriteFailure(step: "PNG rename failed (errno \(errno))")
        }

        // Sidecar meta — `GenImageMeta`'s Codable spelling IS the schema.
        let meta = GenImageMeta(
            id: payload.jobID,
            prompt: payload.request.prompt,
            negativePrompt: payload.request.negativePrompt,
            model: model.fileName,
            family: model.family,
            width: width, height: height,
            steps: payload.request.steps,
            seed: payload.request.seed,
            cfg: payload.request.cfg,
            distilledGuidance: payload.request.distilledGuidance,
            sampler: payload.request.sampler,
            durationSec: durationSeconds,
            origin: payload.origin,
            originSessionID: payload.originSessionID,
            createdAt: Date()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let metaURL = imagesRoot.appendingPathComponent("\(payload.jobID).json")
        let metaStaging = imagesRoot.appendingPathComponent(".tmp-\(payload.jobID).json")
        try encoder.encode(meta).write(to: metaStaging)
        guard rename(metaStaging.path, metaURL.path) == 0 else {
            try? FileManager.default.removeItem(at: metaStaging)
            throw ImageWriteFailure(step: "sidecar rename failed (errno \(errno))")
        }
        return pngURL.path
    }

    // MARK: Global callbacks (process-global — the single-engine assumption)

    private func registerGlobalCallbacksIfNeeded() {
        guard !callbacksRegistered else { return }
        callbacksRegistered = true
        sd_set_progress_callback(
            { step, steps, _, data in
                guard let data else { return }
                Unmanaged<ProgressRelay>.fromOpaque(data).takeUnretainedValue()
                    .report(step: step, steps: steps)
            },
            Unmanaged.passUnretained(relay).toOpaque()
        )
        // Route the library's own logging: keep WARN/ERROR on stderr, drop
        // the (very chatty) DEBUG/INFO stream — the GUI process's console
        // must stay usable.
        sd_set_log_callback(
            { level, text, _ in
                guard level == SD_LOG_WARN || level == SD_LOG_ERROR, let text else { return }
                FileHandle.standardError.write(Data("[sd.cpp] \(String(cString: text))".utf8))
            },
            nil
        )
    }
}

#else

// MARK: - The stub engine (sd.cpp static libs not built)

/// The `#if canImport` fallback: `scripts/build-sdcpp.sh` has not produced
/// `.build-sdcpp/lib/libstable-diffusion.a`, so Package.swift never declared
/// the `CStableDiffusion` target. Model listing still works (plain FS);
/// everything that would need the C engine throws
/// `ImageGenUnavailableError`, which the load saga publishes as
/// `ImageGenState.engine = .failed("sd.cpp libs not built …")` — the model
/// card explains itself instead of silently doing nothing.
actor SDEngine {
    private let modelsRoot: URL

    init(
        modelsRoot: URL, imagesRoot: URL,
        idleUnloadProvider: @escaping @Sendable () async -> TimeInterval? = { nil }
    ) {
        self.modelsRoot = modelsRoot
    }

    func listModels() async throws -> [ModelRef] {
        ImageModelCatalog.listModels(under: modelsRoot)
    }

    func loadModel(_ ref: ModelRef) async throws {
        throw ImageGenUnavailableError()
    }

    func unloadModel() async throws {
        throw ImageGenUnavailableError()
    }

    func startGeneration(_ payload: StartGenerationPayload) async throws {
        throw ImageGenUnavailableError()
    }

    func nextEvent(_ jobID: GenJobID) async throws -> ImageGenChunk {
        throw ImageGenUnavailableError()
    }

    func cancelGeneration() async throws {
        throw ImageGenUnavailableError()
    }
}

#endif
