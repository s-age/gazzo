import Foundation
import Observation
import Kernel
import Contract

/// `Circuit.ModelDownload.download`'s completion wait —
/// `ModelDownloadState.phase` round-trips `.idle` → `.downloading` →
/// `{.completed/.failed/.idle-via-cancel}`,
/// and `startModelDownload`'s own guard (`if case .downloading = ... { return }`)
/// already ensures phase is NOT `.downloading` at dispatch time — so a naive
/// "wait until not .downloading" would resolve immediately (false positive,
/// the same pitfall `SessionsViewModel.awaitRunSettled`'s doc explains).
/// Waits for phase to become `.downloading` first (armed, bounded — the same
/// safety net for a precheck that throws before `begin` ever publishes, e.g.
/// the preset already fully installed) THEN for it to leave `.downloading`
/// again (unbounded — a real transfer can run for minutes).
@MainActor
private func awaitModelDownloadSettled(kernel: Kernel, armTimeout: Duration = .seconds(10)) async {
    let armed = await awaitBufferCondition(kernel, ModelDownloadState.self, timeout: armTimeout) {
        if case .downloading = $0.phase { return true }
        return false
    }
    guard armed else { return }
    _ = await awaitBufferCondition(kernel, ModelDownloadState.self) {
        if case .downloading = $0.phase { return false }
        return true
    }
}

/// View model for the settings window (the `Settings` scene's TabView).
///
/// Same membrane as the other VMs: `settings` reads `SettingsState`
/// observably — the buffer is the single source of truth, hydrated at App
/// boot by `Circuit.Settings.load` and kept current by every save's final
/// effect; no Presentation-side copy of the value exists. Edits dispatch the
/// *whole* updated `GazzoSettings` (fire-and-forget — persistence failures
/// surface via the kernel's error sink, and the buffer keeps the last
/// persisted value because the save pipe publishes only after the write).
///
/// Additional settings sections (models / tools / prompt) add their fields
/// to `GazzoSettings` and edit them through `save(_:)` here — one seam, no
/// new dispatch paths.
@Observable
@MainActor
package final class SettingsViewModel {
    /// The persisted settings, read observably — evaluated during SwiftUI
    /// body, so every tab re-renders when a load/save pipe mutates the slot.
    package var settings: GazzoSettings { kernel.buffer.read(SettingsState.self).settings }

    /// Installed image-generation models (imagegen tab's Default Model
    /// picker) — read observably from `ImageModelsState`: the listing lives
    /// behind `Circuit.ImageGen.listModels`, a `dispatch` endpoint with
    /// nowhere else to publish into.
    package var installedImageModels: [ModelRef] {
        kernel.buffer.read(ImageModelsState.self).installed
    }

    private var didLoadInstalledImageModels = false

    /// The model-download slot, read observably — the imagegen tab's Model
    /// Downloads section renders straight off it.
    package var modelDownload: ModelDownloadState {
        kernel.buffer.read(ModelDownloadState.self)
    }

    /// The in-flight download's `Task` — the `runTasks` pattern applied to
    /// the settings window. Held by THIS view model, which App constructs
    /// once and keeps for the app's whole lifetime, so **closing the
    /// settings window does not cancel the download** — the transfer keeps
    /// running and the section shows live progress on reopen. The handle is
    /// never cancelled here (Cancel goes through the dispatch below);
    /// quit-time process teardown ends it with everything else.
    private var downloadTask: Task<Void, Never>?

    private let kernel: Kernel

    package init(kernel: Kernel) {
        self.kernel = kernel
    }

    /// Persist an edited settings value: fire-and-forget dispatch of
    /// `Circuit.Settings.save` with the whole updated `GazzoSettings`.
    package func save(_ settings: GazzoSettings) {
        kernel.dispatch(Callable.Circuit.Settings.save, settings)
    }

    /// First-appearance load of the installed-models catalog for the
    /// imagegen tab's Default Model picker — deduped across a SwiftUI
    /// `.task`'s re-fires (the `ArtifactViewModel.refreshOnAppear` idiom).
    package func loadInstalledImageModelsOnAppear() {
        guard !didLoadInstalledImageModels else { return }
        didLoadInstalledImageModels = true
        reloadInstalledImageModels()
    }

    /// Re-list `~/.gazzo/models` unconditionally — the first-appearance load
    /// above and the download completion's refresh share this one path, so a
    /// freshly installed preset shows up in the Default Model picker without
    /// reopening the window. Fire-and-forget `dispatch` —
    /// `Circuit.ImageGen.listModels` publishes into `ImageModelsState`
    /// (`installedImageModels`, above); a short op, not arm-and-launch, so
    /// there is nothing to await completion of here (the picker simply
    /// re-renders once the buffer updates, same as any other observed state).
    /// Failure (e.g. a stub build with no sd.cpp libs) leaves the catalog at
    /// its previous value — the picker still shows the persisted default as
    /// "(missing)", so a failed listing never blocks the tab.
    package func reloadInstalledImageModels() {
        kernel.dispatch(Callable.Circuit.ImageGen.listModels, ())
    }

    /// Whether the preset's target directory already holds an install —
    /// matched against the listed catalog: a complete FLUX spec's `path`
    /// names the diffusion file *inside* the directory, an incomplete one
    /// names the directory itself (its `fileName` is the directory's
    /// basename), so both spellings are checked.
    package func isModelInstalled(_ preset: ModelDownloadPreset) -> Bool {
        installedImageModels.contains { ref in
            ref.fileName == preset.directoryName
                || URL(fileURLWithPath: ref.path).deletingLastPathComponent().lastPathComponent
                    == preset.directoryName
        }
    }

    /// Start one preset download — the long-running saga driven via
    /// `dispatch` + `awaitModelDownloadSettled` (arm-and-launch;
    /// `ModelDownloadCircuit.download` itself fire-and-forgets the transfer
    /// so the serial `CommandBus` is never parked for its whole lifetime,
    /// see that method's doc comment in `Sources/Circuit/Circuit.swift`)
    /// from a VM-held `Task`. Deduped on
    /// the observed buffer slot: `.downloading` IS the pending marker,
    /// settled by the loop's terminal transitions. When the saga ends —
    /// however it ends — the installed-models catalog reloads (harmless on
    /// failure/cancel; on completion it puts the new install into the
    /// Default Model picker).
    package func startModelDownload(_ preset: ModelDownloadPreset) {
        if case .downloading = modelDownload.phase { return }
        let kernel = kernel
        downloadTask = Task {
            kernel.dispatch(Callable.Circuit.ModelDownload.download, preset)
            await awaitModelDownloadSettled(kernel: kernel)
            self.reloadInstalledImageModels()
        }
    }

    /// Cancel the in-flight download — a short command on the normal
    /// dispatch path (`Circuit.Agent.stop`'s shape): the saga fetches the
    /// handle from `ModelDownloadState` itself, settles `.idle` before the
    /// Infrastructure cancel, and the loop's Task above ends on its own
    /// terminal event.
    package func cancelModelDownload() {
        kernel.dispatch(Callable.Circuit.ModelDownload.cancel, ())
    }
}
