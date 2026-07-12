import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// the resume/rewind preflight lookup — did `Infrastructure.History.resolveRef`
/// find the session's native jsonl? — onto verbs. Named for the **decision**
/// (the preflight), not a destination.
///
/// The decision arrives as *data* (an Optional) from the preceding `fork`'s
/// lookup branch, joined flat with the record it gates — the fork's
/// `(record, ref)` tuple is destructured into the two parameters at the call
/// site, no pairing type — so this function is pure translation, no kernel,
/// no calls:
/// - `nil` (the stale-record case — a spawn that died before Claude Code ever
///   wrote a line) → `.fail(SessionHistoryMissingError)`: spawning would only
///   reach the CLI's "No conversation found with session ID: …" after a
///   wasted child; failing here costs no process and no premature
///   labels/lastResumedAt persist.
/// - found → the record flows on, unchanged (the ref itself is not needed
///   downstream — resume/rewind spawn by id, not by file).
///
/// Shared by `resumeAgentPipe` and `rewindAgentPipe` — the same decision, the
/// same translation, one part (the `pickListedFileStage` sharing precedent).
package func sessionHistoryPreflightSwitch(record: SessionMeta, ref: SessionFileRef?) -> Verb<SessionMeta> {
    guard ref != nil else {
        return .fail(SessionHistoryMissingError(id: record.id))
    }
    return .next(record)
}
