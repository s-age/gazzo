import Kernel
import Contract

/// Pipeline: `Infrastructure.Settings.load ▶ buffer.write(SettingsState.settings replace)`
///
/// Hydrates `SettingsState` from `~/.gazzo/settings.json`. Issued once at App
/// boot (`GazzoApp.init`, via `dispatch`); the
/// store falls back to `GazzoSettings()` on a missing or undecodable file, so
/// this never blocks — or fails — the boot.

/// The pipeline as a value — no payload (the store *is* the input).
package func loadSettingsPipe() -> Pipe<Void, GazzoSettings> {
    pipeline(Callable.Infrastructure.Settings.load)  // Void -> GazzoSettings
        .effect(note: "replace SettingsState.settings") { kernel, settings in
            await kernel.buffer.mutate(SettingsState.self) { $0.settings = settings }
        }
        .seal()
}

/// Executor: no pre-pipe state — the pipe publishes everything itself.
package func loadSettings(_ kernel: Kernel) async throws {
    try await kernel.run(loadSettingsPipe(), ())
}
