import Foundation
import Testing
import Contract
import Compute

// MARK: - Compute.ImageGen.normalize — the request-normalization table
//
// `normalize` is pure and deterministic: the random fallback seed arrives
// already minted on the payload (the GazzoMCP tool core injects it), so
// every rule here is a plain input → output row.

private let compute = ImageGenCompute()

private func normalize(
    _ draft: GenRequestDraft, fallbackSeed: Int64 = 12345,
    family: ImageModelFamily = .sd,
    override: ImageGenFamilyOverride = ImageGenFamilyOverride()
) -> GenRequest {
    compute.normalize(NormalizeGenRequestComputePayload(
        draft: draft, fallbackSeed: fallbackSeed,
        family: family, settingsOverride: override
    ))
}

// MARK: Defaults

@Test func allNilFieldsFillTheDocumentedDefaults() {
    // The payload's own defaults (family .sd, no override) — the pre-FLUX
    // call sites' exact behavior.
    let request = normalize(GenRequestDraft(prompt: "a cat"))
    #expect(request.width == 512)
    #expect(request.height == 512)
    #expect(request.steps == 20)
    #expect(request.cfg == 7.0)
    #expect(request.distilledGuidance == nil)
    #expect(request.sampler == .automatic)
    #expect(request.seed == 12345)  // the injected fallback
}

// MARK: The family defaults table (the FLUX.1 card's table, row for row)

@Test(arguments: [
    // (family, steps, cfg, sampler, distilledGuidance)
    (ImageModelFamily.sd, 20, 7.0, GenSampler.automatic, nil as Double?),
    (.fluxDev, 28, 1.0, .euler, 3.5),
    (.fluxSchnell, 4, 1.0, .euler, nil),
])
func aNilDraftFillsEachFamilysRowOfTheDefaultsTable(
    family: ImageModelFamily, steps: Int, cfg: Double,
    sampler: GenSampler, distilledGuidance: Double?
) {
    let request = normalize(GenRequestDraft(prompt: "a cat"), family: family)
    #expect(request.steps == steps)
    #expect(request.cfg == cfg)
    #expect(request.sampler == sampler)
    #expect(request.distilledGuidance == distilledGuidance)
    // The size default is family-independent — not a row of the table.
    #expect(request.width == 512)
    #expect(request.height == 512)
}

// MARK: The priority ladder — draft > settings override > family constant

@Test(arguments: [ImageModelFamily.sd, .fluxDev, .fluxSchnell])
func aSettingsOverrideBeatsTheFamilyConstantWhenTheDraftIsSilent(family: ImageModelFamily) {
    let override = ImageGenFamilyOverride(
        steps: 12, cfg: 3.0, sampler: .dpmpp2m, distilledGuidance: 2.5
    )
    let request = normalize(GenRequestDraft(prompt: "p"), family: family, override: override)
    #expect(request.steps == 12)
    #expect(request.cfg == 3.0)
    #expect(request.sampler == .dpmpp2m)
    #expect(request.distilledGuidance == 2.5)
}

@Test(arguments: [ImageModelFamily.sd, .fluxDev, .fluxSchnell])
func aDraftFieldBeatsBothTheOverrideAndTheFamilyConstant(family: ImageModelFamily) {
    let override = ImageGenFamilyOverride(
        steps: 12, cfg: 3.0, sampler: .dpmpp2m, distilledGuidance: 2.5
    )
    let request = normalize(
        GenRequestDraft(prompt: "p", steps: 33, cfg: 9.0, distilledGuidance: 5.5, sampler: .heun),
        family: family, override: override
    )
    #expect(request.steps == 33)
    #expect(request.cfg == 9.0)
    #expect(request.sampler == .heun)
    #expect(request.distilledGuidance == 5.5)
}

@Test func aPartialOverrideOnlyReplacesItsOwnFields() {
    // steps overridden, everything else falls through to the flux-dev row.
    let request = normalize(
        GenRequestDraft(prompt: "p"),
        family: .fluxDev, override: ImageGenFamilyOverride(steps: 8)
    )
    #expect(request.steps == 8)
    #expect(request.cfg == 1.0)
    #expect(request.sampler == .euler)
    #expect(request.distilledGuidance == 3.5)
}

@Test func explicitFieldsPassThroughUnchanged() {
    let request = normalize(GenRequestDraft(
        prompt: "a cat", negativePrompt: "blurry",
        width: 640, height: 448, steps: 30, seed: 42, cfg: 9.5, sampler: .eulerA
    ))
    #expect(request.prompt == "a cat")
    #expect(request.negativePrompt == "blurry")
    #expect(request.width == 640)
    #expect(request.height == 448)
    #expect(request.steps == 30)
    #expect(request.seed == 42)
    #expect(request.cfg == 9.5)
    #expect(request.sampler == .eulerA)
}

// MARK: Size rounding (the 64-multiple rule)

@Test(arguments: [
    // (raw, expected) — round to the NEAREST multiple of 64, clamp 256…2048.
    (500, 512),   // rounds up
    (540, 512),   // rounds down (nearest)
    (545, 576),   // rounds up (nearest)
    (512, 512),   // already aligned
    (64, 256),    // clamped up to the floor
    (0, 256),     // degenerate input clamps to the floor
    (-128, 256),  // negative input clamps to the floor
    (4096, 2048), // clamped down to the ceiling
    (2048, 2048), // the ceiling itself is a 64-multiple
])
func sizesRoundToTheNearest64MultipleWithinBounds(raw: Int, expected: Int) {
    let request = normalize(GenRequestDraft(prompt: "p", width: raw, height: raw))
    #expect(request.width == expected)
    #expect(request.height == expected)
}

// MARK: Steps / cfg clamping

@Test(arguments: [
    (0, 1), (1, 1), (20, 20), (150, 150), (999, 150), (-5, 1),
])
func stepsClampTo1Through150(raw: Int, expected: Int) {
    #expect(normalize(GenRequestDraft(prompt: "p", steps: raw)).steps == expected)
}

@Test(arguments: [
    (0.0, 1.0), (1.0, 1.0), (7.5, 7.5), (30.0, 30.0), (99.0, 30.0), (-3.0, 1.0),
])
func cfgClampsTo1Through30(raw: Double, expected: Double) {
    #expect(normalize(GenRequestDraft(prompt: "p", cfg: raw)).cfg == expected)
}

@Test(arguments: [
    (-1.0, 0.0), (0.0, 0.0), (3.5, 3.5), (30.0, 30.0), (99.0, 30.0),
])
func aPresentDistilledGuidanceClampsTo0Through30(raw: Double, expected: Double) {
    // The clamp applies to the RESOLVED value — an absent ladder stays nil
    // (covered by the family-table test), so only present values clamp.
    #expect(normalize(GenRequestDraft(prompt: "p", distilledGuidance: raw)).distilledGuidance == expected)
}

// MARK: Seed

@Test func nilSeedTakesTheInjectedFallback() {
    #expect(normalize(GenRequestDraft(prompt: "p"), fallbackSeed: 777).seed == 777)
}

@Test func explicitSeedWinsOverTheFallback() {
    #expect(normalize(GenRequestDraft(prompt: "p", seed: 5), fallbackSeed: 777).seed == 5)
}

@Test func negativeSeedsClampToZeroSoSdCppNeverSeesItsOwnRandomizeSentinel() {
    #expect(normalize(GenRequestDraft(prompt: "p", seed: -1)).seed == 0)
    #expect(normalize(GenRequestDraft(prompt: "p"), fallbackSeed: -9).seed == 0)
}

// MARK: Prompt trimming

@Test func promptsAreTrimmed() {
    let request = normalize(GenRequestDraft(prompt: "  a cat \n", negativePrompt: " blurry  "))
    #expect(request.prompt == "a cat")
    #expect(request.negativePrompt == "blurry")
}
