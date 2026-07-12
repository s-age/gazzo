import Kernel
import Contract

/// Pipeline: `Infrastructure.Settings.save ▶ buffer.write(SettingsState.settings replace)`
///
/// The settings window's edit path: Presentation dispatches the *whole*
/// updated `GazzoSettings` value; the store persists it (flock-guarded,
/// atomic) and only then does the buffer reflect it — a failed write never
/// leaves `SettingsState` claiming a value the disk does not hold.

// MARK: - The pipe

/// The pipeline as a value — the payload is captured (the save's Void return
/// carries nothing, so the final effect publishes the captured value).
package func saveSettingsPipe(_ payload: GazzoSettings) -> Pipe<GazzoSettings, Void> {
    pipeline(Callable.Infrastructure.Settings.save)  // GazzoSettings -> Void
        .effect(note: "replace SettingsState.settings") { kernel, _ in
            await kernel.buffer.mutate(SettingsState.self) { $0.settings = payload }
        }
        .seal()
}

/// Executor: no pre-pipe state — the pipe publishes everything itself.
package func saveSettings(_ kernel: Kernel, _ payload: GazzoSettings) async throws {
    try await kernel.run(saveSettingsPipe(payload), payload)
}
