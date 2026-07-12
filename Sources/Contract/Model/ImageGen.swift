import Foundation

// MARK: - ImageGen model vocabulary
//
// The local image-generation device. Everything here is plain `Sendable`
// data — the `sd_ctx_t*` and the raw RGB buffers never leave the
// Infrastructure actor (`SDEngine`); only ids and value types cross the
// actor boundary. The caller is the `GazzoMCP` process's `generate_image`
// tool, which drives the engine directly (no kernel).

/// One generation job's identity. The `GazzoMCP` tool mints it (one UUID per
/// `generate_image` call); it doubles as the output basename
/// (`~/.gazzo/images/<jobID>.png` + `<jobID>.json`).
package typealias GenJobID = String

/// Which model architecture family a picker model belongs to.
/// stable-diffusion.cpp's C API is identical across
/// families; the only differences are (1) the on-disk shape (single file vs
/// `ModelRef`'s multi-component spec) and (2) the generation defaults (the
/// per-family table below, which `Compute.ImageGen.normalize` resolves
/// against). Extending gazzo to a new architecture = one case here plus its
/// rows in the defaults table. Raw values are the persisted spelling
/// (sidecar meta's `family`, settings' override keys) — do not rename.
package enum ImageModelFamily: String, Sendable, Equatable, Codable, CaseIterable {
    /// Classic single-file Stable Diffusion checkpoints (SD1.5 era) — the
    /// rescue default for records written before the field existed.
    case sd = "sd"
    /// FLUX.1-dev — guidance-distilled: cfg pinned to 1 (which makes the
    /// negative prompt a no-op in sd.cpp), steered by `distilledGuidance`
    /// instead.
    case fluxDev = "flux-dev"
    /// FLUX.1-schnell — timestep-distilled down to 4 steps; like dev it runs
    /// at cfg 1, but the distilled-guidance knob is unused.
    case fluxSchnell = "flux-schnell"
}

// MARK: Family generation defaults
//
// What a `nil` draft field means, per family — the lowest rung of
// `normalize`'s priority ladder (tool argument > settings override > this
// table). Constants live on the enum so adding a family cannot forget its
// rows (every switch below must be exhaustive).

extension ImageModelFamily {
    /// Default sampler steps: SD1.5's conventional 20; FLUX.1-dev's
    /// recommended 28; schnell is distilled to 4.
    package var defaultSteps: Int {
        switch self {
        case .sd: 20
        case .fluxDev: 28
        case .fluxSchnell: 4
        }
    }

    /// Default `txt_cfg`. FLUX.1 is guidance-distilled — cfg stays 1.0
    /// (sd.cpp then skips the unconditional pass, so the negative prompt has
    /// no effect); classic SD keeps the conventional 7.0.
    package var defaultCfg: Double {
        switch self {
        case .sd: 7.0
        case .fluxDev, .fluxSchnell: 1.0
        }
    }

    /// Default sampler: `.automatic` leaves sd.cpp's model-default sentinel
    /// in place for classic SD; FLUX.1 asks for euler explicitly (the
    /// upstream-recommended sampler for both variants).
    package var defaultSampler: GenSampler {
        switch self {
        case .sd: .automatic
        case .fluxDev, .fluxSchnell: .euler
        }
    }

    /// Default distilled-guidance value — FLUX.1-dev's steering knob
    /// (upstream-recommended 3.5). `nil` = the family does not use the knob
    /// (classic SD and schnell), leaving sd.cpp's own default untouched.
    package var defaultDistilledGuidance: Double? {
        switch self {
        case .fluxDev: 3.5
        case .sd, .fluxSchnell: nil
        }
    }
}

/// One family's user-set generation-default overrides — the value shape both
/// `GazzoSettings.imageGen` persists (per family) and
/// `NormalizeGenRequestComputePayload` carries into `normalize`. Every field
/// Optional: `nil` = no override, the family constant applies. Sits on the
/// middle rung of the priority ladder: tool argument (draft) > this >
/// family default.
package struct ImageGenFamilyOverride: Sendable, Equatable, Codable {
    package var steps: Int?
    package var cfg: Double?
    package var sampler: GenSampler?
    package var distilledGuidance: Double?

    package init(
        steps: Int? = nil,
        cfg: Double? = nil,
        sampler: GenSampler? = nil,
        distilledGuidance: Double? = nil
    ) {
        self.steps = steps
        self.cfg = cfg
        self.sampler = sampler
        self.distilledGuidance = distilledGuidance
    }
}

/// One picker model under `~/.gazzo/models`, as a *model spec*: which family
/// it is and where each weight component lives. Stat-only — nothing is read
/// until `loadModel`. Classic SD is the degenerate form (family `.sd`,
/// `path` alone, every component `nil`); FLUX.1 splits into four components
/// (diffusion gguf + vae + clip_l + t5xxl). *Resolving* components on disk
/// is the catalog's job — this value only records the outcome.
package struct ModelRef: Sendable, Equatable, Hashable, Codable, Identifiable {
    /// Which architecture family the spec describes — selects the
    /// generation-defaults table and how the engine fills
    /// `sd_ctx_params_t` (`model_path` vs `diffusion_model_path` + friends).
    package let family: ImageModelFamily
    /// Absolute path to the main diffusion weights — the whole checkpoint
    /// for `.sd`, the diffusion gguf for FLUX.
    package let path: String
    /// The diffusion component's basename — the picker's display string and
    /// the sidecar meta's `model` field.
    package let fileName: String
    /// On-disk size of the diffusion component, for the picker's subtitle.
    /// `nil` when the stat failed.
    package let sizeBytes: Int64?
    /// FLUX's autoencoder (`ae.safetensors`) — `vae_path`. `nil` for
    /// single-file families.
    package let vaePath: String?
    /// FLUX's CLIP-L text encoder (`clip_l.safetensors`) — `clip_l_path`.
    /// `nil` for single-file families.
    package let clipLPath: String?
    /// FLUX's T5-XXL text encoder — `t5xxl_path`. `nil` for single-file
    /// families.
    package let t5xxlPath: String?

    package var id: String { path }

    package init(
        family: ImageModelFamily,
        path: String,
        fileName: String,
        sizeBytes: Int64? = nil,
        vaePath: String? = nil,
        clipLPath: String? = nil,
        t5xxlPath: String? = nil
    ) {
        self.family = family
        self.path = path
        self.fileName = fileName
        self.sizeBytes = sizeBytes
        self.vaePath = vaePath
        self.clipLPath = clipLPath
        self.t5xxlPath = t5xxlPath
    }

    /// The degenerate single-file form — family `.sd`, diffusion component
    /// only. Kept for call sites using the flat `~/.gazzo/
    /// models` listing shape; the family-aware catalog uses the full init.
    package init(path: String, fileName: String, sizeBytes: Int64? = nil) {
        self.init(family: .sd, path: path, fileName: fileName, sizeBytes: sizeBytes)
    }

    private enum CodingKeys: String, CodingKey {
        case family, path, fileName, sizeBytes, vaePath, clipLPath, t5xxlPath
    }

    /// Decode rescue for refs serialized before the spec fields existed:
    /// `family` defaults to `.sd`, every component to `nil` — exactly the
    /// degenerate form such a ref described. Encoding stays synthesized.
    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        family = try container.decodeIfPresent(ImageModelFamily.self, forKey: .family) ?? .sd
        path = try container.decode(String.self, forKey: .path)
        fileName = try container.decode(String.self, forKey: .fileName)
        sizeBytes = try container.decodeIfPresent(Int64.self, forKey: .sizeBytes)
        vaePath = try container.decodeIfPresent(String.self, forKey: .vaePath)
        clipLPath = try container.decodeIfPresent(String.self, forKey: .clipLPath)
        t5xxlPath = try container.decodeIfPresent(String.self, forKey: .t5xxlPath)
    }
}

/// Which sampler the generation asks for. `.automatic` leaves
/// stable-diffusion.cpp's model-default sentinel in place; the raw values are
/// both the sidecar-JSON spelling and the picker's display string.
package enum GenSampler: String, Sendable, Equatable, Codable, CaseIterable {
    case automatic = "auto"
    case euler = "euler"
    case eulerA = "euler_a"
    case heun = "heun"
    case dpmpp2m = "dpm++2m"
    case lcm = "lcm"
}

/// The raw request as it arrives from a `generate_image` tool call, before
/// normalization. `nil` fields mean "use the default"
/// (`Compute.ImageGen.normalize` fills them).
package struct GenRequestDraft: Sendable, Equatable {
    package let prompt: String
    package let negativePrompt: String
    package let width: Int?
    package let height: Int?
    package let steps: Int?
    /// `nil` = randomize — the pipe's head stage injects the random fallback
    /// (`NormalizeGenRequestComputePayload.fallbackSeed`), keeping the
    /// normalize Compute itself deterministic and table-testable.
    package let seed: Int64?
    package let cfg: Double?
    /// FLUX.1-dev's distilled-guidance steering knob (`nil` = resolve from
    /// the settings override / family table). Harmlessly ignored by families
    /// that don't use it — normalization resolves it uniformly, the engine
    /// decides whether to apply it.
    package let distilledGuidance: Double?
    package let sampler: GenSampler?

    package init(
        prompt: String,
        negativePrompt: String = "",
        width: Int? = nil,
        height: Int? = nil,
        steps: Int? = nil,
        seed: Int64? = nil,
        cfg: Double? = nil,
        distilledGuidance: Double? = nil,
        sampler: GenSampler? = nil
    ) {
        self.prompt = prompt
        self.negativePrompt = negativePrompt
        self.width = width
        self.height = height
        self.steps = steps
        self.seed = seed
        self.cfg = cfg
        self.distilledGuidance = distilledGuidance
        self.sampler = sampler
    }
}

/// The normalized generation request — every field concrete, sizes already
/// rounded to the SD-required 64 multiple, defaults filled. What
/// `Infrastructure.ImageGen.startGeneration` executes verbatim and the
/// sidecar meta records.
package struct GenRequest: Sendable, Equatable, Codable {
    package let prompt: String
    package let negativePrompt: String
    package let width: Int
    package let height: Int
    package let steps: Int
    package let seed: Int64
    package let cfg: Double
    /// The resolved distilled-guidance value (FLUX.1-dev). `nil` = the
    /// family does not use the knob and nothing overrode it — the engine
    /// leaves sd.cpp's own default untouched. The one deliberate exception
    /// to "every field concrete": `nil` *is* the concrete "unused" verdict.
    package let distilledGuidance: Double?
    package let sampler: GenSampler

    package init(
        prompt: String, negativePrompt: String,
        width: Int, height: Int, steps: Int,
        seed: Int64, cfg: Double, distilledGuidance: Double? = nil,
        sampler: GenSampler
    ) {
        self.prompt = prompt
        self.negativePrompt = negativePrompt
        self.width = width
        self.height = height
        self.steps = steps
        self.seed = seed
        self.cfg = cfg
        self.distilledGuidance = distilledGuidance
        self.sampler = sampler
    }
}

/// The normalize decision's input: the raw draft, the pre-minted random
/// seed the pipe's head stage injected, and the family context that fills
/// the draft's `nil`s. The randomness stays OUT of Compute (whose table
/// tests need determinism) — `normalize` only *chooses*
/// `draft.seed ?? fallbackSeed`. Settings likewise arrive as data: the
/// caller reads `GazzoSettings.imageGen` and puts the resolved family's
/// override here, so Compute stays pure.
package struct NormalizeGenRequestComputePayload: Sendable, Equatable {
    package let draft: GenRequestDraft
    package let fallbackSeed: Int64
    /// Which family's defaults table backfills the draft — the resolved
    /// model's family. Defaulted to `.sd` so callers that don't specify a
    /// family keep classic-SD behavior.
    package let family: ImageModelFamily
    /// The user's per-family settings override (`GazzoSettings.imageGen`) —
    /// the middle rung of the priority ladder (draft > this > family
    /// constant). Default = no overrides.
    package let settingsOverride: ImageGenFamilyOverride

    package init(
        draft: GenRequestDraft,
        fallbackSeed: Int64,
        family: ImageModelFamily = .sd,
        settingsOverride: ImageGenFamilyOverride = ImageGenFamilyOverride()
    ) {
        self.draft = draft
        self.fallbackSeed = fallbackSeed
        self.family = family
        self.settingsOverride = settingsOverride
    }
}

/// Where a generation request came from — recorded into the sidecar meta so
/// the Artifact browser can attribute images. `.gui` is kept so sidecars
/// written before the `GazzoMCP` tool existed still decode; every
/// new generation comes from the `GazzoMCP` tool as `.mcp` with its session
/// id when known.
package enum GenOrigin: String, Sendable, Equatable, Codable {
    case gui
    case mcp
}

/// What `SDEngine.startGeneration` receives: the normalized
/// request plus the job's identity and attribution — everything the engine
/// needs to run, write the PNG + sidecar, and publish events under the right
/// job key.
package struct StartGenerationPayload: Sendable, Equatable {
    package let jobID: GenJobID
    package let request: GenRequest
    package let origin: GenOrigin
    package let originSessionID: String?

    package init(
        jobID: GenJobID,
        request: GenRequest,
        origin: GenOrigin = .gui,
        originSessionID: String? = nil
    ) {
        self.jobID = jobID
        self.request = request
        self.origin = origin
        self.originSessionID = originSessionID
    }
}

/// One sampler step's progress — what the engine's global
/// `sd_set_progress_callback` trampoline relays, one event per step.
package struct GenProgress: Sendable, Equatable {
    package let step: Int
    package let steps: Int
    /// Seconds since the generation started (engine-clocked — the C callback
    /// itself only reports per-iteration time).
    package let elapsedSeconds: Double

    package init(step: Int, steps: Int, elapsedSeconds: Double) {
        self.step = step
        self.steps = steps
        self.elapsedSeconds = elapsedSeconds
    }
}

/// One finished generation: where the PNG landed plus the request/meta that
/// produced it — the gallery's row and the sidecar's in-memory twin.
package struct GenResult: Sendable, Equatable {
    package let jobID: GenJobID
    /// Absolute path of the written PNG (`~/.gazzo/images/<jobID>.png`).
    package let imagePath: String
    package let request: GenRequest
    /// The loaded model's file name at generation time.
    package let model: String
    package let durationSeconds: Double
    package let createdAt: Date

    package init(
        jobID: GenJobID, imagePath: String, request: GenRequest,
        model: String, durationSeconds: Double, createdAt: Date
    ) {
        self.jobID = jobID
        self.imagePath = imagePath
        self.request = request
        self.model = model
        self.durationSeconds = durationSeconds
        self.createdAt = createdAt
    }
}

/// The sidecar meta written next to every PNG
/// (`~/.gazzo/images/<jobID>.json`, temp+rename — a concurrent reader never
/// sees a torn file). The later browser/MCP cards read these; the field set
/// is their contract. Codable spelling is the JSON schema — do not rename
/// fields casually.
package struct GenImageMeta: Sendable, Equatable, Codable {
    package let id: GenJobID
    package let prompt: String
    package let negativePrompt: String
    /// The generating model's file name — by convention the *diffusion*
    /// component's basename (`ModelRef.fileName`): the whole checkpoint for
    /// `.sd`, the diffusion gguf for a multi-component FLUX spec (the
    /// companion vae/clip/t5 names are derivable from the family and add
    /// nothing to attribution).
    package let model: String
    /// Which architecture family generated the image. Sidecars without
    /// this key decode as `.sd`, which matches every one of them.
    package let family: ImageModelFamily
    package let width: Int
    package let height: Int
    package let steps: Int
    package let seed: Int64
    package let cfg: Double
    /// The distilled-guidance value the run used (FLUX.1-dev), `nil` when
    /// the family doesn't use the knob — and for every sidecar written
    /// before this field existed.
    package let distilledGuidance: Double?
    package let sampler: GenSampler
    package let durationSec: Double
    package let origin: GenOrigin
    package let originSessionID: String?
    package let createdAt: Date

    package init(
        id: GenJobID, prompt: String, negativePrompt: String, model: String,
        family: ImageModelFamily, width: Int, height: Int, steps: Int,
        seed: Int64, cfg: Double, distilledGuidance: Double?,
        sampler: GenSampler, durationSec: Double, origin: GenOrigin,
        originSessionID: String?, createdAt: Date
    ) {
        self.id = id
        self.prompt = prompt
        self.negativePrompt = negativePrompt
        self.model = model
        self.family = family
        self.width = width
        self.height = height
        self.steps = steps
        self.seed = seed
        self.cfg = cfg
        self.distilledGuidance = distilledGuidance
        self.sampler = sampler
        self.durationSec = durationSec
        self.origin = origin
        self.originSessionID = originSessionID
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, prompt, negativePrompt, model, family, width, height, steps
        case seed, cfg, distilledGuidance, sampler, durationSec, origin
        case originSessionID, createdAt
    }

    /// Decode rescue for sidecars written before these fields existed:
    /// `family` and `distilledGuidance` are `decodeIfPresent` (missing → `.sd` /
    /// `nil`), so every existing `~/.gazzo/images/*.json` keeps decoding.
    /// Encoding stays synthesized — new sidecars always carry `family`
    /// (`distilledGuidance` still omits when `nil`, as optionals do).
    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(GenJobID.self, forKey: .id)
        prompt = try container.decode(String.self, forKey: .prompt)
        negativePrompt = try container.decode(String.self, forKey: .negativePrompt)
        model = try container.decode(String.self, forKey: .model)
        family = try container.decodeIfPresent(ImageModelFamily.self, forKey: .family) ?? .sd
        width = try container.decode(Int.self, forKey: .width)
        height = try container.decode(Int.self, forKey: .height)
        steps = try container.decode(Int.self, forKey: .steps)
        seed = try container.decode(Int64.self, forKey: .seed)
        cfg = try container.decode(Double.self, forKey: .cfg)
        distilledGuidance = try container.decodeIfPresent(Double.self, forKey: .distilledGuidance)
        sampler = try container.decode(GenSampler.self, forKey: .sampler)
        durationSec = try container.decode(Double.self, forKey: .durationSec)
        origin = try container.decode(GenOrigin.self, forKey: .origin)
        originSessionID = try container.decodeIfPresent(String.self, forKey: .originSessionID)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
    }
}

/// What one generation-drain iteration observed: `.progress` keeps the drain
/// reading, the other three are terminal. Decision *data* from the engine —
/// the only party that knows how the run ended. The `GazzoMCP` tool's drain
/// loop reads these via `nextEvent` until a terminal chunk.
package enum ImageGenChunk: Sendable, Equatable {
    case progress(GenProgress)
    case finished(GenResult)
    case failed(reason: String)
    case cancelled
}
