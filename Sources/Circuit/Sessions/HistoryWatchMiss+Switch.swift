import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// `Infrastructure.History.watch`'s own Optional (the port returns a plain
/// `WatchHandle?` for EVERY caller) onto
/// verbs, for the one FAIL-FAST watcher. Named for the **decision** (did the
/// watch open?), not a destination.
///
/// `id` travels as a captured parameter (`watchSessionPipe`'s own `id`).
/// `resolveRef`'s preceding preflight (`watchSessionPreflightSwitch`)
/// already confirmed the file existed a moment earlier, so a `nil` here is a
/// narrow race (gone between preflight and open) rather than the common
/// "never existed" case, which preflight already diverts into a lightweight
/// vanished-exit before ever reaching this stage:
/// - `nil` → `.fail(SessionNotFoundError(id:))`: no handle was ever minted,
///   so there is nothing to publish and no lightweight-exit pipe to reuse
///   (that pipe's whole point is "no handle exists yet" — true there, but
///   this stage is past the preflight, mid-arm, a different moment).
/// - found → the handle flows on.
///
/// `WatchTranscript.swift`'s own use of the same symbol is the swallow
/// sibling (its own wait-vs-vanished Switch, never `.fail`).
package func historyWatchMissSwitch(id: SessionID, handle: WatchHandle?) -> Verb<WatchHandle> {
    guard let handle else {
        return .fail(SessionNotFoundError(id: id))
    }
    return .next(handle)
}
