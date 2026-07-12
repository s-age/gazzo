import Foundation

/// Feature-unit Store for the model downloader.
/// Written by the `Circuit.ModelDownload` pipelines (the download loop
/// publishes progress, the cancel saga settles); Presentation (the settings
/// imagegen tab) only *reads* it. App must `allocate` it.
///
/// One slot, not a per-preset map: only one preset exists and a second
/// concurrent multi-GB download would fight the first for bandwidth and disk
/// anyway — the VM's start gate refuses while `.downloading`.
package struct ModelDownloadState: Sendable {
    /// Where the (single) download stands. Transitions go through the named
    /// methods below — the guards there are the terminal discipline
    /// (`ConversationState.settle`'s precedent): a late event can never
    /// clobber a settle that already happened.
    package enum Phase: Sendable, Equatable {
        case idle
        case downloading(ModelDownloadRun)
        /// The install landed in `~/.gazzo/models/<dir>/` — the section shows
        /// the check mark and the VM reloads `installedImageModels`.
        case completed(presetID: String)
        case failed(presetID: String, reason: String)
    }

    package var phase: Phase
    /// The run's live handle — a resource id in the buffer (the
    /// `ActiveRunsState.handles` rule), so the cancel saga and the download
    /// executor's release fetch it here, never from a local. `nil` whenever
    /// no download is in flight.
    package var handle: DownloadHandle?

    package init(phase: Phase = .idle, handle: DownloadHandle? = nil) {
        self.phase = phase
        self.handle = handle
    }

    /// The download pipe's publish right after `start` minted the handle:
    /// every component pending, the handle operable. Unconditional — a new
    /// run legitimately replaces an old terminal phase (retry after
    /// `.failed`, a second preset after `.completed`).
    package mutating func begin(_ preset: ModelDownloadPreset, handle: DownloadHandle) {
        phase = .downloading(ModelDownloadRun(preset: preset))
        self.handle = handle
    }

    /// One component's byte progress. Ignored unless `.downloading` — a
    /// straggler event after cancel/fail must not resurrect the run.
    package mutating func applyProgress(_ progress: ModelDownloadProgress) {
        guard case .downloading(var run) = phase else { return }
        run.applyProgress(progress)
        phase = .downloading(run)
    }

    /// One component finished (verified on disk under staging). Ignored
    /// unless `.downloading`.
    package mutating func markComponentDone(_ componentIndex: Int) {
        guard case .downloading(var run) = phase else { return }
        run.markComponentDone(componentIndex)
        phase = .downloading(run)
    }

    /// Terminal: the staging directory was renamed into
    /// `~/.gazzo/models/<dir>/`. Only a live run completes.
    package mutating func complete() {
        guard case .downloading(let run) = phase else { return }
        phase = .completed(presetID: run.presetID)
        handle = nil
    }

    /// Terminal: the run failed (a component's HTTP error, the final move,
    /// or a `start` precheck that threw before `begin` ever published —
    /// hence the explicit `presetID` parameter rather than reading it off a
    /// run that may not exist). Refused once already `.completed`/`.failed`
    /// or settled back to `.idle` by cancel — the terminal discipline.
    package mutating func fail(presetID: String, reason: String) {
        switch phase {
        case .downloading(let run):
            phase = .failed(presetID: run.presetID, reason: reason)
        case .idle:
            // `start` threw before the run began (already installed, disk
            // full) — the section still needs the failure visible.
            phase = .failed(presetID: presetID, reason: reason)
        case .completed, .failed:
            return
        }
        handle = nil
    }

    /// The user-initiated cancel: straight back to `.idle` (a cancelled
    /// download is not a failure — nothing to render red). Ordered BEFORE
    /// the Infrastructure cancel by the cancel saga, so the loop's own
    /// `.cancelled` event finds the settle already done. No-op unless
    /// `.downloading`.
    package mutating func settleCancelled() {
        guard case .downloading = phase else { return }
        phase = .idle
        handle = nil
    }
}

/// One in-flight preset download's render model — `Phase.downloading`'s
/// payload: which preset, and each component's byte progress in preset
/// order.
package struct ModelDownloadRun: Sendable, Equatable {
    package let presetID: String
    package var components: [ModelDownloadComponentProgress]

    package init(preset: ModelDownloadPreset) {
        presetID = preset.id
        components = preset.components.map { ModelDownloadComponentProgress(component: $0) }
    }

    package mutating func applyProgress(_ progress: ModelDownloadProgress) {
        guard components.indices.contains(progress.componentIndex) else { return }
        components[progress.componentIndex].receivedBytes = progress.receivedBytes
        if let total = progress.totalBytes {
            components[progress.componentIndex].totalBytes = total
        }
    }

    package mutating func markComponentDone(_ componentIndex: Int) {
        guard components.indices.contains(componentIndex) else { return }
        components[componentIndex].isDone = true
        // A finished component counts fully even when the server never sent
        // a Content-Length (its bar snaps to 1.0 via `fraction`).
        components[componentIndex].receivedBytes = components[componentIndex].resolvedTotalBytes
    }

    /// The whole run's 0…1 progress — done components at their full resolved
    /// size, the in-flight one at its received bytes, over the resolved sum.
    package var overallFraction: Double {
        let total = components.reduce(Int64(0)) { $0 + $1.resolvedTotalBytes }
        guard total > 0 else { return 0 }
        let received = components.reduce(Int64(0)) { $0 + ($1.isDone ? $1.resolvedTotalBytes : $1.receivedBytes) }
        return min(1, Double(received) / Double(total))
    }
}

/// One component's progress row.
package struct ModelDownloadComponentProgress: Sendable, Equatable {
    package let role: String
    package let saveName: String
    package let estimatedBytes: Int64
    package var receivedBytes: Int64
    /// The response's real Content-Length once known — the estimate until
    /// then (see `resolvedTotalBytes`).
    package var totalBytes: Int64?
    package var isDone: Bool

    package init(component: ModelDownloadComponent) {
        role = component.role
        saveName = component.saveName
        estimatedBytes = component.estimatedBytes
        receivedBytes = 0
        totalBytes = nil
        isDone = false
    }

    /// The progress denominator: the real Content-Length when the server
    /// sent one, the preset's estimate otherwise.
    package var resolvedTotalBytes: Int64 {
        totalBytes ?? estimatedBytes
    }

    /// This row's 0…1 progress (1 once done).
    package var fraction: Double {
        if isDone { return 1 }
        guard resolvedTotalBytes > 0 else { return 0 }
        return min(1, Double(receivedBytes) / Double(resolvedTotalBytes))
    }
}
