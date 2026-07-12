// Scoped import — see WatchSubagents.swift's own header comment: a whole-module
// `import Foundation` puts Foundation's `Pipe` class in unqualified scope
// alongside Kernel's `Pipe<I, O>`, colliding. Only `Date` is needed here (the
// `SessionFileRef.modifiedAt` this file mints directly, per its own doc
// comment on why no real mtime is available before `index` runs).
import struct Foundation.Date
import Kernel
import Contract

/// The reload stage sequence one-shot `loadSubagentConversationPipe` and
/// watch-mode `reloadSubagentTranscriptPipe` (`TranscriptWatchLoop.swift`)
/// share — the `appendingSharedReloadStages`
/// (`Sessions/ReloadConversationStages.swift`) idiom applied to a subagent's
/// own transcript.
///
/// **Deliberately NOT `appendingSharedReloadStages`**: that extension's head
/// is `Infrastructure.Sessions.resolve ▶ Infrastructure.History.resolveRef` —
/// a subagent has no `~/.gazzo` managed record and no project-cwd to resolve
/// against, so those two stages do not apply here. Instead
/// `SubagentMeta.transcriptPath` (resolved directly from `SubagentsState`,
/// a buffer read) builds the `SessionFileRef` outright.
///
/// **Deliberately no digest-or-skip verdict** (`Compute.Sessions.hydrationVerdict`'s
/// role for managed sessions): that optimization compares the file's real
/// on-disk mtime against the last digest's stamp, but the mtime this
/// extension would compare against is only known AFTER
/// `Infrastructure.History.index` runs — Circuit cannot stat the file itself
/// (existence/mtime checks are I/O, `arch-circuit.md`) to get one beforehand
/// without a wasted round trip. Always re-indexing+re-digesting on every
/// reload/one-shot load is the accepted simplification (subagent transcripts
/// are small; the watch loop only re-arms this stage on an actual kqueue
/// `.changed` signal anyway).
extension PipeBuilder where Cursor == SessionID {
    func appendingSubagentReloadStages(agentID: SessionID) -> PipeBuilder<Input, ConversationDigest> {
        self
        .pipe(note: "resolve SubagentMeta.transcriptPath directly from SubagentsState (buffer read, not a symbol call) and build the SessionFileRef — no Infrastructure.Sessions.resolve/History.resolveRef for a subagent") {
            (kernel: Kernel, agentID: SessionID) -> Verb<SessionFileRef> in
            guard let meta = await kernel.buffer.read(SubagentsState.self).meta(forAgentID: agentID) else {
                return .abort(()) // no meta known for this agentID — the tab shouldn't exist; nothing to load
            }
            return .next(SessionFileRef(id: agentID, path: meta.transcriptPath, modifiedAt: Date()))
        }
        .pipe(Callable.Infrastructure.History.index)
        .map(note: "attach the window size + includeSidechain: true — a subagent transcript is entirely isSidechain: true lines (an observed measurement)") {
            DigestComputePayload(raw: $0, includeSidechain: true)
        }
        .pipe(Callable.Compute.History.digest)
        .effect(note: "publish window/older/aggregate/indexedRef under the agentID key (ConversationState.applyDigest) — status[agentID] is never written for a subagent tab, so the streaming guard inside is always a pass-through") { kernel, digest in
            await kernel.buffer.mutate(ConversationState.self) {
                $0.applyDigest(digest, for: agentID)
            }
        }
    }
}

/// Pipeline: `head ▶ appendingSubagentReloadStages`
///
/// The one-shot hydrate `SessionsViewModel.openSubagentTab` dispatches
/// (`Circuit.Subagent.loadConversation`) — the `Circuit.Sessions.loadConversation`
/// shape applied to a subagent's own transcript.
package func loadSubagentConversationPipe(_ agentID: SessionID) -> Pipe<SessionID, ConversationDigest> {
    pipeline(note: "head: the agentID enters (openSubagentTab's dedupe-gated dispatch)") {
        (_: Kernel, agentID: SessionID) -> Verb<SessionID> in
        .next(agentID)
    }
    .appendingSubagentReloadStages(agentID: agentID)
    .seal()
}

/// Executor: no pre-pipe state — the pipe publishes (or deliberately aborts)
/// everything itself.
package func loadSubagentConversation(_ kernel: Kernel, _ agentID: SessionID) async throws {
    try await kernel.run(loadSubagentConversationPipe(agentID), agentID)
}
