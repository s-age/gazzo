import Foundation
import Testing
import Kernel
import Contract
@testable import Presentation

// MARK: - `SessionsViewModel.modelDisplayName(for:)` — alias → catalog display name
//
// Same minimal-kernel fixture idiom as `SessionsTabsTests.makeModelAndKernel`,
// with `SettingsState` also allocated (unused by that file since none of its
// exercised paths touch settings) so `modelDisplayName` can read the
// `ModelCatalog.effective(_:)` lineup it resolves against.

@MainActor
private func makeModel(
    sessions: [SessionMeta] = [],
    settings: GazzoSettings = GazzoSettings()
) -> SessionsViewModel {
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(SessionsState(sessions: sessions))
    bufferBuilder.allocate(ConversationState())
    bufferBuilder.allocate(ActiveRunsState())
    bufferBuilder.allocate(WatchHandlesState())
    bufferBuilder.allocate(PermissionsState())
    bufferBuilder.allocate(ChoicesState())
    bufferBuilder.allocate(SettingsState(settings: settings))
    bufferBuilder.allocate(SubagentsState())
    let builder = KernelBuilder()
    let kernel = builder.build(buffer: bufferBuilder.build())
    return SessionsViewModel(kernel: kernel)
}

private func meta(_ id: SessionID, model: String?) -> SessionMeta {
    SessionMeta(id: id, model: model, cwd: "/tmp/gazzo-tests")
}

@MainActor
@Test func modelDisplayNameResolvesTheAliasToTheCatalogsDisplayName() {
    let model = makeModel()
    #expect(model.modelDisplayName(for: meta("s1", model: "claude-sonnet-5")) == "Sonnet 5")
}

@MainActor
@Test func modelDisplayNameFallsBackToTheRawAliasForAnUnresolvableModel() {
    let model = makeModel()
    #expect(model.modelDisplayName(for: meta("s1", model: "claude-deleted-user-model")) == "claude-deleted-user-model")
}

@MainActor
@Test func modelDisplayNameReturnsNilWhenMetaHasNoModel() {
    let model = makeModel()
    #expect(model.modelDisplayName(for: meta("s1", model: nil)) == nil)
}

@MainActor
@Test func modelDisplayNameHonorsHiddenBuiltinsAndUserModels() {
    // A hidden builtin no longer resolves through `effective` — its alias
    // round-trips raw, proving `modelDisplayName` consults the settings-driven
    // lineup (`ModelCatalog.effective`) rather than the fixed `resolve(cliValue:)`
    // builtin form, which would still resolve it.
    let hiddenBuiltin = GazzoSettings(hiddenBuiltinModelIDs: ["claude-sonnet-5"])
    let hiddenModel = makeModel(settings: hiddenBuiltin)
    #expect(hiddenModel.modelDisplayName(for: meta("s1", model: "claude-sonnet-5")) == "claude-sonnet-5")

    // A user-defined model, absent from the builtin lineup entirely, resolves
    // only because `effective` merges it in.
    let withUserModel = GazzoSettings(userModels: [
        UserModelSpec(displayName: "Mythos 5", id: "claude-mythos-5", contextWindow: 1_000_000, isLegacy: false),
    ])
    let userModel = makeModel(settings: withUserModel)
    #expect(userModel.modelDisplayName(for: meta("s1", model: "claude-mythos-5")) == "Mythos 5")
}
