/// Where a fork branches off, resolved from the edited user turn's position —
/// `Compute.Agent.rewindAnchor`'s decision (the fork-point rule lives on that
/// port requirement).
package enum RewindAnchor: Sendable, Equatable {
    /// The edited turn is the conversation's first user instruction — there
    /// is no history to inherit; the fork degenerates to a fresh start.
    case fresh
    /// Fork with `--resume-session-at uuid` (the assistant turn immediately
    /// preceding the edited instruction, inclusive), seeding the new
    /// conversation with the source's first `turnCount` turns.
    case at(uuid: String, turnCount: Int)
}
