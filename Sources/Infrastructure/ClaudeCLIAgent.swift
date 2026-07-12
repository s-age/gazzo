import Foundation
import Contract

/// The `claude` CLI process device: spawns `claude -p` children, reads stdout
/// line-by-line, observes exits. The child (`DetachedChildProcess` — its own
/// session, no controlling terminal; see that type for why) and its pipes
/// never cross the bus — the actor keeps them per `StreamHandle` and hands
/// out ids only.
///
/// Launch resolution: with no injected `launchCommand` (production), the
/// actor probes the user's **login shell once** — lazily, on the first spawn,
/// cached for the actor's lifetime — for where `claude` lives and what the
/// shell's exported environment is, then spawns children with the parent
/// process's environment *merged under* the login shell's (login-shell values
/// win — PATH in particular). Why: a Finder/Dock-launched app inherits
/// loginwindow's minimal `PATH=/usr/bin:/bin:…`, so an npm/homebrew/volta
/// `claude` is unreachable and `/usr/bin/env claude` dies at exec with 127
/// before a single stream event. A terminal `swift run` is unaffected — its
/// environment is already the shell's, and the merge only re-affirms it.
/// Tests inject an explicit `launchCommand` (a hermetic stand-in script),
/// which skips the probe entirely and inherits the test process environment.
///
/// Read strategy: one `PipeLineReader` per handle (stdout) plus one for the
/// stderr drain, stored in the actor and pulled once per `readLine`.
/// **Never `FileHandle.AsyncBytes`** — it services every instance's blocking
/// read on ONE shared serial queue process-wide, so the drain parked on the
/// silent stderr pipe starved stdout delivery until child exit and every
/// stream event of a turn arrived in a single end-of-turn burst (2026-07-04
/// incident; the full autopsy lives on `PipeLineReader`). The reader is
/// *taken* for the duration of a read (a second concurrent `readLine` on the
/// same handle throws `StreamHandleUnavailableError` — the loop is strictly
/// sequential per handle, so overlap is a misuse, and two concurrent pulls on
/// one reader would race).
///
/// stderr: captured per child into a bounded tail buffer (`StderrTailBuffer`)
/// by a per-child drain task, and handed out raw in `.eof(exitCode:stderr:)`
/// — the actor never parses it (diagnosis is Circuit's verdict's job). This
/// is what turns a spawn-time CLI error from an opaque `.failed` into a
/// readable reason.
///
/// Terminate-on-cancel: a pending `readLine`'s cancellation handler SIGTERMs
/// the child (by pid — `Process` is not `Sendable`, an `Int32` is), which
/// EOFs the pipe and unblocks the read; `Task.checkCancellation()` then
/// propagates the cancellation to the executor, whose cleanup path calls
/// `stop` — terminate if still running, await exit, release. No zombies:
/// every exit path funnels through `stop`, and exits are observed via
/// `terminationHandler` (never a blocking `waitUntilExit`).
///
/// `internal` — the module's surface is the `AgentProcessing` port (Contract)
/// + the `makeCLIAgent(launchCommand:)` factory (see `Infrastructure.swift`).
actor ClaudeCLIAgent {
    /// Everything the actor keeps per spawned child. Never leaves the actor.
    private struct Entry {
        let process: DetachedChildProcess
        /// The stdout line reader; `nil` while a `readLine` has it taken.
        var reader: PipeLineReader?
        /// The bounded stderr tail, fed by `stderrDrain`. Snapshotted into
        /// `.eof` — the port's raw diagnostics channel.
        let stderrTail: StderrTailBuffer
        /// Reads the child's stderr to EOF into `stderrTail`. Awaited before
        /// `.eof` is returned so the terminal error line is never raced past
        /// (stderr EOFs when the child exits — which `.eof` already implies).
        let stderrDrain: Task<Void, Never>
        /// Set once by `markExited` (via `terminationHandler`).
        var exitCode: Int32?
        /// Reads/stops awaiting the exit code before it was observed.
        var exitWaiters: [CheckedContinuation<Int32, Never>] = []
        /// The per-session temp mcp-config file this spawn was given (`nil`
        /// when the permission-prompt wiring is off). Deleted by `stop` —
        /// the one funnel every exit path already goes through.
        var mcpConfigPath: URL?
    }

    /// How a spawn is launched once resolved: the command vector, plus the
    /// environment to spawn with (`nil` = inherit the parent's, untouched —
    /// the explicit-command/test path and the probe-failed fallback).
    private struct ResolvedLaunch {
        let command: [String]
        let environment: [String: String]?
    }

    /// Injected command (tests' hermetic stand-in) — `nil` in production,
    /// where the login-shell probe resolves the real launch lazily.
    private let explicitLaunchCommand: [String]?
    /// The one-shot login-shell resolution, shared by concurrent first spawns
    /// (actor reentrancy: two spawns racing the first probe both await this
    /// single task instead of probing twice).
    private var launchResolution: Task<ResolvedLaunch, Never>?
    private var entries: [StreamHandle: Entry] = [:]
    /// The GUI permission-prompt wiring (GazzoMCP binary + shared root) —
    /// `nil` disables the `--mcp-config`/`--permission-prompt-tool` flags
    /// entirely (hermetic tests, unresolvable server binary).
    private let permissionPrompt: PermissionPromptLaunchPlan?

    init(launchCommand: [String]? = nil, permissionPrompt: PermissionPromptLaunchPlan? = nil) {
        if let launchCommand {
            precondition(!launchCommand.isEmpty, "launchCommand needs at least an executable path")
        }
        self.explicitLaunchCommand = launchCommand
        self.permissionPrompt = permissionPrompt
    }

    /// Launch `claude -p <prompt> --output-format stream-json --verbose
    /// --model <m> --session-id <sid>` (start), `… --model <m> --resume
    /// <sid>` (resume) or `… --resume <src> --fork-session --session-id
    /// <sid> [--resume-session-at <uuid>]` (fork/rewind)
    /// `[launch-option flags — see launchOptionArguments] [--mcp-config
    /// <temp file> --permission-prompt-tool mcp__gazzo__ask_permission]`,
    /// with the spec's cwd, stdout piped. `--session-id` pins Claude
    /// Code's own session id to gazzo's minted one on start; `--resume` (no
    /// `--session-id` alongside it) continues an existing one — empirically
    /// verified (Claude Code 2.1.198) to keep writing under the same id, so
    /// the on-disk jsonl, the managed record and `ConversationState` all
    /// share one key either way.
    func spawn(_ spec: SpawnSpec) async throws -> StreamHandle {
        let launch = await resolvedLaunch()
        let handle = StreamHandle()
        let process = DetachedChildProcess()
        process.executableURL = URL(fileURLWithPath: launch.command[0])
        var arguments = Array(launch.command.dropFirst())
        arguments += [
            "-p", spec.prompt,
            "--output-format", "stream-json", "--verbose",
            "--model", spec.model.cliValue,
        ]
        let sessionID: SessionID
        switch spec.mode {
        case .start(let id):
            arguments += ["--session-id", id]
            sessionID = id
        case .resume(let id):
            arguments += ["--resume", id]
            sessionID = id
        case .fork(let source, let id, let resumeAt):
            // Rewind dispatch: resume the SOURCE, fork, pin the fork's own
            // id. The inherited history is copied into the fork's jsonl
            // very early, so the source file is only ever read.
            //
            // FLAG ORDER IS LOAD-BEARING: empirically verified against
            // Claude Code 2.1.198 (2026-07-03 smoke) that
            // `--resume-session-at` AFTER `--session-id` makes the CLI
            // ignore the pinned id and mint its own — the init handshake
            // then reports a different session id and the fork's jsonl lands
            // under it. With `--session-id` LAST the pin is honored and the
            // inherited history is still truncated at the anchor. The stream
            // loop's init-reconcile effect remains the defensive fallback.
            arguments += ["--resume", source]
            if let resumeAt {
                arguments += ["--resume-session-at", resumeAt]
            }
            arguments += ["--fork-session", "--session-id", id]
            sessionID = id
        }
        arguments += Self.launchOptionArguments(spec.options)
        // Ambient MCP servers (user scope in `~/.claude.json`, `~/.mcp.json`,
        // project `.mcp.json`) merge into children deliberately — a
        // gazzo-spawned agent must see the same MCP tools the user's other
        // sessions do (the user-scope `gazzo` server among them). This is
        // safe because `DetachedChildProcess` spawns the child in its own
        // session with NO controlling terminal: an `ask_permission` call
        // riding in via the ambient config that tries to read /dev/tty (the
        // 2026-07-02 SIGTTIN incident, where the whole process group
        // job-control-stopped — state `T`, no exit, no stdout EOF, `readLine`
        // parked forever) now gets an immediate open(2) error instead. Note
        // the temp `--mcp-config` below also names `gazzo` — the flag's
        // config shadows the ambient same-name server, keeping the
        // per-session GAZZO_ROOT/GAZZO_SESSION_ID env authoritative.
        // GUI permission prompts (`--permission-prompt-tool`, GazzoMCP as the
        // server): write a per-session temp mcp-config naming the server
        // `gazzo` — the tool id `mcp__gazzo__ask_permission` is derived as
        // `mcp__<server>__<tool>`. Always on when the plan exists; the config
        // carries the shared root and the session id so requests are
        // attributable.
        var mcpConfigPath: URL?
        if spec.permissionPrompt, let plan = permissionPrompt {
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("gazzo-mcp-\(handle.id.uuidString).json")
            do {
                try Self.mcpConfigJSON(plan: plan, sessionID: sessionID).write(to: path, options: .atomic)
                mcpConfigPath = path
                arguments += [
                    "--mcp-config", path.path,
                    "--permission-prompt-tool", "mcp__gazzo__ask_permission",
                ]
            } catch {
                // A temp-dir write failing is exotic; degrade to a promptless
                // spawn (headless auto-deny) rather than failing the run.
            }
        }
        process.arguments = arguments
        if let environment = launch.environment {
            process.environment = environment
        }
        process.currentDirectoryURL = URL(fileURLWithPath: spec.cwd, isDirectory: true)
        let stdout = Pipe()
        process.standardOutput = stdout
        // stdin is /dev/null by construction (the prompt travels as an
        // argument, so the child must never wait on our stdin). stderr is
        // drained into a bounded tail buffer so a spawn-time CLI error (bad
        // PATH, auth rejection, bad flag) travels out with `.eof` instead of
        // vanishing.
        let stderr = Pipe()
        process.standardError = stderr
        let stderrTail = StderrTailBuffer()
        let stderrHandle = stderr.fileHandleForReading
        let stderrDrain = Task {
            // Line-wise async read: suspends without blocking a thread, ends
            // at stderr EOF (the child's exit closes the write end). Bounded
            // by the tail buffer regardless of how much the child writes.
            // Its own PipeLineReader — never AsyncBytes, whose shared read
            // queue let this very drain starve the stdout stream (see
            // PipeLineReader).
            let reader = PipeLineReader(stderrHandle)
            while let line = await reader.nextLine() {
                stderrTail.append(line: line)
            }
        }
        process.terminationHandler = { [weak self] status in
            Task { await self?.markExited(handle, status: status) }
        }
        do {
            try process.run()
        } catch {
            stderrDrain.cancel()
            if let mcpConfigPath {
                try? FileManager.default.removeItem(at: mcpConfigPath)
            }
            throw error
        }
        entries[handle] = Entry(
            process: process,
            reader: PipeLineReader(stdout.fileHandleForReading),
            stderrTail: stderrTail,
            stderrDrain: stderrDrain,
            mcpConfigPath: mcpConfigPath
        )
        return handle
    }

    /// The optional start-time flags, appended after the mode flags (the fork
    /// case's `--session-id`-last ordering is load-bearing — these must never
    /// slot between the mode arguments). Each field's default omits its flag
    /// entirely — an empty `LaunchOptions` contributes nothing. Tool lists
    /// are comma-joined into ONE argument (the CLI accepts comma or space
    /// separation; one argument survives names with spaces like
    /// `Bash(git *)`); `--add-dir` repeats per directory.
    static func launchOptionArguments(_ options: LaunchOptions) -> [String] {
        var arguments: [String] = []
        if !options.allowedTools.isEmpty {
            arguments += ["--allowed-tools", options.allowedTools.joined(separator: ",")]
        }
        if !options.disallowedTools.isEmpty {
            arguments += ["--disallowed-tools", options.disallowedTools.joined(separator: ",")]
        }
        if let systemPrompt = options.systemPrompt {
            arguments += [
                options.replaceSystemPrompt ? "--system-prompt" : "--append-system-prompt",
                systemPrompt,
            ]
        }
        for dir in options.addDirs {
            arguments += ["--add-dir", dir]
        }
        if let mode = options.permissionMode {
            arguments += ["--permission-mode", mode.rawValue]
        }
        if let effort = options.effort {
            arguments += ["--effort", effort.rawValue]
        }
        if let budget = options.maxBudgetUSD {
            // `String(0.3)` round-trips a *parsed* value verbatim ("0.3") —
            // no arithmetic happens between the field's parse and here, so
            // no float-noise formatting is needed.
            arguments += ["--max-budget-usd", String(budget)]
        }
        return arguments
    }

    /// The per-session `--mcp-config` payload: one stdio server named `gazzo`
    /// (the name the `mcp__gazzo__ask_permission` tool id hangs off),
    /// launched from the plan's binary with the shared root and this
    /// session's id in its environment.
    private static func mcpConfigJSON(
        plan: PermissionPromptLaunchPlan, sessionID: SessionID
    ) throws -> Data {
        let config: [String: Any] = [
            "mcpServers": [
                "gazzo": [
                    "command": plan.serverBinary.path,
                    "args": [String](),
                    "env": [
                        "GAZZO_ROOT": plan.gazzoRoot.path,
                        "GAZZO_SESSION_ID": sessionID,
                    ],
                ],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys])
    }

    /// The next stdout line, or `.eof(exitCode:stderr:)` once the stream ends
    /// and the child has exited — carrying the captured stderr tail as the
    /// raw diagnostics for whatever went wrong. Repeated reads after EOF keep
    /// returning `.eof`.
    func readLine(_ handle: StreamHandle) async throws -> StreamChunk {
        guard let entry = entries[handle] else {
            throw StreamHandleUnavailableError(handle: handle, reason: "unknown handle (never spawned, or already stopped)")
        }
        guard let reader = entry.reader else {
            throw StreamHandleUnavailableError(handle: handle, reason: "a read is already in flight for this handle")
        }
        entries[handle]?.reader = nil // take it for this read
        let pid = entry.process.processIdentifier
        let line = await withTaskCancellationHandler {
            await reader.nextLine()
        } onCancel: {
            // Reap path: terminating the child EOFs the pipe, unblocking
            // this read; checkCancellation below propagates the cancel.
            // SIGCONT after SIGTERM: a job-control-stopped child (state
            // `T` — e.g. SIGTTIN from a tty read somewhere in its process
            // group) leaves TERM *pending* until it is continued; without
            // the CONT the child never dies, the pipe never EOFs, and
            // this cancellation would hang instead of unblocking.
            kill(pid, SIGTERM)
            kill(pid, SIGCONT)
        }
        entries[handle]?.reader = reader // put it back (a drained reader keeps yielding nil)
        if let line {
            return .line(line)
        }
        try Task.checkCancellation()
        let exitCode = await awaitExit(handle)
        // stdout has EOF'd and the exit is observed, so stderr's write
        // end is closed too — the drain finishes promptly; awaiting it
        // guarantees the terminal error line made it into the tail.
        await entry.stderrDrain.value
        return .eof(exitCode: exitCode, stderr: entry.stderrTail.snapshot())
    }

    /// Terminate-and-reap: SIGTERM the child if it has not exited, await the
    /// exit code, release the handle. Idempotent — an unknown handle is a
    /// no-op, so the executors can call this unconditionally on every exit path.
    func stop(_ handle: StreamHandle) async throws {
        guard let entry = entries[handle] else { return }
        if entry.exitCode == nil {
            // SIGCONT after SIGTERM: TERM stays *pending* on a
            // job-control-stopped child (state `T`) until it is continued —
            // without the CONT, `awaitExit` below would park forever and the
            // one reap funnel every exit path relies on would wedge.
            kill(entry.process.processIdentifier, SIGTERM)
            kill(entry.process.processIdentifier, SIGCONT)
        }
        _ = await awaitExit(handle)
        if let mcpConfigPath = entry.mcpConfigPath {
            // The child has exited; its mcp-config temp file is dead
            // weight — clean it up here, the one funnel every exit path uses.
            try? FileManager.default.removeItem(at: mcpConfigPath)
        }
        entries[handle] = nil
    }

    // MARK: - Launch resolution

    /// The launch to spawn with: the injected command verbatim (tests — no
    /// probe, inherited environment), else the cached login-shell resolution,
    /// probing once on first use.
    private func resolvedLaunch() async -> ResolvedLaunch {
        if let explicit = explicitLaunchCommand {
            return ResolvedLaunch(command: explicit, environment: nil)
        }
        if let resolution = launchResolution {
            return await resolution.value
        }
        // Detached: the probe blocks its thread on the shell (readToEnd /
        // waitUntilExit, ≤ the watchdog's 5s, once per actor lifetime) — it
        // must run off the actor's executor so spawns/reads aren't wedged.
        let resolution = Task.detached {
            Self.probeLoginShellLaunch(processEnvironment: ProcessInfo.processInfo.environment)
        }
        launchResolution = resolution
        return await resolution.value
    }

    /// Run the user's login shell once (`$SHELL`, fallback `/bin/zsh`) and
    /// derive the production launch: `command -v claude`'s path (falling back
    /// to `/usr/bin/env claude` — which the merged PATH usually rescues
    /// anyway) plus the merged spawn environment. Any probe failure (missing
    /// shell, non-UTF8 explosion, timeout) degrades to today's behavior —
    /// `/usr/bin/env claude` with the inherited environment — never throws:
    /// spawn's own failure then reports through the stderr/exit channel.
    ///
    /// `nonisolated` + synchronous: runs inside the one-shot resolution Task,
    /// blocking that task (not the actor) for the shell's startup — bounded
    /// by a kill-after-timeout in case a zprofile hangs.
    private nonisolated static func probeLoginShellLaunch(
        processEnvironment: [String: String]
    ) -> ResolvedLaunch {
        let fallback = ResolvedLaunch(command: ["/usr/bin/env", "claude"], environment: nil)
        let shell = processEnvironment["SHELL"] ?? "/bin/zsh"
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: shell)
        // -l = login shell: sources the profile chain (zprofile/profile) that
        // defines the user's real PATH; -c keeps it non-interactive (no rc
        // prompt plumbing). `env -0` because values may contain newlines.
        probe.arguments = ["-l", "-c", "command -v claude; printf '\\0'; /usr/bin/env -0"]
        let stdout = Pipe()
        probe.standardOutput = stdout
        probe.standardInput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        do {
            try probe.run()
        } catch {
            return fallback
        }
        // Watchdog: a hanging profile script must not wedge every spawn
        // forever. SIGKILL closes the pipe, `readToEnd` returns, and the
        // partial output (usually empty) degrades to the fallback.
        let pid = probe.processIdentifier
        let watchdog = DispatchWorkItem { kill(pid, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: watchdog)
        let output = (try? stdout.fileHandleForReading.readToEnd()) ?? Data()
        probe.waitUntilExit()
        watchdog.cancel()
        guard probe.terminationStatus == 0 else { return fallback }
        let parsed = parseLoginShellProbe(output)
        let merged = mergedSpawnEnvironment(
            process: processEnvironment,
            loginShell: parsed.environment
        )
        return ResolvedLaunch(
            command: parsed.claudePath.map { [$0] } ?? fallback.command,
            environment: merged.isEmpty ? nil : merged
        )
    }

    // MARK: - Exit observation

    /// Called by each child's `terminationHandler`: record the code, resume
    /// everyone waiting on it.
    private func markExited(_ handle: StreamHandle, status: Int32) {
        guard var entry = entries[handle] else { return }
        entry.exitCode = status
        let waiters = entry.exitWaiters
        entry.exitWaiters = []
        entries[handle] = entry
        for waiter in waiters { waiter.resume(returning: status) }
    }

    /// The handle's exit code — immediately if already observed, else parked
    /// until `markExited`. (`-1` if the entry vanished mid-wait: only possible
    /// when a concurrent `stop` released it, in which case the child is
    /// already reaped and the code no longer matters.)
    private func awaitExit(_ handle: StreamHandle) async -> Int32 {
        guard entries[handle] != nil else { return -1 }
        if let code = entries[handle]?.exitCode { return code }
        return await withCheckedContinuation { continuation in
            entries[handle]?.exitWaiters.append(continuation)
        }
    }
}
