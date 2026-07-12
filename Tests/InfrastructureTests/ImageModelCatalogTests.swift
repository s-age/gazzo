import Foundation
import Testing
import Contract
@testable import Infrastructure

// MARK: - ImageModelCatalog (the FLUX card's ~/.gazzo/models disk convention)
//
// Same temp-root idiom as the store tests: a scratch models directory per
// test, never the real `~/.gazzo/models`. The catalog is pure FS-stat logic,
// so every rule — file vs directory, the component heuristic, dev/schnell
// detection, the incomplete-but-listed verdict — is table-testable here.

private func makeModelsRoot() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-models-\(UUID().uuidString)", isDirectory: true)
}

/// Path assertions must survive the temp directory's `/var` →
/// `/private/var` canonicalization (the enumeration reports the resolved
/// form; `URL.resolvingSymlinksInPath()` strips `/private` right back off,
/// so equality can't be used) — suffix comparison pins the part the catalog
/// actually decides.
private func expectPath(_ actual: String?, endsWith suffix: String) {
    #expect(actual?.hasSuffix(suffix) == true, "\(String(describing: actual)) should end with \(suffix)")
}

private func touch(_ url: URL, bytes: Int = 4) throws {
    try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try Data(repeating: 0, count: bytes).write(to: url)
}

// MARK: - Listing

@Test func aMissingModelsRootListsEmptyNotAThrow() {
    #expect(ImageModelCatalog.listModels(under: makeModelsRoot()).isEmpty)
}

@Test func bareWeightFilesListAsSingleFileSdRefsExactlyAsBefore() throws {
    let root = makeModelsRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    try touch(root.appendingPathComponent("sd15.gguf"), bytes: 8)
    try touch(root.appendingPathComponent("notes.txt"))  // ignored: not a weight file

    let models = ImageModelCatalog.listModels(under: root)
    #expect(models.count == 1)
    #expect(models.first?.family == .sd)
    #expect(models.first?.fileName == "sd15.gguf")
    #expect(models.first?.sizeBytes == 8)
    #expect(models.first?.vaePath == nil)
}

@Test func aCompleteFluxDirectoryListsAsADiffusionNamedSpecWithEveryComponent() throws {
    let root = makeModelsRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = root.appendingPathComponent("flux-dev", isDirectory: true)
    try touch(dir.appendingPathComponent("flux1-dev-Q8_0.gguf"))
    try touch(dir.appendingPathComponent("ae.safetensors"))
    try touch(dir.appendingPathComponent("clip_l.safetensors"))
    try touch(dir.appendingPathComponent("t5xxl_fp16.safetensors"))

    let models = ImageModelCatalog.listModels(under: root)
    #expect(models.count == 1)
    let ref = try #require(models.first)
    #expect(ref.family == .fluxDev)
    // The spec's identity is the DIFFUSION component (sidecar reproducibility
    // across quant swaps), never the directory name.
    #expect(ref.fileName == "flux1-dev-Q8_0.gguf")
    expectPath(ref.path, endsWith: "/flux-dev/flux1-dev-Q8_0.gguf")
    expectPath(ref.vaePath, endsWith: "/flux-dev/ae.safetensors")
    expectPath(ref.clipLPath, endsWith: "/flux-dev/clip_l.safetensors")
    expectPath(ref.t5xxlPath, endsWith: "/flux-dev/t5xxl_fp16.safetensors")
}

@Test func aSchnellDiffusionFileNameSelectsTheSchnellFamily() throws {
    let root = makeModelsRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = root.appendingPathComponent("fast", isDirectory: true)
    try touch(dir.appendingPathComponent("FLUX1-Schnell-Q4.gguf"))
    try touch(dir.appendingPathComponent("ae.safetensors"))
    try touch(dir.appendingPathComponent("clip_l.safetensors"))
    try touch(dir.appendingPathComponent("t5xxl_q8.gguf"))

    #expect(ImageModelCatalog.listModels(under: root).first?.family == .fluxSchnell)
}

@Test func anIncompleteFluxDirectoryIsStillListedAsADirectoryShapedSpec() throws {
    let root = makeModelsRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = root.appendingPathComponent("half-flux", isDirectory: true)
    try touch(dir.appendingPathComponent("flux1-dev.gguf"))
    try touch(dir.appendingPathComponent("ae.safetensors"))
    // clip_l and t5xxl missing — the heuristic fails, the entry stays.

    let models = ImageModelCatalog.listModels(under: root)
    #expect(models.count == 1)
    let ref = try #require(models.first)
    expectPath(ref.path, endsWith: "/half-flux")
    #expect(ref.fileName == "half-flux")
    #expect(ref.vaePath == nil)
    #expect(ref.clipLPath == nil)
    #expect(ref.t5xxlPath == nil)
}

// MARK: - Directory resolution verdicts

@Test func missingCompanionsAreNamedIndividuallyInTheSpecError() throws {
    let root = makeModelsRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = root.appendingPathComponent("half-flux", isDirectory: true)
    try touch(dir.appendingPathComponent("flux1-dev.gguf"))
    try touch(dir.appendingPathComponent("clip_l.safetensors"))

    guard case .failure(let error) = ImageModelCatalog.resolveFluxDirectory(dir) else {
        Issue.record("expected .failure")
        return
    }
    #expect(error.directory == "half-flux")
    #expect(error.missingComponents == ["ae.* (vae)", "t5xxl*"])
    #expect(error.diffusionCandidates == ["flux1-dev.gguf"])
    #expect(error.description.contains("ae.*"))
    #expect(error.description.contains("t5xxl*"))
}

@Test func anAmbiguousDiffusionRemainderNamesEveryCandidate() throws {
    let root = makeModelsRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = root.appendingPathComponent("two-diffusions", isDirectory: true)
    try touch(dir.appendingPathComponent("flux1-dev-Q4.gguf"))
    try touch(dir.appendingPathComponent("flux1-dev-Q8.gguf"))
    try touch(dir.appendingPathComponent("ae.safetensors"))
    try touch(dir.appendingPathComponent("clip_l.safetensors"))
    try touch(dir.appendingPathComponent("t5xxl_fp16.safetensors"))

    guard case .failure(let error) = ImageModelCatalog.resolveFluxDirectory(dir) else {
        Issue.record("expected .failure")
        return
    }
    #expect(error.missingComponents.isEmpty)
    #expect(error.diffusionCandidates == ["flux1-dev-Q4.gguf", "flux1-dev-Q8.gguf"])
    #expect(error.description.contains("flux1-dev-Q4.gguf"))
}

@Test func anEmptyRemainderReportsNoDiffusionWeightFile() throws {
    let root = makeModelsRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = root.appendingPathComponent("companions-only", isDirectory: true)
    try touch(dir.appendingPathComponent("ae.safetensors"))
    try touch(dir.appendingPathComponent("clip_l.safetensors"))
    try touch(dir.appendingPathComponent("t5xxl_fp16.safetensors"))

    guard case .failure(let error) = ImageModelCatalog.resolveFluxDirectory(dir) else {
        Issue.record("expected .failure")
        return
    }
    #expect(error.diffusionCandidates.isEmpty)
    #expect(error.description.contains("no diffusion weight file"))
}

// MARK: - The load-time gate

@Test func validateLoadablePassesSingleFileAndCompleteFluxSpecs() throws {
    try ImageModelCatalog.validateLoadable(ModelRef(path: "/m/sd15.gguf", fileName: "sd15.gguf"))
    try ImageModelCatalog.validateLoadable(ModelRef(
        family: .fluxDev, path: "/m/flux/flux1-dev.gguf", fileName: "flux1-dev.gguf",
        vaePath: "/m/flux/ae.safetensors", clipLPath: "/m/flux/clip_l.safetensors",
        t5xxlPath: "/m/flux/t5xxl_fp16.safetensors"
    ))
}

@Test func validateLoadableOnAnIncompleteListingSpecThrowsTheDirectoryVerdict() throws {
    let root = makeModelsRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let dir = root.appendingPathComponent("half-flux", isDirectory: true)
    try touch(dir.appendingPathComponent("flux1-dev.gguf"))
    try touch(dir.appendingPathComponent("ae.safetensors"))

    let ref = try #require(ImageModelCatalog.listModels(under: root).first)
    #expect { try ImageModelCatalog.validateLoadable(ref) } throws: { error in
        guard let spec = error as? ImageGenModelSpecError else { return false }
        return spec.directory == "half-flux"
            && spec.missingComponents == ["clip_l*", "t5xxl*"]
            && spec.diffusionCandidates == ["flux1-dev.gguf"]
    }
}
