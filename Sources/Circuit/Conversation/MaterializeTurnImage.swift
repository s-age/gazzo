// Foundation is imported for Data only (selective import): a whole-module
// `import Foundation` would bring in its non-generic `Pipe` (NSPipe), which
// shadows Kernel's `Pipe<I, O>` in this file's signatures — the
// `SearchFileMentions.swift` precedent.
import struct Foundation.Data
import Kernel
import Contract

/// Pipeline: `Switch(idempotent no-op | missing-index abort | assemble ReadSlicesPayload) ▶ Infrastructure.History.readSlices ▶ Switch(no line → missing) ▶ Compute.History.decodeTurnImage ▶ Switch(no data → missing | assemble TurnImageCacheWritePayload) ▶ Infrastructure.TurnImageCache.write ▶ effect(publish .path)`
///
/// The materialize saga behind `Circuit.TurnImages.materialize`: decodes one
/// `.base64` `TurnImageRef`'s bytes exactly once, writes them to the session's disk
/// cache, and publishes only the resulting path into `TurnImagesState` — the
/// bytes themselves never touch `kernel.buffer`. Every miss along the chain
/// (no indexed ref yet, a stale/short `readSlices`, an undecodable block, a
/// cache-write failure) converges on the SAME `.missing` publish — a value,
/// never a silently dropped request, the same "miss is a fact of the calling
/// context" shape `knowledge/draft/miss-severity-belongs-to-the-caller.md`
/// already established for the Circuit-internal sites.
package func materializeTurnImagePipe(_ payload: MaterializeTurnImagePayload) -> Pipe<Void, Void> {
    let key = TurnImageMaterializeKey(sessionID: payload.sessionID, refID: payload.refID)
    return pipeline(note: "Switch: already resolved (path or missing) → idempotent no-op abort; no indexed ref yet → missing abort; else assemble ReadSlicesPayload from ConversationState.indexedRef") {
        (kernel: Kernel, _: Void) -> Verb<ReadSlicesPayload> in
        let existing = await kernel.buffer.read(TurnImagesState.self).results[key]
        guard existing == nil else {
            return .abort(())
        }
        let indexedRef = await kernel.buffer.read(ConversationState.self).indexedRef[payload.sessionID]
        guard let indexed = indexedRef else {
            await kernel.buffer.mutate(TurnImagesState.self) { $0.results[key] = .missing }
            return .abort(())
        }
        return .next(ReadSlicesPayload(ref: indexed.ref, stamp: indexed.stamp, ranges: [payload.line]))
    }
    .pipe(Callable.Infrastructure.History.readSlices)   // ReadSlicesPayload -> [String]
    .pipe(note: "Switch: the requested range came back empty (a stale index) → missing (typed-nil early abort, the StreamLoop.parseEvent idiom); else assemble DecodeTurnImagePayload") {
        (kernel: Kernel, lines: [String]) -> Verb<DecodeTurnImagePayload> in
        guard let lineText = lines.first else {
            await kernel.buffer.mutate(TurnImagesState.self) { $0.results[key] = .missing }
            return .abort(())
        }
        return .next(DecodeTurnImagePayload(line: lineText, imageIndex: payload.imageIndex))
    }
    .pipe(Callable.Compute.History.decodeTurnImage)   // DecodeTurnImagePayload -> Data?
    .pipe(note: "Switch: decode drift (format change, stale index) → missing; else assemble the disk-cache write payload") {
        (kernel: Kernel, data: Data?) -> Verb<TurnImageCacheWritePayload> in
        guard let data else {
            await kernel.buffer.mutate(TurnImagesState.self) { $0.results[key] = .missing }
            return .abort(())
        }
        let fileName = turnImageCacheFileName(refID: payload.refID, mediaType: payload.mediaType)
        return .next(TurnImageCacheWritePayload(sessionID: payload.sessionID, fileName: fileName, data: data))
    }
    .pipe(Callable.Infrastructure.TurnImageCache.write)   // TurnImageCacheWritePayload -> String
    .effect(note: "publish the materialized path — the lightweight token TurnImageLoader observes via awaitBufferCondition") { kernel, path in
        await kernel.buffer.mutate(TurnImagesState.self) { $0.results[key] = .path(path) }
    }
    .map(note: "Void out — everything published already") { _ in () }
    .seal()
}

/// Executor: no pre-pipe state, and no catch — the pipe's own Switch stages
/// already convert every failure mode into a `.missing` publish rather than
/// a throw (the port's doc: "any miss along the way ... publishes `.missing`
/// instead"). A genuine Infrastructure throw (disk full, a permissions
/// error on the cache directory) still propagates — that is a real failure,
/// not a miss, and `TurnImageLoader`'s `awaitBufferCondition` wait simply
/// never sees a resolution for it (the caller's own timeout-free wait
/// pattern already treats "never settles" as "show nothing," the same as any
/// other stuck request).
package func materializeTurnImage(_ kernel: Kernel, _ payload: MaterializeTurnImagePayload) async throws {
    try await kernel.run(materializeTurnImagePipe(payload), ())
}

/// The cache file's basename: the ref's own stable id, sanitized (`/`/`:`
/// cannot appear in a path component), plus an extension derived from the
/// media type — duplicated here (not shared via import — Circuit and
/// Presentation cannot see each other, per the import matrix) since this is
/// the ONE place that mints a turn-image cache file name.
private func turnImageCacheFileName(refID: String, mediaType: String) -> String {
    // Pure-Swift character mapping (no `String.replacingOccurrences`, a
    // Foundation extension) — keeps this file's only Foundation import
    // scoped to `Data` (see the header note on why a whole-module import is
    // refused here).
    let sanitized = String(refID.map { $0 == "/" || $0 == ":" ? "-" : $0 })
    return "\(sanitized).\(turnImageCacheFileExtension(forMediaType: mediaType))"
}

private func turnImageCacheFileExtension(forMediaType mediaType: String) -> String {
    switch mediaType {
    case "image/jpeg": "jpg"
    case "image/gif": "gif"
    case "image/webp": "webp"
    default: "png"
    }
}
