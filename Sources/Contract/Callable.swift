import Kernel

/// `Callable` — the typed, human-readable index of every dispatchable endpoint in
/// the mesh, addressed by its dispatch-key path:
/// `Callable.Infrastructure.Sessions.listManaged`, `Callable.Circuit.Spy.…`.
///
/// The path *is* the symbol id. Each `@callable("Layer.Device")` on a port
/// protocol mints a peer `…Callable` enum (the typed `Symbol`s + the generated
/// `wire`); this facade re-exposes those enums under the same `Layer.Device`
/// namespace the prefix already names, so the call site reads the dispatch key
/// directly instead of the generated type name. The leaves are `typealias`es —
/// the compiler proves each one points at a real generated enum, so the index
/// cannot drift from the ports.
package enum Callable {
    /// The orchestration layer — composing handlers that route via the kernel.
    package enum Circuit {
        package typealias Spy         = SpyCircuitingCallable
        package typealias Search      = SearchCircuitingCallable
        package typealias Agent       = AgentCircuitingCallable
        package typealias Sessions    = SessionsCircuitingCallable
        package typealias Permissions = PermissionsCircuitingCallable
        package typealias Choices     = ChoicesCircuitingCallable
        package typealias Settings    = SettingsCircuitingCallable
        package typealias FileMention = FileMentionCircuitingCallable
        package typealias Subagent    = SubagentCircuitingCallable
        package typealias Artifact    = ArtifactCircuitingCallable
        package typealias ModelDownload = ModelDownloadCircuitingCallable
        package typealias ImageGen    = ImageGenCircuitingCallable
        package typealias TurnImages  = TurnImagesCircuitingCallable
    }
    /// The computational layer — pure leaf handlers, no I/O, no kernel calls.
    package enum Compute {
        package typealias History     = HistoryComputingCallable
        package typealias Stream      = StreamComputingCallable
        package typealias Agent       = AgentComputingCallable
        package typealias Sessions    = SessionsComputingCallable
        package typealias Search      = SearchComputingCallable
        package typealias FileMention = FileMentionComputingCallable
        package typealias Subagent    = SubagentComputingCallable
        package typealias ImageGen    = ImageGenComputingCallable
        package typealias Artifact    = ArtifactComputingCallable
    }
    /// The I/O layer — leaf handlers backed by stores and the CLI process actor.
    package enum Infrastructure {
        package typealias History     = HistoryStoringCallable
        package typealias Sessions    = SessionStoringCallable
        package typealias Agent       = AgentProcessingCallable
        package typealias Permissions = PermissionsStoringCallable
        package typealias Choices     = ChoicesStoringCallable
        package typealias Settings    = SettingsStoringCallable
        package typealias Files       = FileListingCallable
        package typealias Subagent    = SubagentStoringCallable
        package typealias ImageGen    = ImageGenProcessingCallable
        package typealias Artifact    = ArtifactStoringCallable
        package typealias ModelDownload = ModelDownloadingCallable
        package typealias TurnImageCache = TurnImageCachingCallable
    }
}
