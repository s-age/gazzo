import Kernel
import Contract

/// Emitter — *aggregates only* (`.claude/rules/arch-circuit-emitter.md`): the
/// fetch fan-out's post-`fork` fan-in, shape work and nothing else. A
/// vanished branch (its file left the listing between the sizing call and the
/// pick, so it exited via `.abort(nil)`) joins as `nil` and is compact-mapped
/// away; the survivors sort by the spy catalog's one ordering
/// (`SessionSummary.byModifiedDesc` — last modified first, the comparator
/// lives in Contract like `SessionMeta.byRecentActivity`).
///
/// Named for the owner pipe and shaped like `StreamVerdict+Switch.swift`: a
/// stage-body function the owner's `.map(note:)` uses, not a pipe of its own
/// — so the fan-in appears inside `fetchSpySessionsPipe`'s descriptor, no
/// separate `PipeDescriptor` entry. The moment this *decides* (filters by
/// domain meaning) or *composes* a record, that logic belongs to a `Compute`
/// symbol — the Emitter only reshapes.
package func fetchSpySessionsEmit(_ branches: [SessionSummary?]) -> [SessionSummary] {
    branches.compactMap { $0 }.sorted(by: SessionSummary.byModifiedDesc)
}
