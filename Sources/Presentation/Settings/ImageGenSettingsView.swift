import SwiftUI
import Contract

/// The settings imagegen tab: the
/// `GazzoMCP` process's `generate_image` knobs a user can steer without an
/// app update — per-family generation-default overrides
/// (`ImageGenSettings.familyOverrides`) plus the engine's idle-unload lease
/// (`idleUnloadSeconds`).
///
/// Every edit goes through a single seam — read
/// `model.settings`, mutate a copy, `model.save(_:)` the whole value; no new
/// dispatch path, no Presentation-side copy of the settings. `GazzoMCP` reads
/// `~/.gazzo/settings.json` fresh on every `generate_image` call, so a save
/// here reaches the next generation without a GUI restart — no notification
/// wiring needed.
///
/// Numeric overrides use a local-draft + commit-on-Enter field (the
/// `ToolTokenField`/`SpyView` search-field idiom), not a live
/// `Binding<String>` straight to the settings value: a getter that reformats
/// the canonical value on every keystroke would fight the user mid-edit
/// (the same reason `ModelsSettingsView`'s numeric fields are draft-based).
/// Blank commits `nil` (family constant applies); an unparsable non-blank
/// value is rejected by reverting the draft, never partially saved.
///
/// The tab's first section is
/// `DefaultModelSection` — `generate_image`'s resolution ladder dead-ends
/// with an actionable error once more than one model is installed and a call
/// omits `model`; this Picker gives the ladder a middle rung
/// (`ImageGenSettings.defaultModel`) without requiring an env variable per
/// session. The installed-models catalog backing the Picker is VM-local
/// state (`SettingsViewModel.installedImageModels`), loaded via a direct
/// `kernel.call` pure query — see that property's doc comment.
package struct ImageGenSettingsView: View {
    private let model: SettingsViewModel

    package init(model: SettingsViewModel) {
        self.model = model
    }

    package var body: some View {
        Form {
            ModelDownloadSection(model: model)
            DefaultModelSection(model: model)
            ForEach(ImageModelFamily.allCases, id: \.self) { family in
                FamilyOverrideSection(
                    family: family, title: Self.sectionTitle(for: family), model: model
                )
            }
            Section("Idle Unload") {
                Text("Seconds of inactivity after which the resident image model is freed. Blank uses the built-in default (the GazzoMCP process's env / 300s fallback). 0 or a negative value means never unload.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                IdleUnloadField(model: model)
            }
        }
        .formStyle(.grouped)
        .task { model.loadInstalledImageModelsOnAppear() }
    }

    /// Settings-tab section heading per family
    /// (`ArtifactView`'s meta-row label is shorter; the two are independent
    /// display strings over the same `ImageModelFamily` raw value).
    private static func sectionTitle(for family: ImageModelFamily) -> String {
        switch family {
        case .sd: "SD1.5"
        case .fluxDev: "FLUX.1-dev"
        case .fluxSchnell: "FLUX.1-schnell"
        }
    }
}

// MARK: - Model downloads

/// One-click install of the FLUX.1-schnell q4_0 preset
/// (`ModelDownloadPreset.fluxSchnellQ4` — the only preset; dev/quant
/// selection may come later). Renders straight off the observed
/// `ModelDownloadState`: idle → the Get button (+ the failure text of a
/// previous attempt, whose retry IS the same button), downloading →
/// per-component progress rows + overall bar + Cancel, completed/installed →
/// a check mark. Closing the settings window does not interrupt a running
/// download — the Task lives in `SettingsViewModel`, which App keeps for the
/// app's whole lifetime (see `SettingsViewModel.downloadTask`).
private struct ModelDownloadSection: View {
    let model: SettingsViewModel

    private let preset = ModelDownloadPreset.fluxSchnellQ4

    var body: some View {
        Section("Model Downloads") {
            switch model.modelDownload.phase {
            case .downloading(let run) where run.presetID == preset.id:
                downloading(run)
            case .completed(let presetID) where presetID == preset.id:
                installedRow
            case .failed(let presetID, let reason) where presetID == preset.id:
                if model.isModelInstalled(preset) {
                    installedRow
                } else {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.red)
                    getButton
                }
            default:
                if model.isModelInstalled(preset) {
                    installedRow
                } else {
                    getButton
                }
            }
        }
    }

    private var getButton: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button("Get \(preset.displayName) — ~\(Self.formatBytes(preset.estimatedTotalBytes))") {
                model.startModelDownload(preset)
            }
            Text("Downloads the diffusion gguf, VAE, CLIP-L and T5-XXL components into ~/.gazzo/models/\(preset.directoryName). The download continues if this window is closed.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var installedRow: some View {
        Label("\(preset.displayName) installed", systemImage: "checkmark.circle.fill")
            .foregroundStyle(.green)
    }

    private func downloading(_ run: ModelDownloadRun) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(run.components.enumerated()), id: \.offset) { _, component in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(component.role)
                            .font(.caption)
                        Spacer()
                        Text(Self.progressText(component))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    ProgressView(value: component.fraction)
                }
            }
            HStack {
                ProgressView(value: run.overallFraction)
                Text("\(Int(run.overallFraction * 100))%")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button("Cancel") {
                    model.cancelModelDownload()
                }
            }
        }
        .padding(.vertical, 4)
    }

    private static func progressText(_ component: ModelDownloadComponentProgress) -> String {
        if component.isDone {
            return "✓ \(formatBytes(component.resolvedTotalBytes))"
        }
        return "\(formatBytes(component.receivedBytes)) / \(formatBytes(component.resolvedTotalBytes))"
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: - Default model

/// `ImageGenSettings.defaultModel` — a Picker over the installed-models
/// catalog plus a leading nil row ("(resolve automatically)": the ladder
/// falls through to `GAZZO_IMAGEGEN_MODEL` / the sole-installed-model rule
/// exactly as before this field existed). The saved value is always a string
/// `resolveGenerateImageModel` can match — `ModelRef.fileName` for a plain
/// `.sd` file, the model's containing directory name for a FLUX spec (the
/// vocabulary the user installed it under; `fileName` there is only the
/// diffusion component's basename).
private struct DefaultModelSection: View {
    let model: SettingsViewModel

    var body: some View {
        Section("Default Model") {
            Text("Used by generate_image when a call omits its model argument. \"(resolve automatically)\" falls back to the GAZZO_IMAGEGEN_MODEL environment variable, then the only installed model — resolution fails actionably once more than one model is installed and nothing here is set.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker("Default Model", selection: selectionBinding) {
                Text("(resolve automatically)").tag(String?.none)
                ForEach(model.installedImageModels) { ref in
                    Text(Self.label(for: ref)).tag(String?.some(Self.value(for: ref)))
                }
                // The persisted default no longer names any installed model
                // (e.g. deleted from disk after being set) — its own row, so
                // it stays visible/selected and the user can deliberately
                // deselect it, rather than SwiftUI silently coercing the
                // selection to nil because no row's tag matches.
                if let missingDefaultModel {
                    Text("(missing) \(missingDefaultModel)").tag(String?.some(missingDefaultModel))
                }
            }
        }
    }

    private var currentDefault: String? { model.settings.imageGen.defaultModel }

    private var missingDefaultModel: String? {
        guard let currentDefault,
              !model.installedImageModels.contains(where: { Self.value(for: $0) == currentDefault })
        else { return nil }
        return currentDefault
    }

    private var selectionBinding: Binding<String?> {
        Binding(
            get: { currentDefault },
            set: { newValue in
                var settings = model.settings
                settings.imageGen.defaultModel = newValue
                model.save(settings)
            }
        )
    }

    /// The saved/matched value: the diffusion file name for `.sd`, the
    /// model directory's basename for FLUX (mirrors
    /// `resolveGenerateImageModel`'s `matches(_:_:)` directory alias).
    private static func value(for ref: ModelRef) -> String {
        guard ref.family != .sd else { return ref.fileName }
        return URL(fileURLWithPath: ref.path).deletingLastPathComponent().lastPathComponent
    }

    /// The picker's display label: the directory name is the user's own
    /// vocabulary for a FLUX install, with the diffusion file name
    /// parenthesized for disambiguation between same-named directories.
    private static func label(for ref: ModelRef) -> String {
        guard ref.family != .sd else { return ref.fileName }
        return "\(value(for: ref)) (\(ref.fileName))"
    }
}

// MARK: - One family's override fields

/// Steps / CFG / sampler / distilled-guidance overrides for one family —
/// `ImageGenFamilyOverride`'s four fields, each `nil` = "use
/// `ImageModelFamily`'s constant" (shown as the field's placeholder / a
/// dedicated Picker row so "unset" is never confused with a real zero).
private struct FamilyOverrideSection: View {
    let family: ImageModelFamily
    let title: String
    let model: SettingsViewModel

    @State private var stepsText: String
    @State private var cfgText: String
    @State private var distilledGuidanceText: String
    @State private var sampler: GenSampler?

    init(family: ImageModelFamily, title: String, model: SettingsViewModel) {
        self.family = family
        self.title = title
        self.model = model
        let override = model.settings.imageGen.familyOverrides[family] ?? ImageGenFamilyOverride()
        _stepsText = State(initialValue: override.steps.map(String.init) ?? "")
        _cfgText = State(initialValue: override.cfg.map { Self.formatDouble($0) } ?? "")
        _distilledGuidanceText = State(initialValue: override.distilledGuidance.map { Self.formatDouble($0) } ?? "")
        _sampler = State(initialValue: override.sampler)
    }

    var body: some View {
        Section(title) {
            TextField("Steps", text: $stepsText, prompt: Text("\(family.defaultSteps) (default)"))
                .onSubmit(commitSteps)
            TextField("CFG", text: $cfgText, prompt: Text("\(Self.formatDouble(family.defaultCfg)) (default)"))
                .onSubmit(commitCfg)
            Picker("Sampler", selection: samplerBinding) {
                Text("\(family.defaultSampler.rawValue) (default)").tag(GenSampler?.none)
                ForEach(GenSampler.allCases, id: \.self) { candidate in
                    Text(candidate.rawValue).tag(GenSampler?.some(candidate))
                }
            }
            TextField("Distilled Guidance", text: $distilledGuidanceText, prompt: Text(distilledGuidancePlaceholder))
                .onSubmit(commitDistilledGuidance)
        }
    }

    /// The family's own default, or "unused" when the family doesn't read
    /// the knob at all (`defaultDistilledGuidance == nil` — classic SD and
    /// schnell) — an override there would be harmlessly ignored by the
    /// engine, but the placeholder says so up front.
    private var distilledGuidancePlaceholder: String {
        if let value = family.defaultDistilledGuidance {
            "\(Self.formatDouble(value)) (default)"
        } else {
            "Unused by this family"
        }
    }

    private var currentOverride: ImageGenFamilyOverride {
        model.settings.imageGen.familyOverrides[family] ?? ImageGenFamilyOverride()
    }

    private var samplerBinding: Binding<GenSampler?> {
        Binding(
            get: { sampler },
            set: { newValue in
                sampler = newValue
                mutate { $0.sampler = newValue }
            }
        )
    }

    private func commitSteps() {
        let trimmed = stepsText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            mutate { $0.steps = nil }
            return
        }
        guard let value = Int(trimmed), value > 0 else {
            stepsText = currentOverride.steps.map(String.init) ?? ""
            return
        }
        mutate { $0.steps = value }
    }

    private func commitCfg() {
        let trimmed = cfgText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            mutate { $0.cfg = nil }
            return
        }
        guard let value = Double(trimmed), value > 0 else {
            cfgText = currentOverride.cfg.map { Self.formatDouble($0) } ?? ""
            return
        }
        mutate { $0.cfg = value }
    }

    private func commitDistilledGuidance() {
        let trimmed = distilledGuidanceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            mutate { $0.distilledGuidance = nil }
            return
        }
        guard let value = Double(trimmed), value > 0 else {
            distilledGuidanceText = currentOverride.distilledGuidance.map { Self.formatDouble($0) } ?? ""
            return
        }
        mutate { $0.distilledGuidance = value }
    }

    /// Read `model.settings`, mutate a copy of this family's override, drop
    /// the entry entirely once it's back to all-`nil` (keeps
    /// `settings.json` matching the doc comment's "a missing family = no
    /// overrides"), then `model.save(_:)` — the single settings-save seam.
    private func mutate(_ change: (inout ImageGenFamilyOverride) -> Void) {
        var settings = model.settings
        var override = settings.imageGen.familyOverrides[family] ?? ImageGenFamilyOverride()
        change(&override)
        if override == ImageGenFamilyOverride() {
            settings.imageGen.familyOverrides.removeValue(forKey: family)
        } else {
            settings.imageGen.familyOverrides[family] = override
        }
        model.save(settings)
    }

    private static func formatDouble(_ value: Double) -> String {
        String(format: "%.1f", value)
    }
}

// MARK: - Idle unload (top-level, not per-family)

/// `ImageGenSettings.idleUnloadSeconds` — same draft + commit-on-Enter shape
/// as the family fields, just not keyed by family.
private struct IdleUnloadField: View {
    let model: SettingsViewModel

    @State private var text: String

    init(model: SettingsViewModel) {
        self.model = model
        _text = State(initialValue: model.settings.imageGen.idleUnloadSeconds.map { Self.formatDouble($0) } ?? "")
    }

    var body: some View {
        TextField("Idle unload seconds", text: $text, prompt: Text("300 (default)"))
            .onSubmit(commit)
    }

    private func commit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            save(nil)
            return
        }
        guard let value = Double(trimmed) else {
            text = model.settings.imageGen.idleUnloadSeconds.map { Self.formatDouble($0) } ?? ""
            return
        }
        save(value)
    }

    private func save(_ value: Double?) {
        var settings = model.settings
        settings.imageGen.idleUnloadSeconds = value
        model.save(settings)
    }

    private static func formatDouble(_ value: Double) -> String {
        String(format: "%.0f", value)
    }
}
