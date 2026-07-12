import Kernel
import Contract

/// Pipeline: `effect(ImageModelsState.isLoading = true) ▶ Infrastructure.ImageGen.listModels ▶ effect(replace-whole)`
///
/// The settings imagegen tab's Default Model picker catalog — the ordinary
/// Circuit shape: `dispatch` + a buffer state Presentation observes.
/// A short command, not arm-and-launch — `listModels` is one directory stat +
/// sort, not a long-running transfer, so there is no completion signal to
/// wait on beyond the ordinary dispatch-then-observe idiom.
package func listImageModelsPipe() -> Pipe<Void, Void> {
    pipeline(note: "mark ImageModelsState loading before the listing call — the picker's own busy signal") {
        (kernel: Kernel, _: Void) -> Verb<Void> in
        await kernel.buffer.mutate(ImageModelsState.self) { $0.isLoading = true }
        return .next(())
    }
    .pipe(Callable.Infrastructure.ImageGen.listModels)   // Void -> [ModelRef]
    .effect(note: "idempotent replace-whole — a fresh listing always wins, and clears isLoading") { kernel, models in
        await kernel.buffer.mutate(ImageModelsState.self) {
            $0.installed = models
            $0.isLoading = false
        }
    }
    .map(note: "Void out — everything published already") { _ in () }
    .seal()
}

/// Executor: `Infrastructure.ImageGen.listModels` is infallible in practice
/// (a missing `~/.gazzo/models` root yields an empty list, never a throw —
/// see that port's doc), but the catch still clears `isLoading` on the
/// residual case (a stub build with no sd.cpp libs) rather than leaving
/// `ImageModelsState.isLoading` stuck true forever; the catalog itself simply
/// stays at whatever it was (empty on first load) — a silent degrade.
package func listImageModels(_ kernel: Kernel) async throws {
    do {
        try await kernel.run(listImageModelsPipe(), ())
    } catch {
        await kernel.buffer.mutate(ImageModelsState.self) { $0.isLoading = false }
        throw error
    }
}
