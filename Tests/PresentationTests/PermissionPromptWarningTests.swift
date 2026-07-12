import Foundation
import Testing
import Kernel
import Contract
@testable import Presentation

// MARK: - The "GazzoMCP unresolved" warning plumbing
//
// App's boot sequence seeds `PermissionsState.promptToolUnavailableHint` when
// `resolveGazzoMCPServerBinary()` returns nil; `SessionsViewModel` reads it
// back for the Sessions pane's persistent warning strip. This asserts the
// buffer round-trip (allocate-with-hint → VM read) — everything between the
// resolver's nil (unit-tested in InfrastructureTests) and the SwiftUI strip.

@MainActor
private func kernelWithHint(_ hint: String?) -> Kernel {
    let bufferBuilder = BufferBuilder()
    bufferBuilder.allocate(SessionsState())
    bufferBuilder.allocate(ConversationState())
    bufferBuilder.allocate(PermissionsState(promptToolUnavailableHint: hint))
    bufferBuilder.allocate(SubagentsState())
    return KernelBuilder().build(buffer: bufferBuilder.build())
}

@MainActor
@Test func anUnresolvedServerHintSurfacesThroughTheSessionsViewModel() {
    let model = SessionsViewModel(kernel: kernelWithHint("GazzoMCP was not found"))
    #expect(model.permissionPromptWarning == "GazzoMCP was not found")
}

@MainActor
@Test func aResolvedServerShowsNoWarning() {
    let model = SessionsViewModel(kernel: kernelWithHint(nil))
    #expect(model.permissionPromptWarning == nil)
}
