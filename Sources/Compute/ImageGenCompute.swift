import Foundation
import Contract

/// The image-generation device's pure decision — request
/// normalization. Stateless, deterministic: the random fallback seed arrives
/// already minted on the payload (the `GazzoMCP` tool core injects it), so
/// every rule here is table-testable (`Tests/ComputeTests/
/// ImageGenComputeTests.swift`). The production caller is the `GazzoMCP`
/// process's `generate_image` tool, calling the struct directly — a pure
/// function needs no kernel.
package struct ImageGenCompute: ImageGenComputing {
    package init() {}

    package func normalize(_ payload: NormalizeGenRequestComputePayload) -> GenRequest {
        let draft = payload.draft
        let family = payload.family
        let override = payload.settingsOverride
        return GenRequest(
            prompt: draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines),
            negativePrompt: draft.negativePrompt.trimmingCharacters(in: .whitespacesAndNewlines),
            width: Self.normalizedDimension(draft.width),
            height: Self.normalizedDimension(draft.height),
            steps: (draft.steps ?? override.steps ?? family.defaultSteps).clamped(to: 1...150),
            seed: max(0, draft.seed ?? payload.fallbackSeed),
            cfg: (draft.cfg ?? override.cfg ?? family.defaultCfg).clamped(to: 1...30),
            distilledGuidance: (draft.distilledGuidance
                ?? override.distilledGuidance
                ?? family.defaultDistilledGuidance)?.clamped(to: 0...30),
            sampler: draft.sampler ?? override.sampler ?? family.defaultSampler
        )
    }

    // MARK: - Rules
    //
    // Every `nil` draft field resolves down the same priority ladder:
    // tool argument (draft) > settings override (`GazzoSettings.imageGen`,
    // arriving as payload data) > the family constants on
    // `ImageModelFamily`. Clamps apply to the
    // *resolved* value, whichever rung produced it.

    /// What a `nil` width/height means — 512 across every family (FLUX
    /// tolerates the same 64-multiple grid; family-specific size defaults
    /// are deliberately not part of the family table).
    private static let defaultDimension = 512

    /// Round to the nearest multiple of 64 (SD's latent-grid requirement),
    /// then clamp to 256…2048 — both bounds are themselves 64-multiples, so
    /// clamping cannot un-round.
    private static func normalizedDimension(_ raw: Int?) -> Int {
        let value = raw ?? defaultDimension
        let rounded = Int((Double(value) / 64.0).rounded()) * 64
        return rounded.clamped(to: 256...2048)
    }
}

extension Comparable {
    fileprivate func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
