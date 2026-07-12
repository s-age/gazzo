import Foundation

// MARK: - Domain errors
//
// The shared failure vocabulary. Pipelines `.fail` with these; the kernel's
// error sink renders them into `KernelErrorState` (the global banner), so the
// message *is* the user-facing surface.

/// Every domain error's shared shape: `description` (already the user-facing
/// message) doubles as `LocalizedError.errorDescription`, so *any* consumer
/// that reaches for `error.localizedDescription` — the kernel's default error
/// sink, the agent executors' `.failed(reason:)` — gets the real message
/// instead of Foundation's generic "The operation couldn't be completed.
/// (Contract.XyzError error 1.)".
package protocol DescribedError: LocalizedError, CustomStringConvertible {}

extension DescribedError {
    package var errorDescription: String? { description }
}

/// A session id that resolved to no file/record — e.g. the native session file
/// was removed between the listing and the operation that needed it.
package struct SessionNotFoundError: DescribedError, Sendable, Equatable {
    package let id: SessionID

    package init(id: SessionID) {
        self.id = id
    }

    package var description: String { "Session not found: \(id)" }
}

/// An id that already has a managed record. Importing it again would silently
/// overwrite the existing `~/.gazzo/sessions/<id>.json`, so `importSession`
/// fails fast instead — re-import is not the same operation as edit.
package struct SessionAlreadyManagedError: DescribedError, Sendable, Equatable {
    package let id: SessionID

    package init(id: SessionID) {
        self.id = id
    }

    package var description: String { "Session already managed: \(id)" }
}

/// A `StreamHandle` that cannot serve the requested read: it was never issued,
/// was already released by `stop`, or has a read in flight (the divert loop is
/// strictly sequential per handle — a concurrent second reader is a misuse).
package struct StreamHandleUnavailableError: DescribedError, Sendable, Equatable {
    package let handle: StreamHandle
    package let reason: String

    package init(handle: StreamHandle, reason: String) {
        self.handle = handle
        self.reason = reason
    }

    package var description: String { "Stream handle unavailable: \(reason)" }
}

/// The directive/session-resolved working directory does not exist (or is not
/// a directory) at spawn time — e.g. a Cmd+Enter pick or a session's stored
/// `cwd` that got removed between selection and send. Caught before
/// `Infrastructure.Agent.spawn` (`SpawnSpec.cwd` is documented "must exist";
/// this is the guard that keeps that true) so a bad path surfaces as a clear
/// error banner instead of an opaque `Process.run()` failure.
package struct CwdNotFoundError: DescribedError, Sendable, Equatable {
    package let cwd: String

    package init(cwd: String) {
        self.cwd = cwd
    }

    package var description: String { "Working directory not found: \(cwd)" }
}

/// A `SessionRef` that resolved to no managed record — `ref.id` names no
/// `~/.gazzo/sessions/<id>.json`, or `ref.name` matched none of them.
package struct SessionRefNotFoundError: DescribedError, Sendable, Equatable {
    package let ref: SessionRef

    package init(ref: SessionRef) {
        self.ref = ref
    }

    package var description: String {
        switch ref {
        case .id(let id): "Session not found: \(id)"
        case .name(let name): "No managed session named \"\(name)\""
        }
    }
}

/// A `SessionRef.name` that matched more than one managed session —
/// `SessionMeta.name` is not guaranteed unique, so `resolve` fails fast
/// rather than silently picking one.
package struct SessionNameAmbiguousError: DescribedError, Sendable, Equatable {
    package let name: String
    package let matches: [SessionID]

    package init(name: String, matches: [SessionID]) {
        self.name = name
        self.matches = matches
    }

    package var description: String {
        "Ambiguous session name \"\(name)\": matches \(matches.joined(separator: ", "))"
    }
}

/// A managed session whose native jsonl cannot be found anywhere under the
/// history root (the same discovery `Circuit.Sessions.loadConversation` uses:
/// `History.list(.project(cwd))`, falling back to `.all`). Resuming such a
/// record would spawn `claude -p --resume <id>` only to have the CLI itself
/// fail with "No conversation found with session ID: …" — the stale-record
/// case this error guards against (a spawn that died before Claude Code ever
/// wrote a line, e.g. a broken `PATH`). `resumeAgent`'s preflight throws this
/// *before* spawning, so the failure is a clear Contract error instead of an
/// opaque CLI stderr blob reached only after wastefully starting a child
/// process. The record itself is not deleted automatically —
/// `Infrastructure.Sessions.delete` is the user's explicit affordance for
/// cleaning it up.
package struct SessionHistoryMissingError: DescribedError, Sendable, Equatable {
    package let id: SessionID

    package init(id: SessionID) {
        self.id = id
    }

    package var description: String {
        "Session \(id) has no conversation on disk — it may have never started. Delete the record or start a new session."
    }
}

/// A delete request for a session that is currently `.streaming` — its
/// `claude` child is still running under a Presentation-owned `Task` that
/// `Circuit.Sessions.delete` cannot reach (Circuit never holds process/Task
/// handles), so the pipeline refuses outright rather than also trying to stop
/// it here. `SessionsViewModel.stopSession` cancels the run; deleting is then
/// a plain (non-streaming) delete.
package struct SessionStreamingCannotDeleteError: DescribedError, Sendable, Equatable {
    package let id: SessionID

    package init(id: SessionID) {
        self.id = id
    }

    package var description: String {
        "Session \(id) is still running — stop it before deleting."
    }
}

/// A rewind (edit-and-fork) whose edited turn cannot be found in the source
/// session's buffered conversation — or resolved to a non-user turn. The
/// turn id names render state (`ConversationState.turns`), so this can only
/// happen when that state was replaced between the click and the dispatch
/// (a richer hydration landing mid-flight); re-clicking Edit on the
/// refreshed row is the way past it.
package struct RewindTurnNotFoundError: DescribedError, Sendable, Equatable {
    package let sessionID: SessionID

    package init(sessionID: SessionID) {
        self.sessionID = sessionID
    }

    package var description: String {
        "The edited turn is no longer in session \(sessionID)'s conversation — it may have just been re-hydrated. Try editing again."
    }
}

/// A rewind whose anchor — the assistant turn immediately preceding the
/// edited user instruction — carries no `sourceUUID` (a record from before
/// the field existed, or CLI format drift dropping `uuid`). Forking without
/// the anchor would inherit the WHOLE history, silently including the very
/// exchange being edited away, so the saga refuses instead.
package struct RewindAnchorMissingError: DescribedError, Sendable, Equatable {
    package let sessionID: SessionID

    package init(sessionID: SessionID) {
        self.sessionID = sessionID
    }

    package var description: String {
        "Cannot locate a fork point in session \(sessionID)'s history (no message uuid on the preceding assistant turn)."
    }
}

/// A slice read against a byte-range index the file has left behind: the
/// session file *shrank* below the indexed size, i.e. it was rewritten and
/// every indexed offset is void. (Growth is fine — Claude Code's jsonl is
/// append-only, so existing ranges stay valid under a live run.) The paging
/// executors catch this and re-digest the file instead of surfacing a banner.
package struct StaleHistoryIndexError: DescribedError, Sendable, Equatable {
    package let id: SessionID

    package init(id: SessionID) {
        self.id = id
    }

    package var description: String {
        "Session \(id)'s history file changed under its index — re-reading."
    }
}

/// A subagent's `agent-<agentId>.meta.json` vanished between being listed
/// and read (meta.json is write-once and lives only alongside its parent
/// session, so this is rare — a concurrent history purge, or a listing that
/// raced a parent-session delete).
package struct SubagentMetaNotFoundError: DescribedError, Sendable, Equatable {
    package let agentID: String

    package init(agentID: String) {
        self.agentID = agentID
    }

    package var description: String { "Subagent meta not found: \(agentID)" }
}

/// A resume's `.stay` cwd policy, but the session's stored `cwd` no longer
/// matches gazzo's current effective working directory (`usableWorkingDirectory()`
/// — the same "where you stand" notion a brand-new start's default and the
/// spy's `.project` scope use). Plain Enter must not silently run a resume in
/// the wrong directory; `.switchTo` (Cmd+Enter, defaulting its first
/// candidate to the session's own cwd) is the deliberate way past this.
package struct CwdMismatchError: DescribedError, Sendable, Equatable {
    package let sessionCwd: String
    package let effectiveCwd: String

    package init(sessionCwd: String, effectiveCwd: String) {
        self.sessionCwd = sessionCwd
        self.effectiveCwd = effectiveCwd
    }

    package var description: String {
        "Session's working directory (\(sessionCwd)) doesn't match where you're currently working "
            + "(\(effectiveCwd)) — choose a directory to resume in instead."
    }
}

// MARK: - ImageGen errors

/// A `startGeneration` reached the engine with no loaded model — defensive:
/// the `GazzoMCP` tool's lazy-load step always loads (or verifies) the model
/// before starting, so a correct caller never sees this.
package struct ImageGenEngineNotReadyError: DescribedError, Sendable, Equatable {
    package init() {}

    package var description: String {
        "No image model is loaded — load a model before generating."
    }
}

/// The engine refused an operation because a generation is running: a second
/// `startGeneration` (the engine is strictly serial — the progress callback
/// is process-global), or an `unloadModel`/`loadModel` that would
/// `free_sd_ctx` under a live `generate_image` (the teardown-ordering hazard
/// this guards against). Cancel or await the running job first.
package struct ImageGenEngineBusyError: DescribedError, Sendable, Equatable {
    package init() {}

    package var description: String {
        "The image engine is busy generating — cancel or wait for the running job first."
    }
}

/// `new_sd_ctx` returned NULL for the picked weights file — wrong format,
/// truncated download, out of memory. The load saga publishes the engine
/// `.failed` with this message.
package struct ImageGenModelLoadError: DescribedError, Sendable, Equatable {
    package let path: String

    package init(path: String) {
        self.path = path
    }

    package var description: String { "Failed to load image model: \(path)" }
}

/// A multi-component (FLUX) model directory under `~/.gazzo/models` whose
/// component heuristic could not produce a loadable spec: a companion
/// (`ae.*` / `clip_l*` / `t5xxl*`) is missing, or the "everything else is
/// the diffusion model" remainder was empty or ambiguous. The catalog still
/// *lists* such a directory (so the picker/tool can name it); this error is
/// the load-time verdict, holding exactly which components are missing and
/// which diffusion candidates were seen — the message is the actionable
/// `isError` text the `GazzoMCP` tool relays.
package struct ImageGenModelSpecError: DescribedError, Sendable, Equatable {
    /// The model directory's basename (what the user sees under
    /// `~/.gazzo/models`).
    package let directory: String
    /// The missing companion roles, spelled as the file-name patterns the
    /// heuristic looks for (`"ae.* (vae)"`, `"clip_l*"`, `"t5xxl*"`). Empty
    /// when every companion resolved.
    package let missingComponents: [String]
    /// Every weight file that classified as "the diffusion model" (the
    /// remainder after the companions) — loadable only when exactly one.
    package let diffusionCandidates: [String]

    package init(directory: String, missingComponents: [String], diffusionCandidates: [String]) {
        self.directory = directory
        self.missingComponents = missingComponents
        self.diffusionCandidates = diffusionCandidates
    }

    package var description: String {
        var problems: [String] = []
        if !missingComponents.isEmpty {
            problems.append("missing \(missingComponents.joined(separator: ", "))")
        }
        switch diffusionCandidates.count {
        case 0:
            problems.append("no diffusion weight file (a gguf/safetensors not named ae.*/clip_l*/t5xxl*)")
        case 1:
            break
        default:
            problems.append(
                "ambiguous diffusion weights (\(diffusionCandidates.joined(separator: ", ")) — keep exactly one)"
            )
        }
        return "Image model directory \"\(directory)\" is not loadable: "
            + problems.joined(separator: "; ")
            + ". A FLUX model directory needs exactly one diffusion gguf/safetensors "
            + "plus ae.* (vae), clip_l* and t5xxl* companions."
    }
}

/// The stable-diffusion.cpp static libraries were not built into this binary
/// (`scripts/build-sdcpp.sh` has not run — the `#if canImport(CStableDiffusion)`
/// stub is answering). Model listing still works; loading and generating
/// cannot.
package struct ImageGenUnavailableError: DescribedError, Sendable, Equatable {
    package init() {}

    package var description: String {
        "sd.cpp libs not built — run scripts/build-sdcpp.sh and rebuild gazzo to enable image generation."
    }
}

/// A `nextEvent` read named a job the engine is not running — never issued,
/// or already drained past its terminal chunk. The generation loop is
/// strictly sequential per job, so this is a misuse (or a stale loop).
package struct ImageGenJobUnknownError: DescribedError, Sendable, Equatable {
    package let jobID: GenJobID

    package init(jobID: GenJobID) {
        self.jobID = jobID
    }

    package var description: String { "Unknown image-generation job: \(jobID)" }
}

// MARK: - Model download errors

/// A preset download whose target `~/.gazzo/models/<dir>/` already exists —
/// downloading again would overwrite (or interleave with) an install the
/// user may have curated by hand, so `start` refuses up front. Deleting the
/// directory on disk is the deliberate way past this.
package struct ModelAlreadyInstalledError: DescribedError, Sendable, Equatable {
    package let directory: String

    package init(directory: String) {
        self.directory = directory
    }

    package var description: String {
        "Model directory \"\(directory)\" already exists under ~/.gazzo/models — delete it first to re-download."
    }
}

/// The volume backing `~/.gazzo/models` cannot hold the preset (estimated
/// total × 1.1 headroom) — checked before any network I/O, so a doomed
/// multi-GB download never starts.
package struct ModelDownloadDiskFullError: DescribedError, Sendable, Equatable {
    package let requiredBytes: Int64
    package let availableBytes: Int64

    package init(requiredBytes: Int64, availableBytes: Int64) {
        self.requiredBytes = requiredBytes
        self.availableBytes = availableBytes
    }

    package var description: String {
        let format = ByteCountFormatter()
        return "Not enough disk space for the model download: needs about "
            + "\(format.string(fromByteCount: requiredBytes)), only "
            + "\(format.string(fromByteCount: availableBytes)) available."
    }
}

/// A `nextEvent` read named a download the actor is not running — never
/// issued, or already drained past its terminal chunk. The download loop is
/// strictly sequential per handle, so this is a misuse (or a stale loop) —
/// the `ImageGenJobUnknownError` shape.
package struct ModelDownloadHandleUnknownError: DescribedError, Sendable, Equatable {
    package let handle: DownloadHandle

    package init(handle: DownloadHandle) {
        self.handle = handle
    }

    package var description: String { "Unknown model download: \(handle.id)" }
}
