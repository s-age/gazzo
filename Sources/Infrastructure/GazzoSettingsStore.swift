import Foundation
import Contract

/// The gazzo-managed settings store: the single JSON file
/// `<root>/settings.json`, where `<root>` is the `~/.gazzo` directory the
/// composition root resolves and injects (tests inject a temp directory).
///
/// Access is flock-guarded through the same `.gazzo.lock` sentinel the
/// sessions store uses (`FileLock` is per open descriptor, so the two actors'
/// locks exclude each other — and the `GazzoMCP` process — on the one shared
/// file). `save` is a whole-value replace today, so its critical
/// section is `encode → write(.atomic)`; a future partial writer must
/// reload-inside-lock before mutating, same discipline as the sessions store.
///
/// Missing file and decode failure both fall back to `GazzoSettings()` —
/// settings must never stop the app from booting (see `GazzoSettings` for the
/// field-level decode-compat policy that keeps old/new files readable).
///
/// `internal` — the module's surface is the `SettingsStoring` port (Contract)
/// + the `makeSettingsStore(root:)` factory (see `Infrastructure.swift`).
actor GazzoSettingsStore {
    /// `<root>/settings.json` — created by the first `save`.
    private let settingsFile: URL
    /// Cross-process advisory lock, sentinel `.gazzo.lock` under the store root.
    private let lock: FileLock
    /// Which `UserDefaults` suite the pre-settings keymap toggle persisted in
    /// (`GazzoSettings.legacyKeymapDefaultsKey`) — read only by the one-shot
    /// `load` migration below. `nil` = the standard defaults (production);
    /// tests inject a scratch suite name so `swift test` never observes — or
    /// pollutes — real preferences (the temp-directory-root discipline,
    /// applied to `UserDefaults`; the *name* is what crosses into the actor
    /// because `UserDefaults` itself is not `Sendable`).
    private let legacyDefaultsSuiteName: String?

    init(root: URL, legacyDefaultsSuiteName: String? = nil) {
        settingsFile = root.appendingPathComponent("settings.json")
        lock = FileLock(path: root.appendingPathComponent(".gazzo.lock"))
        self.legacyDefaultsSuiteName = legacyDefaultsSuiteName
    }

    /// Read the persisted settings. Defensive against drift and absence: a
    /// missing file (first launch) or a file that fails to read/decode yields
    /// `GazzoSettings()` rather than a throw. The read takes the lock so it
    /// never observes another writer's half-written file.
    ///
    /// Also the home of the one-shot keymap migration: when the file has
    /// no `keymapSwapped` key yet but the pre-settings `UserDefaults` key
    /// holds a value, that value is carried into the settings — and written
    /// back, so it happens once — inside the same critical section as the
    /// read. The old key is left in place, just never read again.
    func load() async throws -> GazzoSettings {
        let file = settingsFile
        let legacyDefaults = legacyDefaultsSuiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        return lock.withExclusiveLock {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let data = try? Data(contentsOf: file)
            var settings = data.flatMap { try? decoder.decode(GazzoSettings.self, from: $0) } ?? GazzoSettings()

            // The keymap migration's "not persisted yet" test must look at the
            // raw JSON: the decoded struct can't tell a stored `false` from the
            // key's absence (`decodeIfPresent` flattens both to the default).
            // A file that exists but isn't a JSON object (corruption) skips the
            // migration — overwriting it here could destroy fields a decode fix
            // would otherwise recover.
            let keyedJSON = data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            // Literal on purpose: `GazzoSettings.CodingKeys` is private (and
            // synthesized raw values just repeat the property name).
            let fileHoldsKeymap = keyedJSON?["keymapSwapped"] != nil
            let fileIsMigratable = data == nil || keyedJSON != nil
            if fileIsMigratable, !fileHoldsKeymap,
               legacyDefaults.object(forKey: GazzoSettings.legacyKeymapDefaultsKey) != nil {
                settings.keymapSwapped = legacyDefaults.bool(forKey: GazzoSettings.legacyKeymapDefaultsKey)
                // Persist so the migration is one-shot: from here the file has
                // the key and later UserDefaults writes (there are none — the
                // app no longer writes the old key) can never resurface.
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                if let migrated = try? encoder.encode(settings) {
                    try? migrated.write(to: file, options: .atomic)
                }
            }
            return settings
        }
    }

    /// Persist the whole settings value: creates or overwrites
    /// `<root>/settings.json` inside the lock's critical section (atomic
    /// write), reusing the same `.iso8601` coder settings as the sessions
    /// store so every writer/reader under `~/.gazzo` agrees on the on-disk
    /// date format.
    func save(_ settings: GazzoSettings) async throws {
        try FileManager.default.createDirectory(
            at: settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let file = settingsFile
        try lock.withExclusiveLock {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(settings)
            try data.write(to: file, options: .atomic)
        }
    }
}
