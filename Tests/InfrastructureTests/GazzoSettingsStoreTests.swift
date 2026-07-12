import Foundation
import Testing
import Contract
import Infrastructure

// MARK: - Fixtures
//
// Every test builds its own temp-directory root via `makeSettingsStore(root:)`
// (the `package` factory, the module's public surface — `GazzoSettingsStore`
// itself is `internal`) and removes it afterwards. Never the real `~/.gazzo` —
// and, since the keymap migration reads `UserDefaults`, never the standard
// defaults either: every store gets a scratch suite (a fresh unique name is
// an empty suite; the migration tests plant the legacy key in theirs).

private func makeTempStore(
    legacyDefaultsSuiteName: String = "gazzo-tests-defaults-\(UUID().uuidString)"
) throws -> (store: any SettingsStoring, root: URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (makeSettingsStore(root: root, legacyDefaultsSuiteName: legacyDefaultsSuiteName), root)
}

/// A scratch `UserDefaults` suite for the migration tests — unique per test,
/// wiped by the caller's `defer` (`removePersistentDomain`), so `swift test`
/// never touches the process's real preferences.
private func makeScratchDefaults() -> (defaults: UserDefaults, suiteName: String) {
    let suiteName = "gazzo-tests-defaults-\(UUID().uuidString)"
    return (UserDefaults(suiteName: suiteName)!, suiteName)
}

/// Plant a raw `settings.json` under `root` — the decode-compat tests probe
/// what `load` does with files this store never wrote (older/newer schema,
/// corruption), so they bypass `save` on purpose.
private func plantSettingsFile(_ contents: String, under root: URL) throws {
    try contents.data(using: .utf8)!
        .write(to: root.appendingPathComponent("settings.json"))
}

// MARK: - save / load round trip

@Test func saveThenLoadRoundTripsTheSettingsValue() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    // Non-default model, tools, and prompt fields — the round trip must
    // carry real values, not just an empty default struct.
    let settings = GazzoSettings(
        userModels: [
            UserModelSpec(displayName: "Mythos 5", id: "claude-mythos-5", contextWindow: 1_000_000, isLegacy: false)
        ],
        hiddenBuiltinModelIDs: ["claude-haiku-4-5"],
        userTools: ["mcp__gazzo__ask_permission"],
        defaultAllowedTools: ["Read", "Grep"],
        defaultDisallowedTools: ["WebSearch"],
        defaultModelID: "claude-opus-4-8",
        savedDirectories: ["/Users/someone/dev"],
        keymapSwapped: true
    )

    try await store.save(settings)
    let loaded = try await store.load()

    #expect(loaded == settings)
    #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("settings.json").path))
}

@Test func saveOverwritesTheExistingFile() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }

    try await store.save(GazzoSettings())
    try await store.save(GazzoSettings())
    let loaded = try await store.load()

    #expect(loaded == GazzoSettings())
}

// MARK: - missing file → defaults (first launch must not throw)

@Test func loadFallsBackToDefaultsWhenTheFileIsMissing() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let loaded = try await store.load()

    #expect(loaded == GazzoSettings())
}

// MARK: - decode compatibility (forward/backward — see GazzoSettings' policy)

@Test func loadToleratesUnknownKeysFromANewerSchema() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    // Unknown keys are skipped while the known fields still decode — a newer
    // schema's file must not flatten today's values back to defaults.
    try plantSettingsFile(
        #"""
        {
          "fieldFromTheFuture": true, "another": [1, 2, 3],
          "userModels": [
            {"displayName": "Mythos 5", "id": "claude-mythos-5", "contextWindow": 1000000, "isLegacy": false}
          ],
          "hiddenBuiltinModelIDs": ["claude-opus-4-5"]
        }
        """#,
        under: root
    )

    let loaded = try await store.load()

    #expect(loaded.userModels == [
        UserModelSpec(displayName: "Mythos 5", id: "claude-mythos-5", contextWindow: 1_000_000, isLegacy: false)
    ])
    #expect(loaded.hiddenBuiltinModelIDs == ["claude-opus-4-5"])
}

@Test func loadToleratesAnEmptyObjectFromAnOlderSchema() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    // An older-schema file has none of today's keys — every field must
    // fall back to its default (the compat policy's `decodeIfPresent` side).
    try plantSettingsFile("{}", under: root)

    let loaded = try await store.load()

    #expect(loaded == GazzoSettings())
    #expect(loaded.userModels.isEmpty)
    #expect(loaded.hiddenBuiltinModelIDs.isEmpty)
    #expect(loaded.userTools.isEmpty)
    #expect(loaded.defaultAllowedTools.isEmpty)
    #expect(loaded.defaultDisallowedTools.isEmpty)
}

@Test func loadDefaultsAMissingFieldWhileDecodingThePresentOnes() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    // Partial files decode field-by-field — some keys present, some missing —
    // never all-or-nothing. An older-schema file in particular has none of
    // the tools fields, and must not lose its model fields over it.
    try plantSettingsFile(
        #"{"hiddenBuiltinModelIDs": ["claude-haiku-4-5"], "userTools": ["mcp__gazzo__ask_choice"]}"#,
        under: root
    )

    let loaded = try await store.load()

    #expect(loaded.hiddenBuiltinModelIDs == ["claude-haiku-4-5"])
    #expect(loaded.userModels.isEmpty)
    #expect(loaded.userTools == ["mcp__gazzo__ask_choice"])
    #expect(loaded.defaultAllowedTools.isEmpty)
    #expect(loaded.defaultDisallowedTools.isEmpty)
}

@Test func loadFallsBackToDefaultsWhenTheFileIsStructurallyUnreadable() async throws {
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try plantSettingsFile("not json at all", under: root)

    let loaded = try await store.load()

    #expect(loaded == GazzoSettings())
}

// MARK: - savedDirectories migration (the one-shot legacy `defaultDirectory` carry-over)

@Test func loadMigratesTheLegacyDefaultDirectoryKeyIntoSavedDirectories() async throws {
    // A pre-"Working Directories" file only knows the single `defaultDirectory`
    // string key — it must become `savedDirectories`' first (and only) entry.
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try plantSettingsFile(#"{"defaultDirectory": "/Users/someone/dev"}"#, under: root)

    let loaded = try await store.load()

    #expect(loaded.savedDirectories == ["/Users/someone/dev"])
}

@Test func savedDirectoriesWinsOverTheLegacyDefaultDirectoryKeyWhenBothArePresent() async throws {
    // Once a file holds `savedDirectories`, the legacy single-string key is
    // dead — the migration must not fire (a stale legacy value must not
    // resurface), mirroring the keymap migration's own precedence test.
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try plantSettingsFile(
        #"{"defaultDirectory": "/legacy/path", "savedDirectories": ["/new/path"]}"#,
        under: root
    )

    let loaded = try await store.load()

    #expect(loaded.savedDirectories == ["/new/path"])
}

// MARK: - keymap migration (the one-shot UserDefaults carry-over)

@Test func loadMigratesTheLegacyKeymapKeyOnAPreSettingsInstall() async throws {
    // The upgrade path: no settings.json yet (the store never wrote one),
    // but the pre-settings toggle lives in UserDefaults — its value must
    // carry into the loaded settings AND be persisted, so the next load no
    // longer depends on UserDefaults at all (one-shot).
    let (defaults, suiteName) = makeScratchDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    defaults.set(true, forKey: GazzoSettings.legacyKeymapDefaultsKey)
    let (store, root) = try makeTempStore(legacyDefaultsSuiteName: suiteName)
    defer { try? FileManager.default.removeItem(at: root) }

    let loaded = try await store.load()

    #expect(loaded.keymapSwapped == true)
    // The old key is left in place — just never read again…
    #expect(defaults.object(forKey: GazzoSettings.legacyKeymapDefaultsKey) != nil)
    // …which the persisted carry-over proves: wipe UserDefaults and reload.
    defaults.removeObject(forKey: GazzoSettings.legacyKeymapDefaultsKey)
    let reloaded = try await store.load()
    #expect(reloaded.keymapSwapped == true)
}

@Test func loadMigratesIntoAnOlderFileWithoutFlatteningItsFields() async throws {
    // An older-schema file has fields but no `keymapSwapped` key — the
    // migration adds the carried value while every present field survives.
    let (defaults, suiteName) = makeScratchDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    defaults.set(true, forKey: GazzoSettings.legacyKeymapDefaultsKey)
    let (store, root) = try makeTempStore(legacyDefaultsSuiteName: suiteName)
    defer { try? FileManager.default.removeItem(at: root) }
    try plantSettingsFile(#"{"userTools": ["mcp__gazzo__ask_choice"]}"#, under: root)

    let loaded = try await store.load()

    #expect(loaded.keymapSwapped == true)
    #expect(loaded.userTools == ["mcp__gazzo__ask_choice"])
}

@Test func aPersistedKeymapFieldWinsOverTheLegacyUserDefaultsKey() async throws {
    // Once settings.json holds the key — even as `false`, indistinguishable
    // from the default after decode, hence the store's raw-JSON key check —
    // UserDefaults is dead to the app: a stale `true` there must not
    // resurface.
    let (defaults, suiteName) = makeScratchDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    defaults.set(true, forKey: GazzoSettings.legacyKeymapDefaultsKey)
    let (store, root) = try makeTempStore(legacyDefaultsSuiteName: suiteName)
    defer { try? FileManager.default.removeItem(at: root) }
    try plantSettingsFile(#"{"keymapSwapped": false}"#, under: root)

    let loaded = try await store.load()

    #expect(loaded.keymapSwapped == false)
}

@Test func theMigrationNeverOverwritesAStructurallyUnreadableFile() async throws {
    // A corrupt file skips the migration write: clobbering it with defaults
    // + the carried key could destroy fields a decode fix would otherwise
    // recover. The load still answers defaults (boot must not block).
    let (defaults, suiteName) = makeScratchDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    defaults.set(true, forKey: GazzoSettings.legacyKeymapDefaultsKey)
    let (store, root) = try makeTempStore(legacyDefaultsSuiteName: suiteName)
    defer { try? FileManager.default.removeItem(at: root) }
    try plantSettingsFile("not json at all", under: root)

    let loaded = try await store.load()

    #expect(loaded == GazzoSettings())
    let contents = try String(contentsOf: root.appendingPathComponent("settings.json"), encoding: .utf8)
    #expect(contents == "not json at all")
}

@Test func loadWithoutTheLegacyKeyStaysAtTheDefaultAndWritesNothing() async throws {
    // First launch on a machine that never flipped the old toggle: no
    // migration, no file — `save` remains the file's creator.
    let (store, root) = try makeTempStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let loaded = try await store.load()

    #expect(loaded.keymapSwapped == false)
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("settings.json").path))
}
