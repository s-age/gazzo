import struct Foundation.URL
import Kernel
import Contract

/// Switch — *selects only* (`.claude/rules/arch-circuit-switch.md`): translate
/// `Compute.FileMention.resolveNavigation`'s decision — does the `@`-query
/// stay within the search cwd, or does it name a `..`/absolute path stepping
/// outside it? — onto verbs. Named for the **decision**, not a destination.
///
/// The decision arrives as *data* (`FileMentionNavigation`) from the preceding
/// `.pipe(Callable.Compute.FileMention.resolveNavigation)` stage (the
/// "fetched here" shape `arch-circuit-switch.md` documents — there is no
/// earlier stage to ride the decision in on, since this IS the pipe's head),
/// so this function itself is pure translation, no kernel, no calls:
/// - `.withinCwd` → `.next(cwd)`: unchanged existing behavior, continuing in
///   THIS pipe (`fileMentionSearchPipe`'s own `Infrastructure.Files.listFiles`
///   ▶ `Compute.FileMention.score` tail) — `query` rides on `payload.query`
///   already (resolveNavigation's `.withinCwd(query:)` always echoes the raw
///   query verbatim), so it needs no separate carry here.
/// - `.navigated` → `.divert` into `fileMentionNavigatedPipe`, a sibling pipe
///   that lists `root` instead of `cwd`, scores against `finalSegmentQuery`
///   instead of the raw query, and prepends `displayPrefix` to every match —
///   converging on the SAME publish effect (`publishFileMentionMatches`, see
///   `SearchFileMentions.swift`) as the within-cwd tail.
package func fileMentionNavigationSwitch(payload: FileMentionSearchPayload, navigation: FileMentionNavigation) -> Verb<URL> {
    switch navigation {
    case .withinCwd:
        return .next(URL(fileURLWithPath: payload.cwd, isDirectory: true))
    case .navigated(let root, let displayPrefix, let finalSegmentQuery):
        return .divert(Diversion(
            fileMentionNavigatedPipe(payload, displayPrefix: displayPrefix, finalSegmentQuery: finalSegmentQuery),
            root
        ))
    }
}
