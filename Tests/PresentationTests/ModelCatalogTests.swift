import Foundation
import Testing
import Contract

// MARK: - Fixtures
//
// `ModelCatalog.effective` and its lineup-taking `resolve`/`contextWindow`
// variants are pure Contract functions (the settings models tab's derivation
// layer) — testable with hand-built `GazzoSettings` values, no store or
// kernel. The builtin lineup referenced below is the shipped one; if a model
// retires from `ModelCatalog`, update the aliases here with it.

private let mythos = UserModelSpec(
    displayName: "Mythos 5", id: "claude-mythos-5", contextWindow: 1_000_000, isLegacy: false
)
private let opus41 = UserModelSpec(
    displayName: "Opus 4.1", id: "claude-opus-4-1", contextWindow: 200_000, isLegacy: true
)

// MARK: - effective: hidden builtins are excluded, user models merged

@Test func effectiveWithDefaultSettingsIsTheBuiltinLineup() {
    let lineup = ModelCatalog.effective(GazzoSettings())

    #expect(lineup.current == ModelCatalog.current)
    #expect(lineup.legacy == ModelCatalog.legacy)
}

@Test func effectiveExcludesHiddenBuiltinsFromTheirSection() {
    let settings = GazzoSettings(hiddenBuiltinModelIDs: ["claude-haiku-4-5", "claude-opus-4-5"])

    let lineup = ModelCatalog.effective(settings)

    #expect(!lineup.current.contains { $0.alias == "claude-haiku-4-5" })
    #expect(!lineup.legacy.contains { $0.alias == "claude-opus-4-5" })
    #expect(lineup.current.count == ModelCatalog.current.count - 1)
    #expect(lineup.legacy.count == ModelCatalog.legacy.count - 1)
}

@Test func effectiveAppendsUserModelsToTheirChosenSection() {
    let settings = GazzoSettings(userModels: [mythos, opus41])

    let lineup = ModelCatalog.effective(settings)

    #expect(lineup.current.last == ModelInfo(
        displayName: "Mythos 5", alias: "claude-mythos-5", contextWindow: 1_000_000
    ))
    #expect(lineup.legacy.last?.alias == "claude-opus-4-1")
    // The builtins are untouched by the merge.
    #expect(Array(lineup.current.dropLast()) == ModelCatalog.current)
}

// MARK: - resolve against an effective lineup

@Test func aUserModelIDResolvesAgainstTheEffectiveLineup() {
    let lineup = ModelCatalog.effective(GazzoSettings(userModels: [mythos]))

    let resolved = ModelCatalog.resolve(cliValue: "claude-mythos-5", in: lineup)

    #expect(resolved?.displayName == "Mythos 5")
    // Dated snapshot ids extend a user id as a prefix, like builtin aliases.
    #expect(ModelCatalog.resolve(cliValue: "claude-mythos-5-20260601", in: lineup)?.alias == "claude-mythos-5")
}

@Test func aHiddenBuiltinIDDoesNotResolveAgainstTheEffectiveLineup() {
    // The composer lands unresolved ids on Custom — a resume whose
    // `SessionMeta.model` names a since-hidden builtin keeps working with
    // the id verbatim instead of resurrecting the picker entry.
    let lineup = ModelCatalog.effective(GazzoSettings(hiddenBuiltinModelIDs: ["claude-haiku-4-5"]))

    #expect(ModelCatalog.resolve(cliValue: "claude-haiku-4-5", in: lineup) == nil)
    // The tier alias stops resolving too — its current-generation model is gone.
    #expect(ModelCatalog.resolve(cliValue: "haiku", in: lineup) == nil)
    // The static builtin form is the unaffected fallback.
    #expect(ModelCatalog.resolve(cliValue: "claude-haiku-4-5") != nil)
}

// MARK: - contextWindow against an effective lineup (the gauge denominator)

@Test func aUserModelsContextWindowDrivesTheGaugeDenominator() {
    let small = UserModelSpec(displayName: "Tiny", id: "claude-tiny-1", contextWindow: 32_000, isLegacy: false)
    let lineup = ModelCatalog.effective(GazzoSettings(userModels: [small]))

    #expect(ModelCatalog.contextWindow(forModel: "claude-tiny-1", in: lineup) == 32_000)
    // Unknown ids keep the conservative 200k.
    #expect(ModelCatalog.contextWindow(forModel: "claude-nobody-9", in: lineup) == 200_000)
}

@Test func aHiddenBuiltinsRecordsKeepTheirTrueWindowViaTheBuiltinFallback() {
    // Hiding is picker-only: Fable 5's 1M window must survive the hide —
    // falling through to 200k would mis-read every session it served.
    let lineup = ModelCatalog.effective(GazzoSettings(hiddenBuiltinModelIDs: ["claude-fable-5"]))

    #expect(ModelCatalog.contextWindow(forModel: "claude-fable-5", in: lineup) == 1_000_000)
}
