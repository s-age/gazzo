import Foundation
import Testing
import Contract

// MARK: - ModelCatalog.defaultModel (the prompt tab's new-session model)
//
// Contract's pure resolutions behind the settings 4/4 defaults — tested here
// beside `ModelCatalogTests` (this target already covers Contract's catalog
// logic; a kernel is never needed).

@Test func anUnsetDefaultModelIDResolvesToTheConventionalHaiku() {
    #expect(ModelCatalog.defaultModel(GazzoSettings()) == .haiku)
}

@Test func aKnownDefaultModelIDResolvesToItsPinnedAlias() {
    let settings = GazzoSettings(defaultModelID: "claude-opus-4-8")
    #expect(ModelCatalog.defaultModel(settings) == .raw("claude-opus-4-8"))
}

@Test func aUserDefinedDefaultModelIDResolvesThroughTheEffectiveCatalog() {
    let settings = GazzoSettings(
        userModels: [
            UserModelSpec(displayName: "Mythos 5", id: "claude-mythos-5", contextWindow: 1_000_000, isLegacy: false)
        ],
        defaultModelID: "claude-mythos-5"
    )
    #expect(ModelCatalog.defaultModel(settings) == .raw("claude-mythos-5"))
}

@Test func anUnknownDefaultModelIDFallsBackToTheConventionalDefault() {
    // The stale-setting case: the user model was deleted after being picked
    // as the default. Starting a session must keep working.
    let settings = GazzoSettings(defaultModelID: "claude-vanished-9")
    #expect(ModelCatalog.defaultModel(settings) == .haiku)
}

@Test func aSinceHiddenBuiltinDefaultModelIDFallsBackToo() {
    // Hiding respects the picker: a hidden builtin no longer resolves in the
    // effective lineup, so a default pointing at it degrades to `.haiku`
    // rather than resurrecting the hidden entry.
    let settings = GazzoSettings(
        hiddenBuiltinModelIDs: ["claude-opus-4-8"],
        defaultModelID: "claude-opus-4-8"
    )
    #expect(ModelCatalog.defaultModel(settings) == .haiku)
}

// MARK: - defaultWorkingDirectory (the prompt tab's new-session directory)

@Test func anUnsetDefaultDirectoryResolvesDynamically() {
    #expect(defaultWorkingDirectory(GazzoSettings()) == usableWorkingDirectory())
}

@Test func anExistingDefaultDirectoryIsTakenVerbatim() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let settings = GazzoSettings(savedDirectories: [dir.path])
    #expect(defaultWorkingDirectory(settings) == dir.path)
}

@Test func aVanishedDefaultDirectoryFallsBackToTheDynamicResolution() {
    // The stale-setting case: the directory was deleted/renamed since being
    // picked. The send degrades to the pre-settings behavior, never fails.
    let settings = GazzoSettings(
        savedDirectories: ["/no/such/directory/gazzo-tests-\(UUID().uuidString)"]
    )
    #expect(defaultWorkingDirectory(settings) == usableWorkingDirectory())
}

@Test func aDefaultDirectoryPathThatIsAFileFallsBackToo() throws {
    // `--cwd`-shaped values must be directories — a file path (say, the user
    // pasted a file:// drop) resolves dynamically instead of handing the CLI
    // an unusable cwd.
    let file = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-tests-\(UUID().uuidString).txt")
    try Data().write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }

    let settings = GazzoSettings(savedDirectories: [file.path])
    #expect(defaultWorkingDirectory(settings) == usableWorkingDirectory())
}
