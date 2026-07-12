import Kernel
import Contract

/// The Circuit module's catalog — the single self-descriptive index of what this
/// orchestration layer does. The conforming devices present its surface as
/// `SpyCircuiting` / `AgentCircuiting` (so the `@callable`-generated wiring can
/// bind them); each operation delegates to its saga in the per-pipeline files
/// (`Spy/…`, `Agent/…`). Open this file to see every Circuit operation.
///
/// Saga names carry a device noun (`fetchSpySessions`, not `fetchSessions`;
/// `startAgent`, not `start`) — a catalog method delegating to a free function
/// of the *same* name would resolve the unqualified call to the method itself
/// (silent infinite recursion); see the per-saga files for the pipelines.

package struct SpyCircuit: SpyCircuiting {
    package init() {}

    package func fetchSessions(_ kernel: Kernel, _ payload: FetchSessionsPayload) async throws {
        try await fetchSpySessions(kernel, payload)
    }

    package func loadMoreSessions(_ kernel: Kernel, _ payload: LoadMoreSpySessionsPayload) async throws {
        try await loadMoreSpySessions(kernel, payload)
    }

    package func selectSession(_ kernel: Kernel, _ payload: SelectSessionPayload) async throws {
        try await selectSpySession(kernel, payload)
    }

    package func importSession(_ kernel: Kernel, _ payload: ImportSessionPayload) async throws {
        try await importSpySession(kernel, payload)
    }
}

package struct SearchCircuit: SearchCircuiting {
    package init() {}

    package func catalog(_ kernel: Kernel, _ payload: SearchCatalogPayload) async throws {
        try await searchCatalog(kernel, payload)
    }
}

package struct AgentCircuit: AgentCircuiting {
    package init() {}

    // start/resume/rewind: arm-and-launch — bound to `dispatch`, so this
    // method must return quickly regardless of how long the stream loop it
    // launches runs, or the serial CommandBus would sit blocked for the
    // run's whole lifetime (minutes). `Task { try? await … }`
    // fire-and-forgets the executor (`startAgent`/`resumeAgent`/`rewindAgent`,
    // and the pipes underneath); failures surface through
    // `ConversationState.status`/the global error banner, both written by
    // the saga's own catch. Presentation observes completion via
    // `ActiveRunsState.handles[id]`
    // (`awaitBufferCondition`, see `SessionsViewModel.awaitRunSettled`),
    // never this call's return.
    package func start(_ kernel: Kernel, _ payload: StartAgentPayload) async throws {
        Task { try? await startAgent(kernel, payload) }
    }

    package func resume(_ kernel: Kernel, _ payload: ResumeAgentPayload) async throws {
        Task { try? await resumeAgent(kernel, payload) }
    }

    package func rewind(_ kernel: Kernel, _ payload: RewindAgentPayload) async throws {
        Task { try? await rewindAgent(kernel, payload) }
    }

    package func stop(_ kernel: Kernel, _ id: SessionID) async throws {
        try await stopAgent(kernel, id)
    }
}

package struct SessionsCircuit: SessionsCircuiting {
    package init() {}

    package func hydrate(_ kernel: Kernel) async throws {
        try await hydrateManagedSessions(kernel)
    }

    package func loadConversation(_ kernel: Kernel, _ payload: LoadConversationPayload) async throws {
        try await loadSessionConversation(kernel, payload)
    }

    package func loadOlderTurns(_ kernel: Kernel, _ payload: LoadOlderTurnsPayload) async throws {
        try await loadOlderSessionTurns(kernel, payload)
    }

    package func loadToolDetail(_ kernel: Kernel, _ payload: LoadToolDetailPayload) async throws {
        try await loadSessionToolDetail(kernel, payload)
    }

    package func delete(_ kernel: Kernel, _ payload: DeleteSessionPayload) async throws {
        try await deleteSession(kernel, payload)
    }

    package func rename(_ kernel: Kernel, _ payload: RenameSessionPayload) async throws {
        try await renameSession(kernel, payload)
    }

    // arm-and-launch — same fire-and-forget
    // shape as `AgentCircuit.start`'s comment: the long-running watch loop
    // must not hold the serial CommandBus for its whole lifetime.
    // `SessionsViewModel.reconcileWatches` observes completion via
    // `WatchHandlesState.handles[id]`, never this call's return.
    package func watchSession(_ kernel: Kernel, _ id: SessionID) async throws {
        Task { try? await watchManagedSession(kernel, id) }
    }

    package func unwatchSession(_ kernel: Kernel, _ payload: UnwatchSessionPayload) async throws {
        try await unwatchManagedSession(kernel, payload)
    }
}

package struct SettingsCircuit: SettingsCircuiting {
    package init() {}

    package func load(_ kernel: Kernel) async throws {
        try await loadSettings(kernel)
    }

    package func save(_ kernel: Kernel, _ payload: GazzoSettings) async throws {
        try await saveSettings(kernel, payload)
    }
}

package struct PermissionsCircuit: PermissionsCircuiting {
    package init() {}

    package func ingest(_ kernel: Kernel) async throws {
        try await ingestPermissions(kernel)
    }

    package func respond(_ kernel: Kernel, _ payload: RespondPermissionPayload) async throws {
        try await respondPermission(kernel, payload)
    }
}

package struct ChoicesCircuit: ChoicesCircuiting {
    package init() {}

    package func ingest(_ kernel: Kernel) async throws {
        try await ingestChoices(kernel)
    }

    package func respond(_ kernel: Kernel, _ payload: RespondChoicePayload) async throws {
        try await respondChoice(kernel, payload)
    }
}

package struct FileMentionCircuit: FileMentionCircuiting {
    package init() {}

    // search: arm-and-launch — bound to `dispatch`, and one cwd's
    // `git ls-files` listing can take long enough to park the serial
    // CommandBus for every other in-flight command. Fire-and-forget the
    // executor; staleness is already guarded by `FileMentionState.generation`,
    // and the caller observes completion via `awaitBufferCondition`, never
    // this method's return.
    package func search(_ kernel: Kernel, _ payload: FileMentionSearchPayload) async throws {
        Task { try? await searchFileMentions(kernel, payload) }
    }

    package func release(_ kernel: Kernel, _ payload: FileMentionReleasePayload) async throws {
        try await releaseFileMention(kernel, payload)
    }
}

package struct ArtifactCircuit: ArtifactCircuiting {
    package init() {}

    package func scan(_ kernel: Kernel) async throws {
        try await scanArtifacts(kernel)
    }

    package func delete(_ kernel: Kernel, _ id: ArtifactID) async throws {
        try await deleteArtifact(kernel, id)
    }

    package func export(_ kernel: Kernel, _ payload: ExportArtifactPayload) async throws {
        try await exportArtifact(kernel, payload)
    }

    // arm-and-launch — same fire-and-forget
    // shape as `AgentCircuit.start`'s comment. `ArtifactViewModel.refreshOnAppear`
    // dispatches and does not wait at all (the design's own judgment: this
    // watch runs for the app's whole lifetime, so there is nothing
    // meaningful to await completion of).
    package func watch(_ kernel: Kernel) async throws {
        Task { try? await watchArtifacts(kernel) }
    }

    package func unwatch(_ kernel: Kernel, _ handle: ArtifactWatchHandle) async throws {
        try await unwatchArtifact(kernel, handle)
    }
}

package struct ModelDownloadCircuit: ModelDownloadCircuiting {
    package init() {}

    // arm-and-launch — same fire-and-forget
    // shape as `AgentCircuit.start`'s comment. `SettingsViewModel.startModelDownload`
    // observes completion via `ModelDownloadState.phase`, never this call's
    // return.
    package func download(_ kernel: Kernel, _ preset: ModelDownloadPreset) async throws {
        Task { try? await downloadModel(kernel, preset) }
    }

    package func cancel(_ kernel: Kernel) async throws {
        try await cancelModelDownload(kernel)
    }

    package func release(_ kernel: Kernel, _ handle: DownloadHandle) async throws {
        try await releaseModelDownloadHandle(kernel, handle)
    }
}

package struct ImageGenCircuit: ImageGenCircuiting {
    package init() {}

    package func listModels(_ kernel: Kernel) async throws {
        try await listImageModels(kernel)
    }
}

package struct TurnImagesCircuit: TurnImagesCircuiting {
    package init() {}

    package func materialize(_ kernel: Kernel, _ payload: MaterializeTurnImagePayload) async throws {
        try await materializeTurnImage(kernel, payload)
    }
}

package struct SubagentCircuit: SubagentCircuiting {
    package init() {}

    // arm-and-launch — same fire-and-forget
    // shape as `AgentCircuit.start`'s comment.
    // `SessionsViewModel.reconcileWatches` observes completion via
    // `SubagentsState.lastExit[id]` (a snapshot-then-wait-for-change —
    // `awaitSubagentWatchSettled`, no handle field exists on `SubagentsState`
    // to two-phase against), never this call's return.
    package func watchSubagents(_ kernel: Kernel, _ id: SessionID) async throws {
        Task { try? await watchManagedSubagents(kernel, id) }
    }

    package func loadConversation(_ kernel: Kernel, _ agentID: SessionID) async throws {
        try await loadSubagentConversation(kernel, agentID)
    }

    // arm-and-launch — same fire-and-forget
    // shape as `watchSubagents` above.
    // `SessionsViewModel.reconcileWatches` observes completion via
    // `WatchHandlesState.handles[agentID]`, never this call's return.
    package func watchTranscript(_ kernel: Kernel, _ agentID: SessionID) async throws {
        Task { try? await watchManagedSubagentTranscript(kernel, agentID) }
    }

    package func releaseConversation(_ kernel: Kernel, _ agentID: SessionID) async throws {
        try await releaseSubagentConversation(kernel, agentID)
    }
}
