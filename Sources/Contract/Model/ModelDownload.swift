import Foundation

// MARK: - ModelDownload model vocabulary
//
// The device noun is `ModelDownload` (per arch.md's "pick a noun once, reuse
// it across every ring") — fetching a curated image-model preset from its
// upstream distribution into `~/.gazzo/models/<dir>/`, the directory layout
// `ImageModelCatalog`'s heuristic already reads. Everything here is plain
// `Sendable` data: the live `URLSession`/download tasks stay inside the
// Infrastructure actor (`ModelDownloader`); only the `DownloadHandle` id and
// value-typed events cross the bus.

/// One downloadable weight component of a preset: where it comes from and —
/// the load-bearing field — what it must be **saved as**. Distribution file
/// names do not always match `ImageModelCatalog`'s role heuristic (city96's
/// t5 gguf is `t5-v1_1-xxl-encoder-Q8_0.gguf`, which `t5xxl*` never matches),
/// so the save name is where the on-disk convention is normalized.
package struct ModelDownloadComponent: Sendable, Equatable {
    /// The upstream distribution URL (a Hugging Face `resolve/main/…` link in
    /// the shipped preset; tests point `file://` URLs at fixtures).
    package let url: URL
    /// The basename the component is stored under — chosen so the installed
    /// directory satisfies `ImageModelCatalog`'s file-name heuristic
    /// (`t5xxl*` / `clip_l*` / `ae.*` / remainder = diffusion).
    package let saveName: String
    /// Display label for the progress row ("Diffusion (q4_0)", "VAE", …).
    package let role: String
    /// Upstream size, approximate — drives the pre-download disk-headroom
    /// check and the progress denominator until the real Content-Length
    /// arrives.
    package let estimatedBytes: Int64

    package init(url: URL, saveName: String, role: String, estimatedBytes: Int64) {
        self.url = url
        self.saveName = saveName
        self.role = role
        self.estimatedBytes = estimatedBytes
    }
}

/// One curated download preset: a complete multi-component model install,
/// addressed by the `~/.gazzo/models/<directoryName>/` directory it produces.
/// The only shipped preset is FLUX.1-schnell q4_0 (`fluxSchnellQ4` below) —
/// dev/quant selection may come later, so there is no preset *catalog*
/// type yet, just static values.
package struct ModelDownloadPreset: Sendable, Equatable, Identifiable {
    /// Stable identity (`"flux1-schnell-q4_0"`) — what `ModelDownloadState`
    /// keys its phases on.
    package let id: String
    /// The button/progress heading ("FLUX.1-schnell (q4_0)").
    package let displayName: String
    /// The directory the install lands in under `~/.gazzo/models/` — also
    /// what `installedImageModels` is matched against to show "installed".
    package let directoryName: String
    package let components: [ModelDownloadComponent]

    /// The disk-headroom check's base and the "~12 GB" caption's source.
    package var estimatedTotalBytes: Int64 {
        components.reduce(0) { $0 + $1.estimatedBytes }
    }

    package init(id: String, displayName: String, directoryName: String, components: [ModelDownloadComponent]) {
        self.id = id
        self.displayName = displayName
        self.directoryName = directoryName
        self.components = components
    }
}

extension ModelDownloadPreset {
    /// FLUX.1-schnell q4_0 — the one shipped preset. Component sources were
    /// checked against `vendor/stable-diffusion.cpp/docs/flux.md`:
    /// - diffusion: the doc's recommended preconverted gguf repo
    ///   (leejet/FLUX.1-schnell-gguf), q4_0 quant;
    /// - vae: the doc points at FLUX.1-dev's `ae.safetensors`, but EVERY
    ///   black-forest-labs repo answers 401 without a logged-in HF account —
    ///   dev by license gate, and (observed 2026-07-06) schnell too, despite
    ///   its Apache-2.0 weights. second-state/FLUX.1-schnell-GGUF re-hosts
    ///   the byte-identical autoencoder (content-length 335 304 388 matches)
    ///   ungated, so the preset pulls it from there;
    /// - clip_l: the doc's comfyanonymous/flux_text_encoders link, as-is;
    /// - t5xxl: the doc recommends `t5xxl_fp16.safetensors` (~9.8 GB);
    ///   city96's Q8_0 gguf re-encode halves that at negligible quality cost
    ///   and sd.cpp reads gguf text encoders — saved as `t5xxl-q8_0.gguf` to
    ///   satisfy the catalog's `t5xxl*` heuristic (the upstream basename
    ///   `t5-v1_1-xxl-encoder-Q8_0.gguf` would classify as a second
    ///   diffusion candidate and make the whole directory unloadable).
    ///
    /// Every URL verified reachable unauthenticated (HTTP 200 via HEAD) on
    /// 2026-07-06; the byte counts are that day's real Content-Lengths, not
    /// estimates — still `estimatedBytes` because upstream may re-quantize.
    package static let fluxSchnellQ4 = ModelDownloadPreset(
        id: "flux1-schnell-q4_0",
        displayName: "FLUX.1-schnell (q4_0)",
        directoryName: "flux1-schnell",
        components: [
            ModelDownloadComponent(
                url: URL(string: "https://huggingface.co/leejet/FLUX.1-schnell-gguf/resolve/main/flux1-schnell-q4_0.gguf")!,
                saveName: "flux1-schnell-q4_0.gguf",
                role: "Diffusion (q4_0)",
                estimatedBytes: 6_884_606_880
            ),
            ModelDownloadComponent(
                url: URL(string: "https://huggingface.co/second-state/FLUX.1-schnell-GGUF/resolve/main/ae.safetensors")!,
                saveName: "ae.safetensors",
                role: "VAE",
                estimatedBytes: 335_304_388
            ),
            ModelDownloadComponent(
                url: URL(string: "https://huggingface.co/comfyanonymous/flux_text_encoders/resolve/main/clip_l.safetensors")!,
                saveName: "clip_l.safetensors",
                role: "CLIP-L",
                estimatedBytes: 246_144_152
            ),
            ModelDownloadComponent(
                url: URL(string: "https://huggingface.co/city96/t5-v1_1-xxl-encoder-gguf/resolve/main/t5-v1_1-xxl-encoder-Q8_0.gguf")!,
                saveName: "t5xxl-q8_0.gguf",
                role: "T5-XXL (q8_0)",
                estimatedBytes: 5_061_584_064
            ),
        ]
    )
}

/// The identifier of one in-flight preset download — an id, not a resource:
/// the `URLSession` and its download tasks stay inside `ModelDownloader`
/// (Infrastructure); only this crosses the bus (the `StreamHandle`/
/// `ArtifactWatchHandle` rule).
package struct DownloadHandle: Sendable, Hashable {
    package let id: UUID

    package init(id: UUID = UUID()) {
        self.id = id
    }
}

/// The download loop's divert payload — which preset the run is for (the
/// publish key) plus the handle to read events from, riding through every
/// self-divert the way `StreamCursor` rides the agent stream loop.
package struct ModelDownloadCursor: Sendable, Equatable {
    package let presetID: String
    package let handle: DownloadHandle

    package init(presetID: String, handle: DownloadHandle) {
        self.presetID = presetID
        self.handle = handle
    }
}

/// One component's byte progress — what `Infrastructure.ModelDownload`'s
/// event stream relays, already throttled Infrastructure-side (≥1% growth or
/// a few hundred ms since the last emit) so the buffer is never mutated per
/// network callback.
package struct ModelDownloadProgress: Sendable, Equatable {
    /// Index into the preset's `components`.
    package let componentIndex: Int
    package let receivedBytes: Int64
    /// The response's real Content-Length when the server sent one, `nil`
    /// otherwise (the estimated size remains the denominator).
    package let totalBytes: Int64?

    package init(componentIndex: Int, receivedBytes: Int64, totalBytes: Int64?) {
        self.componentIndex = componentIndex
        self.receivedBytes = receivedBytes
        self.totalBytes = totalBytes
    }
}

/// What one download-drain iteration observed: `.progress`/`.componentDone`
/// keep the drain reading, the other three are terminal — decision *data*
/// from the Infrastructure actor, the only party that knows how the run
/// ended (the `ImageGenChunk` shape). `.cancelled` is distinct from
/// `.failed` so a user-initiated cancel never renders as an error.
package enum ModelDownloadEvent: Sendable, Equatable {
    case progress(ModelDownloadProgress)
    case componentDone(componentIndex: Int)
    case completed
    case failed(reason: String)
    case cancelled
}
