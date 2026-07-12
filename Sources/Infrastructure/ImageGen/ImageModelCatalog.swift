import Foundation
import Contract

// MARK: - ImageModelCatalog — the ~/.gazzo/models disk convention
//
// Directory scan + family detection + component resolution — everything that
// turns the on-disk layout into `ModelRef` *specs*, kept apart from the C
// boundary (`SDEngine`/`ModelFamily`) so it lives on the stub-build side of
// `#if canImport(CStableDiffusion)` too. Pure FS-stat logic, `package` (the
// `resolveGazzoMCPServerBinary` precedent) so `Tests/InfrastructureTests`
// can table-test the heuristic against temp directories.
//
// The convention:
// - a bare gguf/safetensors file = a single-file model (family `.sd`, the
//   pre-FLUX behavior, unchanged);
// - a subdirectory = a multi-component model, always treated as FLUX. Roles
//   resolve by file-name heuristic over its weight files (lowercased):
//   `t5xxl*` → t5xxl, `clip_l*` → clip_l, `ae.*` → vae, the remainder = the
//   diffusion model (loadable only when exactly one). dev/schnell splits on
//   the diffusion file name: containing "schnell" → `.fluxSchnell`, else
//   `.fluxDev`.
// - a directory that fails the heuristic is STILL listed (as a spec whose
//   `path` is the directory itself, components `nil`) — the failure is a
//   load-time `ImageGenModelSpecError` naming exactly what is missing or
//   ambiguous, not a silent omission from the catalog.
package enum ImageModelCatalog {
    /// The weight-file extensions the scan recognizes (everything else —
    /// readmes, previews — is ignored).
    private static let weightExtensions: Set<String> = ["gguf", "safetensors"]

    /// List `modelsRoot`'s models (files AND directories) as stat-only refs,
    /// name-ascending. A missing/unreadable root yields `[]`, never a throw
    /// (the `HistoryStoring.list` skip convention).
    package static func listModels(under modelsRoot: URL) -> [ModelRef] {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: modelsRoot, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return entries
            .compactMap { url -> ModelRef? in
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                    // Directory = FLUX spec — resolved or not, it is listed
                    // (the incomplete form carries the load-time verdict).
                    switch resolveFluxDirectory(url) {
                    case .success(let ref): return ref
                    case .failure: return incompleteFluxRef(directory: url)
                    }
                }
                guard weightExtensions.contains(url.pathExtension.lowercased()) else { return nil }
                return ModelRef(
                    path: url.path,
                    fileName: url.lastPathComponent,
                    sizeBytes: fileSize(url)
                )
            }
            .sorted { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
    }

    /// Resolve one model directory into a loadable FLUX spec — or the
    /// `ImageGenModelSpecError` describing exactly which companions are
    /// missing and/or why the diffusion remainder is not exactly one file.
    package static func resolveFluxDirectory(_ directory: URL) -> Result<ModelRef, ImageGenModelSpecError> {
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? [])
            .filter { weightExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

        var vae: URL?
        var clipL: URL?
        var t5xxl: URL?
        var diffusion: [URL] = []
        for file in files {
            let name = file.lastPathComponent.lowercased()
            if name.hasPrefix("t5xxl") {
                t5xxl = t5xxl ?? file
            } else if name.hasPrefix("clip_l") {
                clipL = clipL ?? file
            } else if name.hasPrefix("ae.") {
                vae = vae ?? file
            } else {
                diffusion.append(file)
            }
        }

        var missing: [String] = []
        if vae == nil { missing.append("ae.* (vae)") }
        if clipL == nil { missing.append("clip_l*") }
        if t5xxl == nil { missing.append("t5xxl*") }
        guard missing.isEmpty, diffusion.count == 1,
              let vae, let clipL, let t5xxl, let weights = diffusion.first
        else {
            return .failure(ImageGenModelSpecError(
                directory: directory.lastPathComponent,
                missingComponents: missing,
                diffusionCandidates: diffusion.map(\.lastPathComponent)
            ))
        }
        return .success(ModelRef(
            family: fluxVariant(diffusionName: weights.lastPathComponent),
            // `path`/`fileName` are the *diffusion* component — the sidecar
            // meta's `model` field records this basename (quant-replacement
            // reproducibility), never the directory name.
            path: weights.path,
            fileName: weights.lastPathComponent,
            sizeBytes: fileSize(weights),
            vaePath: vae.path,
            clipLPath: clipL.path,
            t5xxlPath: t5xxl.path
        ))
    }

    /// The load-time gate `SDEngine.loadModel` runs before touching the C
    /// boundary: a single-file family always passes; a FLUX spec must carry
    /// every component path. A spec that came out of `listModels` incomplete
    /// (its `path` is the model *directory*) — or one missing components for
    /// any other reason — re-resolves the directory so the thrown
    /// `ImageGenModelSpecError` names the precise gap.
    package static func validateLoadable(_ ref: ModelRef) throws {
        guard ref.family != .sd else { return }
        if ref.vaePath != nil, ref.clipLPath != nil, ref.t5xxlPath != nil { return }
        // Incomplete: `path` is the directory for a listing-minted spec, the
        // diffusion file otherwise — re-run the resolution on the directory
        // either way to produce the exact verdict.
        var isDirectory: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: ref.path, isDirectory: &isDirectory)
        let directory = isDirectory.boolValue
            ? URL(fileURLWithPath: ref.path, isDirectory: true)
            : URL(fileURLWithPath: ref.path).deletingLastPathComponent()
        if case .failure(let error) = resolveFluxDirectory(directory) {
            throw error
        }
        // The directory resolves NOW (files appeared since listing) but the
        // ref in hand is still the stale incomplete spec — report what the
        // stale spec lacks rather than loading half a model.
        throw ImageGenModelSpecError(
            directory: directory.lastPathComponent,
            missingComponents: [
                ref.vaePath == nil ? "ae.* (vae)" : nil,
                ref.clipLPath == nil ? "clip_l*" : nil,
                ref.t5xxlPath == nil ? "t5xxl*" : nil,
            ].compactMap { $0 },
            diffusionCandidates: isDirectory.boolValue ? [] : [ref.fileName]
        )
    }

    // MARK: - Helpers

    /// dev/schnell split — the diffusion file name (lowercased) containing
    /// "schnell" means the timestep-distilled variant; everything else is dev.
    private static func fluxVariant(diffusionName: String) -> ImageModelFamily {
        diffusionName.lowercased().contains("schnell") ? .fluxSchnell : .fluxDev
    }

    /// The catalog entry for a directory the heuristic could not resolve:
    /// `path`/`fileName` name the directory itself (so the picker and the
    /// tool's model argument can address it), components stay `nil` — the
    /// shape `validateLoadable` recognizes and converts into the named
    /// error. The family split falls back to the directory name (cosmetic —
    /// the spec never loads as-is).
    private static func incompleteFluxRef(directory: URL) -> ModelRef {
        ModelRef(
            family: fluxVariant(diffusionName: directory.lastPathComponent),
            path: directory.path,
            fileName: directory.lastPathComponent
        )
    }

    private static func fileSize(_ url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
    }
}
