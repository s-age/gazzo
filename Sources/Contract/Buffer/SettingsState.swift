import Foundation

/// Feature-unit Store for the settings window.
///
/// Holds the one persisted `GazzoSettings` value the `~/.gazzo/settings.json`
/// store backs. Written by `Circuit.Settings` (`load` at App boot, `save` on
/// every edit); Presentation only *reads* it — the settings tabs re-render
/// off the buffer observation, no Presentation-side Observable mirrors it.
/// App must `allocate` it.
package struct SettingsState: Sendable {
    package var settings: GazzoSettings

    package init(settings: GazzoSettings = GazzoSettings()) {
        self.settings = settings
    }
}
