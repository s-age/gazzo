import Foundation
import Contract

// MARK: - Metal memory budget (FLUX watchdog-panic fix)

/// The GiB budget handed to sd.cpp's auto-fit planner when loading a FLUX
/// spec. Metal weights are *wired* (unswappable) unified memory: the
/// 2026-07-06 attempt loaded ~11.7 GB of FLUX components on a 16 GB M1 and
/// starved the whole machine into a watchdog kernel panic (no jetsam saves
/// you from wired pages). The budget caps what the planner may keep
/// GPU-resident; everything over it time-shares (per-phase load/free) or
/// falls back to CPU instead of wiring the machine to death.
///
/// Formula: `min(75% of RAM, RAM − 6 GiB)`, floored at 4 GiB —
/// - the 75% arm tracks Metal's own recommended working-set ceiling;
/// - the `RAM − 6` arm is what actually bites on small machines (16 GB →
///   10), leaving the OS + resident apps enough unwired headroom to stay
///   alive. Measured on the panicked 16 GB M1 Air (schnell q4_0, 512²/4
///   steps): an 8 GiB budget pushed the diffusion model to CPU (109 s/it);
///   10 GiB keeps every phase on Metal with `disk` params residency —
///   21.5 s/it at the same ~7.3 GB peak RSS, zero critical-pressure
///   samples, because time-share frees each phase before the next loads;
/// - the 4 GiB floor keeps an 8 GB machine planning (slow, time-shared, but
///   bounded) rather than refusing outright.
///
/// Outside the `#if canImport` guard: pure arithmetic, table-testable in the
/// stub build too (the `ImageModelCatalog` precedent).
package enum ImageGenMemoryBudget {
    package static func metalBudgetGiB(physicalMemoryBytes: UInt64) -> Int {
        let ramGiB = Double(physicalMemoryBytes) / 1_073_741_824
        return max(4, Int(min(ramGiB * 0.75, ramGiB - 6)))
    }
}

#if canImport(CStableDiffusion)
import CStableDiffusion

// MARK: - Family → sd_ctx_params_t (the one C-side seam)
//
// The single place that knows which `sd_ctx_params_t` weight-path fields a
// family fills — `SDEngine.createContext` calls in, everything else about
// the context (threads, flash attention, the `new_sd_ctx` call itself) stays
// in the engine. `#if canImport(CStableDiffusion)` wraps the whole file:
// `sd_ctx_params_t` does not exist in the stub build, and the stub engine
// never reaches a context anyway. Extending gazzo to a new architecture =
// one case in the switch below (the compiler forces it — `ImageModelFamily`
// is the axis).
enum ModelFamilyContextParams {
    /// Fill the family-dependent context fields: the weight paths from the
    /// spec's components, plus (FLUX only) the memory-placement plan that
    /// keeps a big multi-component load inside the machine's budget.
    /// Returns the `strdup`'d C strings backing the
    /// pointers — the caller must keep them alive across `new_sd_ctx` and
    /// `free` them afterwards (the engine's existing `strdup`/`defer free`
    /// discipline, widened to N strings).
    static func fillWeightPaths(
        _ params: inout sd_ctx_params_t, model: ModelRef
    ) -> [UnsafeMutablePointer<CChar>?] {
        var owned: [UnsafeMutablePointer<CChar>?] = []
        func retained(_ string: String?) -> UnsafePointer<CChar>? {
            guard let string else { return nil }
            let c = strdup(string)
            owned.append(c)
            return UnsafePointer(c)
        }
        switch model.family {
        case .sd:
            // Classic single-file checkpoint — `model_path` alone, exactly
            // the pre-FLUX behavior.
            params.model_path = retained(model.path)
        case .fluxDev, .fluxSchnell:
            // Multi-component spec: the diffusion gguf plus its companions.
            // `validateLoadable` ran before the load, so the components are
            // present; `retained(nil)` still degrades to "leave the field's
            // init default" rather than crashing if a hand-built ref slips
            // through.
            params.diffusion_model_path = retained(model.path)
            params.vae_path = retained(model.vaePath)
            params.clip_l_path = retained(model.clipLPath)
            params.t5xxl_path = retained(model.t5xxlPath)
            // Memory placement: without a budget the components load fully
            // Metal-resident and a 16 GB machine watchdog-panics (see
            // `ImageGenMemoryBudget`). `auto_fit` lets sd.cpp plan placement
            // from the model metadata against `max_vram` — resident when it
            // fits, time-share/CPU fallback when it doesn't, VAE-tiling
            // retry on decode OOM. `.sd` keeps the measured pre-FLUX
            // behavior (a 1.6 GB checkpoint never needed planning).
            params.auto_fit = true
            params.max_vram = retained(String(
                ImageGenMemoryBudget.metalBudgetGiB(
                    physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory
                )
            ))
        }
        return owned
    }
}
#endif
