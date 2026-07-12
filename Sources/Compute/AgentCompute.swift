import Foundation
import Contract

// MARK: - AgentCompute — one plan per saga (decisions & compositions folded)
//
// Pure leaf handlers behind `Callable.Compute.Agent.*`. Each saga's whole
// prepare composition is ONE symbol returning a carrier plan
// (`Contract/Model/AgentPlan.swift`) — the carrier-Return doctrine: the plan
// holds everything downstream pipe stages need, so nothing rides "alongside"
// the flow and no Circuit closure ever composes. The former single-purpose
// symbols (cwd verdicts, effective model, meta builds, the rewind anchor)
// live on as private helpers; their behavioral contracts moved onto the plan
// requirements (`Contract/Ports/Compute.swift`), where the macro lifts them
// into `Symbol.description` for the wiring graph. The `Date()`/`UUID()` mints
// (`lastResumedAt`, `Turn.id`) are arch-compute's sanctioned exception to
// determinism.

extension AgentCompute {
    package func startPlan(_ payload: StartAgentPayload) -> StartPlan {
        let cwd: String = switch payload.directive.cwdPolicy {
        case .stay: payload.cwd
        case .switchTo(let path): path
        }
        let model = Self.effectiveModel(stored: payload.model.cliValue, requested: payload.directive.modelOverride)
        let meta = SessionMeta(
            id: payload.sessionID,
            name: SessionsCompute.normalizedName(payload.name),
            labels: payload.labels,
            model: model.cliValue,
            cwd: cwd,
            lastResumedAt: Date(),
            launchOptions: payload.options.isEmpty ? nil : payload.options
        )
        return StartPlan(
            meta: meta,
            seed: [Turn(role: .user, text: payload.prompt)],
            spec: SpawnSpec(
                mode: .start(sessionID: payload.sessionID),
                prompt: payload.prompt,
                model: model,
                cwd: cwd,
                options: payload.options
            )
        )
    }

    package func resumePlan(_ payload: ResumePlanComputePayload) throws -> ResumePlan {
        let cwd: String = switch payload.directive.cwdPolicy {
        case .stay:
            payload.meta.cwd
        case .switchTo(let path):
            if path == payload.meta.cwd {
                payload.meta.cwd
            } else {
                throw CwdMismatchError(sessionCwd: payload.meta.cwd, effectiveCwd: path)
            }
        }
        let model = Self.effectiveModel(stored: payload.meta.model, requested: payload.directive.modelOverride)
        var updated = payload.meta
        updated.model = model.cliValue
        updated.labels.append(contentsOf: payload.appendLabels.filter { !updated.labels.contains($0) })
        updated.lastResumedAt = Date()
        // The tools override is call-scoped only — it merges into the spawn's
        // `effectiveOptions` field-by-field, but `updated.launchOptions`
        // (what `Sessions.save` persists) is left untouched, unlike the model
        // override just above. This asymmetry is deliberate (see
        // `ComposerDirective.toolsOverride`'s doc comment).
        var effectiveOptions = updated.launchOptions ?? LaunchOptions()
        if let allowed = payload.directive.toolsOverride?.allowedTools {
            effectiveOptions.allowedTools = allowed
        }
        if let disallowed = payload.directive.toolsOverride?.disallowedTools {
            effectiveOptions.disallowedTools = disallowed
        }
        return ResumePlan(
            meta: updated,
            followUp: Turn(role: .user, text: payload.instruction),
            spec: SpawnSpec(
                mode: .resume(sessionID: updated.id),
                prompt: payload.instruction,
                model: model,
                cwd: cwd,
                options: effectiveOptions
            )
        )
    }

    package func rewindPlan(_ payload: RewindPlanComputePayload) throws -> RewindPlan {
        let anchor = try Self.rewindAnchor(
            turns: payload.turns, editedTurnID: payload.editedTurnID, sessionID: payload.source.id
        )
        let model = Self.effectiveModel(stored: payload.source.model, requested: nil)
        let meta = SessionMeta(
            id: payload.newSessionID,
            model: model.cliValue,
            cwd: payload.source.cwd,
            lastResumedAt: Date(),
            launchOptions: payload.source.launchOptions
        )
        let inherited: [Turn]
        let mode: SpawnMode
        switch anchor {
        case .fresh:
            inherited = []
            mode = .start(sessionID: payload.newSessionID)
        case .at(let uuid, let turnCount):
            inherited = Array(payload.turns.prefix(turnCount))
            mode = .fork(sourceSessionID: payload.source.id, sessionID: payload.newSessionID, resumeAt: uuid)
        }
        return RewindPlan(
            meta: meta,
            seed: inherited + [Turn(role: .user, text: payload.instruction)],
            spec: SpawnSpec(
                mode: mode,
                prompt: payload.instruction,
                model: model,
                cwd: payload.source.cwd,
                options: payload.source.launchOptions ?? LaunchOptions()
            )
        )
    }

    package func reconciledMeta(_ payload: ReconciledMetaComputePayload) -> SessionMeta? {
        guard let minted = payload.managed.first(where: { $0.id == payload.mintedID }) else { return nil }
        return SessionMeta(
            id: payload.reportedID,
            name: minted.name,
            labels: minted.labels,
            model: minted.model,
            cwd: minted.cwd,
            lastResumedAt: minted.lastResumedAt,
            launchOptions: minted.launchOptions
        )
    }

    // MARK: Private helpers (the former single-purpose symbols)

    private static func effectiveModel(stored: String?, requested: ModelID?) -> ModelID {
        requested ?? stored.map(ModelID.from(cliValue:)) ?? .haiku
    }

    private static func rewindAnchor(turns: [Turn], editedTurnID: UUID, sessionID: SessionID) throws -> RewindAnchor {
        guard let index = turns.firstIndex(where: { $0.id == editedTurnID }),
              turns[index].role == .user
        else { throw RewindTurnNotFoundError(sessionID: sessionID) }
        guard let anchorIndex = turns[..<index].lastIndex(where: { $0.role == .assistant }) else {
            return .fresh
        }
        guard let uuid = turns[anchorIndex].sourceUUID else {
            throw RewindAnchorMissingError(sessionID: sessionID)
        }
        return .at(uuid: uuid, turnCount: anchorIndex + 1)
    }
}
