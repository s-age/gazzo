import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Testing
import Contract
import Infrastructure
import MCP
@testable import GazzoMCP

// MARK: - Transcript identity

@Test func theQualifiedToolNameComposesFromTheServerAndToolNames() {
    // Contract's attach-site gate (`generateImageQualifiedToolName` — what
    // lets a generate_image result mint `.file` turn-image refs) must track
    // this module's tool name behind the `gazzo` server registration
    // (`ClaudeCLIAgent`'s mcp-config). Rename either half and this pins the
    // drift before the gate silently starts rejecting every image.
    #expect(generateImageQualifiedToolName == "mcp__gazzo__" + generateImageToolName)
}

// MARK: - Argument decode (the tools/call edge)

@Test func aFullCallDecodesEveryField() throws {
    let call = try GenerateImageCall(arguments: [
        "prompt": .string("a lighthouse"),
        "negative_prompt": .string("blurry"),
        "model": .string("sd15.gguf"),
        "width": .int(768),
        "height": .int(512),
        "steps": .int(30),
        "seed": .int(42),
    ])
    #expect(call.prompt == "a lighthouse")
    #expect(call.negativePrompt == "blurry")
    #expect(call.model == "sd15.gguf")
    #expect(call.width == 768)
    #expect(call.height == 512)
    #expect(call.steps == 30)
    #expect(call.seed == 42)
}

@Test func aPromptOnlyCallLeavesEveryOptionNil() throws {
    let call = try GenerateImageCall(arguments: ["prompt": .string("p")])
    #expect(call.negativePrompt == nil)
    #expect(call.model == nil)
    #expect(call.width == nil)
    #expect(call.height == nil)
    #expect(call.steps == nil)
    #expect(call.seed == nil)
    #expect(call.cfg == nil)
    #expect(call.distilledGuidance == nil)
}

@Test func cfgAndDistilledGuidanceAcceptBothJSONNumberSpellings() throws {
    // A model sending `"cfg": 2` means 2.0 — `.int` and `.double` both land.
    let doubles = try GenerateImageCall(arguments: [
        "prompt": .string("p"), "cfg": .double(2.5), "distilled_guidance": .double(4.5),
    ])
    #expect(doubles.cfg == 2.5)
    #expect(doubles.distilledGuidance == 4.5)
    let ints = try GenerateImageCall(arguments: [
        "prompt": .string("p"), "cfg": .int(2), "distilled_guidance": .int(4),
    ])
    #expect(ints.cfg == 2.0)
    #expect(ints.distilledGuidance == 4.0)
}

@Test func aMissingOrBlankPromptThrows() {
    #expect(throws: GenerateImageArgumentError.self) {
        _ = try GenerateImageCall(arguments: [:])
    }
    #expect(throws: GenerateImageArgumentError.self) {
        _ = try GenerateImageCall(arguments: ["prompt": .string("   ")])
    }
}

// MARK: - Env-knob resolution

@Test func theTimeoutDefaultsAndClampsToTheNewStaleAfterFreeBounds() {
    // The old 1140 s ceiling existed only for the retired queue sweep's
    // staleAfter — the cap is now the sanity bound generateImageMaxTimeout.
    #expect(resolveGenerateImageTimeout(environment: [:]) == 600)
    #expect(resolveGenerateImageTimeout(environment: ["GAZZO_IMAGEGEN_TIMEOUT_SEC": "120"]) == 120)
    #expect(resolveGenerateImageTimeout(environment: ["GAZZO_IMAGEGEN_TIMEOUT_SEC": "1"]) == 30)
    #expect(resolveGenerateImageTimeout(environment: ["GAZZO_IMAGEGEN_TIMEOUT_SEC": "2000"]) == 2000)
    #expect(
        resolveGenerateImageTimeout(environment: ["GAZZO_IMAGEGEN_TIMEOUT_SEC": "99999"])
            == generateImageMaxTimeout
    )
    #expect(resolveGenerateImageTimeout(environment: ["GAZZO_IMAGEGEN_TIMEOUT_SEC": "soon"]) == 600)
}

@Test func theIdleUnloadDefaultsAndDisablesOnNonPositiveValues() {
    #expect(resolveGenerateImageIdleUnload(environment: [:]) == 300)
    #expect(resolveGenerateImageIdleUnload(environment: ["GAZZO_IMAGEGEN_IDLE_UNLOAD_SEC": "60"]) == 60)
    #expect(resolveGenerateImageIdleUnload(environment: ["GAZZO_IMAGEGEN_IDLE_UNLOAD_SEC": "0"]) == nil)
    #expect(resolveGenerateImageIdleUnload(environment: ["GAZZO_IMAGEGEN_IDLE_UNLOAD_SEC": "-5"]) == nil)
    #expect(resolveGenerateImageIdleUnload(environment: ["GAZZO_IMAGEGEN_IDLE_UNLOAD_SEC": "soon"]) == 300)
}

@Test func theIdleUnloadLeaseLadderPrefersSettingsAndFallsBackToEnv() {
    let env = ["GAZZO_IMAGEGEN_IDLE_UNLOAD_SEC": "60"]
    // A set settings value wins outright: positive = the lease,
    // zero/negative = disabled (never "fall through to env").
    #expect(generateImageIdleUnloadLease(settingsSeconds: 120, environment: env) == 120)
    #expect(generateImageIdleUnloadLease(settingsSeconds: 0, environment: env) == nil)
    #expect(generateImageIdleUnloadLease(settingsSeconds: -1, environment: env) == nil)
    // Only an absent setting reaches the env knob (and its own default).
    #expect(generateImageIdleUnloadLease(settingsSeconds: nil, environment: env) == 60)
    #expect(generateImageIdleUnloadLease(settingsSeconds: nil, environment: [:]) == 300)
}

// MARK: - Model resolution (the new precheck: "can a model be resolved?")

private func ref(_ name: String) -> ModelRef {
    ModelRef(path: "/models/\(name)", fileName: name)
}

/// A complete multi-component FLUX spec, the shape `ImageModelCatalog`
/// produces for `~/.gazzo/models/<dir>/` — `path`/`fileName` are the
/// diffusion component, companions alongside.
private func fluxRef(
    _ dir: String, diffusion: String, family: ImageModelFamily = .fluxDev
) -> ModelRef {
    ModelRef(
        family: family,
        path: "/models/\(dir)/\(diffusion)",
        fileName: diffusion,
        vaePath: "/models/\(dir)/ae.safetensors",
        clipLPath: "/models/\(dir)/clip_l.safetensors",
        t5xxlPath: "/models/\(dir)/t5xxl_fp16.safetensors"
    )
}

@Test func theModelArgumentWinsOverEnvAndCatalog() {
    let resolution = resolveGenerateImageModel(
        requested: "b.gguf", envModel: "a.gguf", available: [ref("a.gguf"), ref("b.gguf")]
    )
    #expect(resolution == .resolved(ref("b.gguf")))
}

@Test func theEnvModelResolvesWhenNoArgumentIsGiven() {
    let resolution = resolveGenerateImageModel(
        requested: nil, envModel: "a.gguf", available: [ref("a.gguf"), ref("b.gguf")]
    )
    #expect(resolution == .resolved(ref("a.gguf")))
}

@Test func aSoleInstalledModelResolvesWithNoHintAtAll() {
    let resolution = resolveGenerateImageModel(
        requested: nil, envModel: nil, available: [ref("only.safetensors")]
    )
    #expect(resolution == .resolved(ref("only.safetensors")))
}

@Test func anUnknownModelNameFailsListingWhatIsAvailable() {
    guard case .unresolved(let message) = resolveGenerateImageModel(
        requested: "missing.gguf", envModel: nil, available: [ref("a.gguf"), ref("b.gguf")]
    ) else {
        Issue.record("expected .unresolved")
        return
    }
    #expect(message.contains("missing.gguf"))
    #expect(message.contains("a.gguf"))
    #expect(message.contains("b.gguf"))
}

@Test func anEmptyCatalogFailsActionably() {
    guard case .unresolved(let message) = resolveGenerateImageModel(
        requested: nil, envModel: nil, available: []
    ) else {
        Issue.record("expected .unresolved")
        return
    }
    #expect(message.contains("~/.gazzo/models"))
}

@Test func aFluxSpecResolvesByDirectoryNameAsWellAsDiffusionFileName() {
    let flux = fluxRef("flux-dev", diffusion: "flux1-dev-Q8.gguf")
    // The user installed — and thinks in — the directory; the spec's
    // fileName is the diffusion component. Both address it.
    #expect(resolveGenerateImageModel(
        requested: "flux-dev", envModel: nil, available: [ref("a.gguf"), flux]
    ) == .resolved(flux))
    #expect(resolveGenerateImageModel(
        requested: "flux1-dev-Q8.gguf", envModel: nil, available: [ref("a.gguf"), flux]
    ) == .resolved(flux))
    // A plain .sd file never matches by its parent directory.
    #expect(resolveGenerateImageModel(
        requested: "models", envModel: nil, available: [ref("a.gguf")]
    ) == .unresolved(message: "generate_image: model \"models\" not found — "
        + "available models: a.gguf."))
}

// MARK: - Settings default model (the settings-default-model card's ladder rung)

@Test func theToolArgumentWinsOverTheSettingsDefault() {
    let resolution = resolveGenerateImageModel(
        requested: "b.gguf", settingsDefault: "a.gguf", envModel: nil,
        available: [ref("a.gguf"), ref("b.gguf")]
    )
    #expect(resolution == .resolved(ref("b.gguf")))
}

@Test func theSettingsDefaultResolvesWhenNoArgumentIsGiven() {
    let resolution = resolveGenerateImageModel(
        requested: nil, settingsDefault: "a.gguf", envModel: nil,
        available: [ref("a.gguf"), ref("b.gguf")]
    )
    #expect(resolution == .resolved(ref("a.gguf")))
}

@Test func theSettingsDefaultWinsOverTheEnvironmentVariable() {
    let resolution = resolveGenerateImageModel(
        requested: nil, settingsDefault: "b.gguf", envModel: "a.gguf",
        available: [ref("a.gguf"), ref("b.gguf")]
    )
    #expect(resolution == .resolved(ref("b.gguf")))
}

@Test func aFluxSettingsDefaultResolvesByDirectoryName() {
    let flux = fluxRef("flux-dev", diffusion: "flux1-dev-Q8.gguf")
    let resolution = resolveGenerateImageModel(
        requested: nil, settingsDefault: "flux-dev", envModel: nil,
        available: [ref("a.gguf"), flux]
    )
    #expect(resolution == .resolved(flux))
}

@Test func aMismatchedSettingsDefaultFailsActionablyWithoutFallingBackToEnv() {
    // A settings typo/stale entry must never silently defer to the env
    // variable — that would hide the misconfiguration behind a coincidence.
    guard case .unresolved(let message) = resolveGenerateImageModel(
        requested: nil, settingsDefault: "missing.gguf", envModel: "a.gguf",
        available: [ref("a.gguf"), ref("b.gguf")]
    ) else {
        Issue.record("expected .unresolved")
        return
    }
    #expect(message.contains("settings default model"))
    #expect(message.contains("missing.gguf"))
    #expect(message.contains("a.gguf"))
    #expect(message.contains("b.gguf"))
}

@Test func anEmptySettingsDefaultIsTreatedAsUnsetAndFallsThroughToEnv() {
    let resolution = resolveGenerateImageModel(
        requested: nil, settingsDefault: "   ", envModel: "a.gguf",
        available: [ref("a.gguf")]
    )
    #expect(resolution == .resolved(ref("a.gguf")))
}

@Test func settingsFieldDefaultModelRidesTheMiddleRungIntoRunGenerateImage() async throws {
    let engine = ScriptedEngine(models: [ref("a.gguf"), ref("b.gguf")], ending: .failed(reason: "boom"))
    let lock = ScriptedLock()
    let settings = GazzoSettings(imageGen: ImageGenSettings(defaultModel: "b.gguf"))
    let call = try GenerateImageCall(arguments: ["prompt": .string("p")])
    _ = await runGenerateImage(
        call, engine: engine, lock: lock, environment: [:],
        settings: settings, sessionID: nil, timeout: 60
    )
    #expect(await engine.loaded == [ref("b.gguf")])
}

@Test func severalModelsWithNoPickFailNamingEveryCandidate() {
    guard case .unresolved(let message) = resolveGenerateImageModel(
        requested: nil, envModel: "", available: [ref("a.gguf"), ref("b.gguf")]
    ) else {
        Issue.record("expected .unresolved")
        return
    }
    #expect(message.contains("a.gguf"))
    #expect(message.contains("b.gguf"))
    #expect(message.contains("model"))
}

// MARK: - The negative-prompt × distilled-cfg gate (FLUX Done condition)

private func normalized(negative: String, cfg: Double) -> GenRequest {
    GenRequest(
        prompt: "p", negativePrompt: negative, width: 512, height: 512,
        steps: 4, seed: 1, cfg: cfg, sampler: .euler
    )
}

@Test func aFluxNegativePromptAtEffectiveCfgOneIsAnActionableConflict() {
    let conflict = generateImageNegativePromptConflict(
        request: normalized(negative: "blurry", cfg: 1.0), family: .fluxDev
    )
    #expect(conflict?.contains("cfg") == true)
    #expect(conflict?.contains("negative_prompt") == true)
    // Both FLUX variants gate; the raised-cfg, empty-negative and classic-SD
    // shapes all pass (silent-ignore only exists at flux × cfg 1.0).
    #expect(generateImageNegativePromptConflict(
        request: normalized(negative: "blurry", cfg: 1.0), family: .fluxSchnell
    ) != nil)
    #expect(generateImageNegativePromptConflict(
        request: normalized(negative: "blurry", cfg: 2.0), family: .fluxDev
    ) == nil)
    #expect(generateImageNegativePromptConflict(
        request: normalized(negative: "", cfg: 1.0), family: .fluxDev
    ) == nil)
    #expect(generateImageNegativePromptConflict(
        request: normalized(negative: "blurry", cfg: 1.0), family: .sd
    ) == nil)
}

// MARK: - The in-process run (scripted engine + lock)

/// Scripted engine: records the load, reports one progress step then a
/// scripted terminal chunk. `imagePath` points wherever the test staged a
/// PNG (or nowhere, for failure paths).
private actor ScriptedEngine: ImageGenProcessing {
    enum Ending {
        case finished(imagePath: String)
        case failed(reason: String)
        case cancelled
    }

    private let models: [ModelRef]
    private let ending: Ending
    private(set) var loaded: [ModelRef] = []
    private var started: StartGenerationPayload?
    private var progressSent = false

    init(models: [ModelRef], ending: Ending) {
        self.models = models
        self.ending = ending
    }

    func listModels() async throws -> [ModelRef] { models }
    func loadModel(_ ref: ModelRef) async throws { loaded.append(ref) }
    func unloadModel() async throws {}

    func startGeneration(_ payload: StartGenerationPayload) async throws {
        started = payload
    }

    func nextEvent(_ jobID: GenJobID) async throws -> ImageGenChunk {
        guard let started, started.jobID == jobID else {
            throw ImageGenJobUnknownError(jobID: jobID)
        }
        if !progressSent {
            progressSent = true
            return .progress(GenProgress(step: 1, steps: 2, elapsedSeconds: 0.5))
        }
        switch ending {
        case .finished(let imagePath):
            return .finished(GenResult(
                jobID: jobID, imagePath: imagePath, request: started.request,
                model: "scripted.gguf", durationSeconds: 1.5, createdAt: Date()
            ))
        case .failed(let reason):
            return .failed(reason: reason)
        case .cancelled:
            return .cancelled
        }
    }

    func cancelGeneration() async throws {}

    var startedPayload: StartGenerationPayload? { started }
}

/// Scripted lock: acquires immediately (or never), counts the balance.
private actor ScriptedLock: ImageGenEngineLocking {
    private let acquirable: Bool
    private(set) var acquires = 0
    private(set) var releases = 0

    init(acquirable: Bool = true) {
        self.acquirable = acquirable
    }

    func acquire(until deadline: Date) async throws -> Bool {
        acquires += 1
        return acquirable
    }

    func release() async { releases += 1 }
}

private func resultTexts(_ result: CallTool.Result) -> [String] {
    result.content.compactMap {
        if case .text(let text, _, _) = $0 { return text }
        return nil
    }
}

@Test func anUnresolvableModelErrorsWithTheCatalogBeforeTouchingTheLock() async throws {
    let engine = ScriptedEngine(models: [ref("a.gguf"), ref("b.gguf")], ending: .cancelled)
    let lock = ScriptedLock()
    let call = try GenerateImageCall(arguments: ["prompt": .string("p")])
    let result = await runGenerateImage(
        call, engine: engine, lock: lock, environment: [:], sessionID: nil, timeout: 60
    )
    #expect(result.isError == true)
    #expect(resultTexts(result).first?.contains("a.gguf") == true)
    #expect(await lock.acquires == 0)
}

@Test func aLockDeadlineMissErrorsWithoutGenerating() async throws {
    let engine = ScriptedEngine(models: [ref("a.gguf")], ending: .cancelled)
    let lock = ScriptedLock(acquirable: false)
    let call = try GenerateImageCall(arguments: ["prompt": .string("p")])
    let result = await runGenerateImage(
        call, engine: engine, lock: lock, environment: [:], sessionID: nil, timeout: 60
    )
    #expect(result.isError == true)
    #expect(resultTexts(result).first?.contains("lock") == true)
    #expect(await engine.startedPayload == nil)
    #expect(await lock.releases == 0)
}

@Test func aFailedGenerationSurfacesTheReasonAndReleasesTheLock() async throws {
    let engine = ScriptedEngine(models: [ref("a.gguf")], ending: .failed(reason: "boom"))
    let lock = ScriptedLock()
    let call = try GenerateImageCall(arguments: ["prompt": .string("p")])
    let result = await runGenerateImage(
        call, engine: engine, lock: lock, environment: [:], sessionID: nil, timeout: 60
    )
    #expect(result.isError == true)
    #expect(resultTexts(result).first?.contains("boom") == true)
    #expect(await engine.loaded == [ref("a.gguf")])
    #expect(await lock.releases == 1)
}

@Test func aFinishedGenerationReturnsTheImageAndTheSavedPath() async throws {
    let staged = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-mcp-test-\(UUID().uuidString).png")
    try makePNG(width: 64, height: 64).write(to: staged)
    defer { try? FileManager.default.removeItem(at: staged) }

    let engine = ScriptedEngine(models: [ref("a.gguf")], ending: .finished(imagePath: staged.path))
    let lock = ScriptedLock()
    let call = try GenerateImageCall(arguments: [
        "prompt": .string("p"), "seed": .int(7),
    ])
    let result = await runGenerateImage(
        call, engine: engine, lock: lock,
        environment: [:], sessionID: "session-1", timeout: 60
    )
    #expect(result.isError == nil || result.isError == false)
    let hasImage = result.content.contains {
        if case .image = $0 { return true }
        return false
    }
    #expect(hasImage)
    #expect(resultTexts(result).first?.contains(staged.path) == true)
    // The run went through the ordinary engine machinery: normalized request
    // (seed passed through), MCP attribution, lock balanced.
    let started = await engine.startedPayload
    #expect(started?.request.seed == 7)
    #expect(started?.origin == .mcp)
    #expect(started?.originSessionID == "session-1")
    #expect(await lock.releases == 1)
}

@Test func aFluxNegativePromptConflictErrorsBeforeTouchingTheLock() async throws {
    let flux = fluxRef("flux-dev", diffusion: "flux1-dev-Q8.gguf")
    let engine = ScriptedEngine(models: [flux], ending: .cancelled)
    let lock = ScriptedLock()
    let call = try GenerateImageCall(arguments: [
        "prompt": .string("p"), "negative_prompt": .string("blurry"),
    ])
    let result = await runGenerateImage(
        call, engine: engine, lock: lock, environment: [:], sessionID: nil, timeout: 60
    )
    #expect(result.isError == true)
    #expect(resultTexts(result).first?.contains("negative_prompt") == true)
    // Fail-fast: no lock taken, no load spent on a silently-broken request.
    #expect(await lock.acquires == 0)
    #expect(await engine.loaded.isEmpty)
}

@Test func theResolvedFamilysDefaultsBackfillTheNormalizedRequest() async throws {
    let flux = fluxRef("fast", diffusion: "flux1-schnell-Q4.gguf", family: .fluxSchnell)
    let engine = ScriptedEngine(models: [flux], ending: .failed(reason: "boom"))
    let lock = ScriptedLock()
    let call = try GenerateImageCall(arguments: ["prompt": .string("p")])
    _ = await runGenerateImage(
        call, engine: engine, lock: lock, environment: [:], sessionID: nil, timeout: 60
    )
    // schnell's family constants (the FLUX card's table) filled the nils.
    let request = try #require(await engine.startedPayload?.request)
    #expect(request.steps == 4)
    #expect(request.cfg == 1.0)
    #expect(request.sampler == .euler)
    #expect(request.distilledGuidance == nil)
}

@Test func settingsFamilyOverridesRideTheMiddleRungIntoNormalize() async throws {
    let flux = fluxRef("flux-dev", diffusion: "flux1-dev-Q8.gguf")
    let engine = ScriptedEngine(models: [flux], ending: .failed(reason: "boom"))
    let lock = ScriptedLock()
    let settings = GazzoSettings(imageGen: ImageGenSettings(
        familyOverrides: [.fluxDev: ImageGenFamilyOverride(steps: 12, distilledGuidance: 5.0)]
    ))
    // The steps argument (top rung) beats the override; the override beats
    // the family constant for distilledGuidance.
    let call = try GenerateImageCall(arguments: ["prompt": .string("p"), "steps": .int(9)])
    _ = await runGenerateImage(
        call, engine: engine, lock: lock, environment: [:],
        settings: settings, sessionID: nil, timeout: 60
    )
    let request = try #require(await engine.startedPayload?.request)
    #expect(request.steps == 9)
    #expect(request.distilledGuidance == 5.0)
    #expect(request.cfg == 1.0)
}

// MARK: - Return-image downscale (context-bloat protection)

/// Synthesize a solid-color PNG of the given size (the tests' stand-in for a
/// generated image).
private func makePNG(width: Int, height: Int) throws -> Data {
    let context = try #require(CGContext(
        data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ))
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = try #require(context.makeImage())
    let encoded = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(
        encoded, UTType.png.identifier as CFString, 1, nil
    ))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return encoded as Data
}

private func pngDimensions(_ data: Data) throws -> (width: Int, height: Int) {
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    return (
        try #require(properties[kCGImagePropertyPixelWidth] as? Int),
        try #require(properties[kCGImagePropertyPixelHeight] as? Int)
    )
}

@Test func aSmallImagePassesThroughByteIdentical() throws {
    let original = try makePNG(width: 640, height: 480)
    #expect(imageReturnPNGData(original) == original)
}

@Test func anOversizedImageIsDownscaledToTheLongSideCapPreservingAspect() throws {
    let original = try makePNG(width: 2048, height: 1024)
    let scaled = imageReturnPNGData(original)
    let dimensions = try pngDimensions(scaled)
    #expect(dimensions.width == 1024)
    #expect(dimensions.height == 512)
}

@Test func garbageDataFallsBackToTheOriginalBytes() {
    let garbage = Data("not a png".utf8)
    #expect(imageReturnPNGData(garbage) == garbage)
}
