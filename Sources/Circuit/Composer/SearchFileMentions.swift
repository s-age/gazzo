// Foundation is imported for URL only (selective import): a whole-module
// `import Foundation` would bring in its non-generic `Pipe` (NSPipe), which
// shadows Kernel's `Pipe<I, O>` in this file's signatures.
import struct Foundation.URL
import Kernel
import Contract

/// Pipeline: `Compute.FileMention.resolveNavigation ▶ FileMentionNavigation+Switch { withinCwd: Infrastructure.Files.listFiles(cwd) ▶ pair with query ▶ Compute.FileMention.score | navigated: divert(fileMentionNavigatedPipe) } ▶ buffer.write(FileMentionState, keyed by ownerID)`
///
/// The composer's `@`-mention picker: resolve whether the typed query stays
/// within the search cwd or names a `..`/absolute path stepping outside it
/// (`Compute.FileMention.resolveNavigation` — handles `@../sibling-repo/…`
/// mentions, which the within-cwd listing can't structurally see), list the
/// resolved directory's workspace files (Infrastructure caches the within-cwd
/// listing per cwd — a repeat query for the same cwd is a cache hit, not a
/// re-listing), fuzzy-score them against the effective query (Compute, pure),
/// and publish the top 15 into `FileMentionState` under the payload's
/// `ownerID` — one key per `ComposerViewModel` instance, so results can never
/// bleed between composer instances.
/// Void-returning, driven via `kernel.dispatch` (a short-enough op that
/// briefly parking the serial `CommandBus` is acceptable, unlike the
/// multi-minute agent sagas) from `SessionsViewModel`'s injected
/// `mentionSearchTrigger` closures. Staleness (a superseded search) is
/// declared as data — `FileMentionSearchPayload.generation`/
/// `FileMentionState.generation`, see `searchFileMentions`'s doc — rather
/// than structurally prevented by cancelling the in-flight call.

/// The pipeline as a value — split from execution so it can be introspected
/// without running. `payload` is captured whole (cwd feeds the navigation
/// resolve + the within-cwd list call, query feeds the scoring stage, ownerID
/// targets the final publish).
package func fileMentionSearchPipe(_ payload: FileMentionSearchPayload) -> Pipe<URL, [FileMentionMatch]> {
    publishFileMentionMatches(
        payload,
        pipeline(note: "head: cwd enters (URL) — project the resolveNavigation payload from the captured payload") {
            (_: Kernel, _: URL) -> Verb<FileMentionRawQueryPayload> in
            .next(FileMentionRawQueryPayload(cwd: payload.cwd, rawQuery: payload.query))
        }
        .pipe(Callable.Compute.FileMention.resolveNavigation) // FileMentionRawQueryPayload -> FileMentionNavigation
        .pipe(
            note: "Switch: within-cwd continues here (unchanged), navigated diverts into fileMentionNavigatedPipe (FileMentionNavigation+Switch)",
            divertsTo: ["Circuit.FileMention.searchNavigated"]
        ) { (_: Kernel, navigation: FileMentionNavigation) -> Verb<URL> in
            fileMentionNavigationSwitch(payload: payload, navigation: navigation)
        }
        .pipe(Callable.Infrastructure.Files.listFiles) // URL -> [WorkspaceFile]
        .map(note: "pair the listing with the query for Compute.FileMention.score") { files in
            FileMentionQueryPayload(files: files, query: payload.query)
        }
        .pipe(Callable.Compute.FileMention.score) // FileMentionQueryPayload -> [FileMentionMatch]
    )
}

/// The `.navigated` branch's own pipe (`FileMentionNavigation+Switch` diverts
/// here): list `root`'s immediate children (`Infrastructure.Files.listDirectory`
/// — no git, no cache, never throws), score them against the trailing segment
/// still being typed (`Compute.FileMention.score`, reused as-is — an empty
/// `finalSegmentQuery` already gets its "browse this directory" behavior for
/// free from `score`'s own empty-query special case), then prepend
/// `displayPrefix` to every match (`Compute.FileMention.applyDisplayPrefix`)
/// so the composer can insert the result verbatim. Converges on the same
/// publish effect as `fileMentionSearchPipe`'s within-cwd tail via
/// `publishFileMentionMatches`.
package func fileMentionNavigatedPipe(
    _ payload: FileMentionSearchPayload,
    displayPrefix: String,
    finalSegmentQuery: String
) -> Pipe<URL, [FileMentionMatch]> {
    publishFileMentionMatches(
        payload,
        pipeline(Callable.Infrastructure.Files.listDirectory) // URL -> [WorkspaceFile]
            .map(note: "pair the navigated directory's listing with the trailing segment for Compute.FileMention.score") { files in
                FileMentionQueryPayload(files: files, query: finalSegmentQuery)
            }
            .pipe(Callable.Compute.FileMention.score) // FileMentionQueryPayload -> [FileMentionMatch]
            .map(note: "pair the scored matches with displayPrefix for Compute.FileMention.applyDisplayPrefix") { matches in
                FileMentionPrefixPayload(matches: matches, prefix: displayPrefix)
            }
            .pipe(Callable.Compute.FileMention.applyDisplayPrefix) // FileMentionPrefixPayload -> [FileMentionMatch]
    )
}

/// The shared tail both branches converge on — factored so the publish
/// effect is written once, not duplicated per branch (per
/// `arch-circuit.md`'s "buffer writes are Circuit-native"). `Input` is left
/// generic because the two branches' upstream shapes genuinely differ (a
/// `URL` cwd vs. a `URL` root feeding different symbol chains); only the tail
/// — `[FileMentionMatch]` in, published, flows back out unchanged — is common.
private func publishFileMentionMatches<Input>(
    _ payload: FileMentionSearchPayload,
    _ builder: PipeBuilder<Input, [FileMentionMatch]>
) -> Pipe<Input, [FileMentionMatch]> {
    builder
        .effect(note: "publish the owner's scored candidates into FileMentionState — guarded by the stale-write check (payload.generation still current), see searchFileMentions' doc") { kernel, candidates in
            await kernel.buffer.mutate(FileMentionState.self) {
                guard $0.generation[payload.ownerID] == payload.generation else { return }
                $0.resultsByOwner[payload.ownerID] = .success(cwd: payload.cwd, query: payload.query, candidates: candidates)
            }
        }
        .seal()
}

/// Executor: bail out up front if this dispatch is already superseded (a
/// newer trigger bumped `FileMentionState.generation[ownerID]` while this one
/// sat in the serial `CommandBus` queue — never worth starting `git
/// ls-files`+scoring for a query the user has since typed past), else mark
/// the owner's slot `.loading` before the listing call (the picker's
/// "Searching…" signal), forward-drive the pipe (whose own effect publishes
/// `.success`, itself re-checking the guard — see `publishFileMentionMatches`),
/// and on any throw publish `.failed` before re-throwing — the same
/// pre-pipe-flag / catch-marks-failure shape `Circuit.Agent.start` uses,
/// applied to a per-owner buffer key instead of a per-session one.
///
/// **The catch also raises the global banner** (`KernelErrorState` —
/// `StartAgent.publishAgentRunFailure`'s pattern, applied here), but only when
/// THIS generation is still current: `mentionSearchTrigger`'s `try?` drops the
/// throw (see that closure's doc comment), so without this write a search
/// failure (a vanished cwd, a `git` invocation error) would surface *only* as
/// the picker's inline "Search failed" row — easy to miss if the
/// overlay isn't open — and never reach the app-wide banner every other
/// failure does; guarding it by generation keeps a rapid string of
/// keystroke-superseded failures from spamming that banner for queries the
/// user has already moved past — only the query still showing gets to raise
/// it.
///
/// **Cancellation still rethrows transparently, no `.failed`/banner write** —
/// `kernel.run`'s own stages can still surface a `CancellationError` (e.g. the
/// app quitting mid-search), and marking a merely-torn-down search as
/// "failed" would be misleading.
package func searchFileMentions(_ kernel: Kernel, _ payload: FileMentionSearchPayload) async throws {
    guard await kernel.buffer.read(FileMentionState.self).generation[payload.ownerID] == payload.generation else {
        return
    }
    await kernel.buffer.mutate(FileMentionState.self) {
        $0.resultsByOwner[payload.ownerID] = .loading(cwd: payload.cwd, query: payload.query)
    }
    do {
        try await kernel.run(fileMentionSearchPipe(payload), URL(fileURLWithPath: payload.cwd, isDirectory: true))
    } catch {
        if error is CancellationError {
            throw error
        }
        await kernel.buffer.mutate(FileMentionState.self) {
            guard $0.generation[payload.ownerID] == payload.generation else { return }
            $0.resultsByOwner[payload.ownerID] = .failed(cwd: payload.cwd, query: payload.query)
        }
        guard await kernel.buffer.read(FileMentionState.self).generation[payload.ownerID] == payload.generation else {
            throw error
        }
        await kernel.buffer.mutate(KernelErrorState.self) {
            $0.message = "\(Callable.Circuit.FileMention.search.id): file search failed — \(error.localizedDescription)"
        }
        throw error
    }
}
