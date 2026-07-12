import Foundation
import Testing
import Contract
import Infrastructure

// MARK: - Hermetic stand-in processes
//
// No test here spawns a real `claude` (test-unit.md): the agent's
// `launchCommand` is injected as `["/bin/sh", <script>]`, so the CLI arguments
// the actor appends (`-p …` etc.) become the script's ignored `$1…` and the
// child is a plain shell — fast, offline, deterministic. What this exercises
// is gazzo's process plumbing only: spawn, line-by-line reads, EOF + exit
// code observation, and stop's terminate-and-reap.

private func standInAgent(
    script: String,
    permissionPrompt: PermissionPromptLaunchPlan? = nil
) throws -> any AgentProcessing {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-cli-agent-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let scriptURL = dir.appendingPathComponent("stand-in.sh")
    try script.write(to: scriptURL, atomically: true, encoding: .utf8)
    return makeCLIAgent(launchCommand: ["/bin/sh", scriptURL.path], permissionPrompt: permissionPrompt)
}

private let spec = SpawnSpec(
    mode: .start(sessionID: "00000000-0000-0000-0000-000000000000"),
    prompt: "ignored by the stand-in",
    model: .haiku,
    cwd: FileManager.default.temporaryDirectory.path
)

// MARK: - spawn / readLine / eof

@Test func readLineDeliversStdoutLinesThenEOFWithTheExitCode() async throws {
    let agent = try standInAgent(script: """
    echo 'first line'
    echo 'second line'
    exit 0
    """)
    let handle = try await agent.spawn(spec)
    #expect(try await agent.readLine(handle) == .line("first line"))
    #expect(try await agent.readLine(handle) == .line("second line"))
    #expect(try await agent.readLine(handle) == .eof(exitCode: 0, stderr: nil))
    // Reads after EOF stay EOF (the loop's verdict aborts before this, but
    // the contract must not depend on that).
    #expect(try await agent.readLine(handle) == .eof(exitCode: 0, stderr: nil))
    try await agent.stop(handle)
}

@Test func aNonzeroExitSurfacesInTheEOFChunk() async throws {
    let agent = try standInAgent(script: "exit 7")
    let handle = try await agent.spawn(spec)
    #expect(try await agent.readLine(handle) == .eof(exitCode: 7, stderr: nil))
    try await agent.stop(handle)
}

@Test func aLaterLineArrivesWhileTheChildStillRunsAndStderrStaysSilent() async throws {
    // FileHandle.AsyncBytes services blocking reads on one shared serial
    // queue, so a drain parked on the silent stderr pipe can starve stdout
    // delivery — a line written after the first read parked would not be
    // delivered until the child exited, with whole turns bursting out at
    // once. The second line here lands ~1s in while the child keeps living
    // (and stderr stays open and silent); it must be readable long before
    // the 30s sleep ends, so the read is raced against a bounded timeout
    // instead of the suite's.
    let agent = try standInAgent(script: """
    echo 'first'
    sleep 1
    echo 'second'
    exec sleep 30
    """)
    let handle = try await agent.spawn(spec)
    #expect(try await agent.readLine(handle) == .line("first"))
    let second = try await withThrowingTaskGroup(of: StreamChunk?.self) { group in
        group.addTask { try await agent.readLine(handle) }
        group.addTask {
            try await Task.sleep(for: .seconds(10))
            return nil // the read starved — the bug
        }
        let winner = try await group.next()
        group.cancelAll()
        return winner ?? nil
    }
    #expect(second == .line("second"))
    try await agent.stop(handle)
}

// MARK: - cwd (the picked directory must be the child's real cwd)

@Test func theChildRunsInTheSpecsCwd() async throws {
    // The tail of the cwd-selection chain: whatever directory the composer's
    // pick resolved into `SpawnSpec.cwd` must be the child process's actual
    // working directory — asserted from inside the child (`pwd`), the same
    // vantage the real `claude`'s init event reports its `cwd` from.
    let picked = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-picked-cwd-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: picked, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: picked) }
    let agent = try standInAgent(script: "pwd")
    let handle = try await agent.spawn(SpawnSpec(
        mode: .start(sessionID: "00000000-0000-0000-0000-000000000000"),
        prompt: "ignored", model: .haiku, cwd: picked.path
    ))
    guard case .line(let reported) = try await agent.readLine(handle) else {
        Issue.record("expected the child's pwd line")
        return
    }
    // `pwd` prints the physical path (`/private/var/…`); compare resolved.
    #expect(
        URL(fileURLWithPath: reported).resolvingSymlinksInPath().path
            == picked.resolvingSymlinksInPath().path
    )
    try await agent.stop(handle)
}

// MARK: - stderr capture (the diagnostics channel)

@Test func stderrTravelsOutWithTheEOFChunk() async throws {
    // The spawn-failure shape this exercises: a CLI error printed to stderr
    // before the child dies without ever streaming — the tail must ride the
    // .eof so Circuit's verdict can compose a failure reason.
    let agent = try standInAgent(script: """
    echo 'env: claude: No such file or directory' >&2
    exit 127
    """)
    let handle = try await agent.spawn(spec)
    #expect(try await agent.readLine(handle)
        == .eof(exitCode: 127, stderr: "env: claude: No such file or directory"))
    try await agent.stop(handle)
}

@Test func stderrCaptureDoesNotDisturbTheStdoutStream() async throws {
    let agent = try standInAgent(script: """
    echo 'stdout line'
    echo 'stderr noise' >&2
    exit 0
    """)
    let handle = try await agent.spawn(spec)
    #expect(try await agent.readLine(handle) == .line("stdout line"))
    #expect(try await agent.readLine(handle) == .eof(exitCode: 0, stderr: "stderr noise"))
    try await agent.stop(handle)
}

@Test func theStderrTailBufferIsBoundedAndKeepsTheTail() {
    // Pure: a chatty child can never grow the capture without limit, and the
    // *last* lines (the terminal error) are the ones kept.
    let buffer = StderrTailBuffer(maxBytes: 64)
    for index in 0..<100 {
        buffer.append(line: "line \(index)")
    }
    let snapshot = buffer.snapshot()
    #expect(snapshot != nil)
    #expect((snapshot ?? "").utf8.count <= 64)
    #expect((snapshot ?? "").hasSuffix("line 99"))
    #expect(!(snapshot ?? "").contains("line 0\n"))
}

@Test func anUntouchedStderrSnapshotsAsNilNotEmpty() {
    #expect(StderrTailBuffer().snapshot() == nil)
}

// MARK: - stop (terminate-and-reap)

@Test func stopTerminatesARunningChildAndReleasesTheHandle() async throws {
    // `exec` replaces the shell with the sleeper so SIGTERM reaches the
    // process actually holding the pipe (a plain `sleep` would be orphaned by
    // the shell's death and keep the pipe's write end open for 30s —
    // production `claude` is a single process, so pid-level SIGTERM is right).
    let agent = try standInAgent(script: """
    echo 'alive'
    exec sleep 30
    """)
    let handle = try await agent.spawn(spec)
    #expect(try await agent.readLine(handle) == .line("alive"))
    // Terminates the sleeping child, awaits its exit, releases the handle —
    // if the reap hung, the suite's own timeout would catch it.
    try await agent.stop(handle)
    // The handle is gone: further reads are a misuse, not a hang.
    await #expect(throws: StreamHandleUnavailableError.self) {
        _ = try await agent.readLine(handle)
    }
    // Idempotent: a second stop on a released handle is a no-op.
    try await agent.stop(handle)
}

// MARK: - GUI permission-prompt wiring (--mcp-config / --permission-prompt-tool)

/// Reads the child's full argument vector via a stand-in that prints `"$@"`
/// one-per-line — the flags are asserted through the port surface, exactly
/// what a real spawn hands `claude`.
private func spawnedArguments(
    of agent: any AgentProcessing, spec: SpawnSpec
) async throws -> (handle: StreamHandle, arguments: [String]) {
    let handle = try await agent.spawn(spec)
    var lines: [String] = []
    while case .line(let line) = try await agent.readLine(handle) {
        lines.append(line)
    }
    return (handle, lines)
}

private let argEchoScript = """
for a in "$@"; do echo "$a"; done
exit 0
"""

@Test func aPermissionPromptPlanAddsTheMCPConfigAndPromptToolFlags() async throws {
    let plan = PermissionPromptLaunchPlan(
        serverBinary: URL(fileURLWithPath: "/opt/gazzo/GazzoMCP"),
        gazzoRoot: URL(fileURLWithPath: "/tmp/gazzo-root")
    )
    let agent = try standInAgent(script: argEchoScript, permissionPrompt: plan)
    let (handle, arguments) = try await spawnedArguments(of: agent, spec: spec)

    // The tool id is mcp__<server>__<tool> — server name `gazzo` from the
    // config below, tool `ask_permission` (the standard tool-naming
    // convention).
    let promptToolIndex = try #require(arguments.firstIndex(of: "--permission-prompt-tool"))
    #expect(arguments[promptToolIndex + 1] == "mcp__gazzo__ask_permission")

    // Ambient MCP servers merge in deliberately (gazzo-spawned agents must
    // see the user's own servers); the tty hazard that a stricter config
    // would guard against is neutralized at the spawn layer instead (see
    // theChildHasNoControllingTerminal).
    #expect(!arguments.contains("--strict-mcp-config"))

    // The per-session temp mcp-config: server `gazzo`, the plan's binary as
    // its command, the shared root + this session's id in its env.
    let configIndex = try #require(arguments.firstIndex(of: "--mcp-config"))
    let configPath = arguments[configIndex + 1]
    let config = try JSONSerialization.jsonObject(
        with: Data(contentsOf: URL(fileURLWithPath: configPath))
    ) as? [String: Any]
    let servers = try #require(config?["mcpServers"] as? [String: Any])
    let gazzo = try #require(servers["gazzo"] as? [String: Any])
    #expect(gazzo["command"] as? String == "/opt/gazzo/GazzoMCP")
    let env = try #require(gazzo["env"] as? [String: String])
    #expect(env["GAZZO_ROOT"] == "/tmp/gazzo-root")
    #expect(env["GAZZO_SESSION_ID"] == "00000000-0000-0000-0000-000000000000")

    // stop is every run's funnel — it must clean the temp config up
    // (the equivalent of a finally-block unlink).
    try await agent.stop(handle)
    #expect(!FileManager.default.fileExists(atPath: configPath))
}

@Test func aResumeSpawnCarriesItsSessionIDIntoTheMCPConfigEnv() async throws {
    let plan = PermissionPromptLaunchPlan(
        serverBinary: URL(fileURLWithPath: "/opt/gazzo/GazzoMCP"),
        gazzoRoot: URL(fileURLWithPath: "/tmp/gazzo-root")
    )
    let agent = try standInAgent(script: argEchoScript, permissionPrompt: plan)
    let resumeSpec = SpawnSpec(
        mode: .resume(sessionID: "11111111-2222-3333-4444-555555555555"),
        prompt: "ignored", model: .haiku,
        cwd: FileManager.default.temporaryDirectory.path
    )
    let (handle, arguments) = try await spawnedArguments(of: agent, spec: resumeSpec)

    let configIndex = try #require(arguments.firstIndex(of: "--mcp-config"))
    let config = try JSONSerialization.jsonObject(
        with: Data(contentsOf: URL(fileURLWithPath: arguments[configIndex + 1]))
    ) as? [String: Any]
    let servers = try #require(config?["mcpServers"] as? [String: Any])
    let env = try #require((servers["gazzo"] as? [String: Any])?["env"] as? [String: String])
    #expect(env["GAZZO_SESSION_ID"] == "11111111-2222-3333-4444-555555555555")
    try await agent.stop(handle)
}

@Test func aForkSpawnResumesTheSourceAndPinsTheNewSessionID() async throws {
    // The rewind dispatch: resume the SOURCE, branch, write under the NEW
    // id, truncating the inherited history at the anchor message. FLAG
    // ORDER IS LOAD-BEARING: `--session-id` must come AFTER
    // `--resume-session-at` — Claude Code 2.1.198 ignores the pin the other
    // way around and mints its own id instead (see ClaudeCLIAgent.spawn's
    // fork case).
    let agent = try standInAgent(script: argEchoScript)
    let forkSpec = SpawnSpec(
        mode: .fork(
            sourceSessionID: "aaaaaaaa-0000-0000-0000-000000000000",
            sessionID: "bbbbbbbb-0000-0000-0000-000000000000",
            resumeAt: "cccccccc-0000-0000-0000-000000000000"
        ),
        prompt: "edited instruction", model: .haiku,
        cwd: FileManager.default.temporaryDirectory.path
    )
    let (handle, arguments) = try await spawnedArguments(of: agent, spec: forkSpec)

    let resumeIndex = try #require(arguments.firstIndex(of: "--resume"))
    #expect(arguments[resumeIndex + 1] == "aaaaaaaa-0000-0000-0000-000000000000")
    #expect(arguments.contains("--fork-session"))
    let sessionIndex = try #require(arguments.firstIndex(of: "--session-id"))
    #expect(arguments[sessionIndex + 1] == "bbbbbbbb-0000-0000-0000-000000000000")
    let atIndex = try #require(arguments.firstIndex(of: "--resume-session-at"))
    #expect(arguments[atIndex + 1] == "cccccccc-0000-0000-0000-000000000000")
    #expect(atIndex < sessionIndex, "--session-id must follow --resume-session-at or the CLI ignores the pin")
    try await agent.stop(handle)
}

@Test func aFreshForkOmitsTheResumeSessionAtFlag() async throws {
    // `resumeAt: nil` inherits the whole history — the flag must simply be
    // absent, not present with an empty value.
    let agent = try standInAgent(script: argEchoScript)
    let forkSpec = SpawnSpec(
        mode: .fork(
            sourceSessionID: "aaaaaaaa-0000-0000-0000-000000000000",
            sessionID: "bbbbbbbb-0000-0000-0000-000000000000",
            resumeAt: nil
        ),
        prompt: "ignored", model: .haiku,
        cwd: FileManager.default.temporaryDirectory.path
    )
    let (handle, arguments) = try await spawnedArguments(of: agent, spec: forkSpec)
    #expect(arguments.contains("--fork-session"))
    #expect(!arguments.contains("--resume-session-at"))
    try await agent.stop(handle)
}

@Test func withoutAPlanNoPermissionFlagsAreAdded() async throws {
    let agent = try standInAgent(script: argEchoScript)
    let (handle, arguments) = try await spawnedArguments(of: agent, spec: spec)
    #expect(!arguments.contains("--mcp-config"))
    #expect(!arguments.contains("--permission-prompt-tool"))
    // A plan-less child still inherits the user's ambient MCP servers — no
    // `--strict-mcp-config` fence anywhere (the tty hazard is handled by
    // session detachment, not by curating the server list).
    #expect(!arguments.contains("--strict-mcp-config"))
    try await agent.stop(handle)
}

// MARK: - launch options (the setup card's flags)

@Test func launchOptionsExpandIntoTheirCLIFlags() async throws {
    let agent = try standInAgent(script: argEchoScript)
    let optioned = SpawnSpec(
        mode: .start(sessionID: "00000000-0000-0000-0000-000000000000"),
        prompt: "ignored", model: .haiku,
        cwd: FileManager.default.temporaryDirectory.path,
        options: LaunchOptions(
            allowedTools: ["Bash(git *)", "Edit"],
            disallowedTools: ["WebSearch"],
            systemPrompt: "be terse",
            addDirs: ["/tmp/a", "/tmp/b"],
            permissionMode: .plan,
            effort: .high,
            maxBudgetUSD: 5.5
        )
    )
    let (handle, arguments) = try await spawnedArguments(of: agent, spec: optioned)

    // Tool lists are comma-joined into ONE argument — one value survives
    // names with spaces (`Bash(git *)`), and the CLI accepts commas.
    let allowedIndex = try #require(arguments.firstIndex(of: "--allowed-tools"))
    #expect(arguments[allowedIndex + 1] == "Bash(git *),Edit")
    let disallowedIndex = try #require(arguments.firstIndex(of: "--disallowed-tools"))
    #expect(arguments[disallowedIndex + 1] == "WebSearch")

    // The default system-prompt mode is APPEND — replacement is opt-in.
    let appendIndex = try #require(arguments.firstIndex(of: "--append-system-prompt"))
    #expect(arguments[appendIndex + 1] == "be terse")
    #expect(!arguments.contains("--system-prompt"))

    // `--add-dir` repeats per directory.
    let dirIndexes = arguments.indices.filter { arguments[$0] == "--add-dir" }
    #expect(dirIndexes.map { arguments[$0 + 1] } == ["/tmp/a", "/tmp/b"])

    let modeIndex = try #require(arguments.firstIndex(of: "--permission-mode"))
    #expect(arguments[modeIndex + 1] == "plan")
    let effortIndex = try #require(arguments.firstIndex(of: "--effort"))
    #expect(arguments[effortIndex + 1] == "high")
    let budgetIndex = try #require(arguments.firstIndex(of: "--max-budget-usd"))
    #expect(arguments[budgetIndex + 1] == "5.5")
    try await agent.stop(handle)
}

@Test func replaceSystemPromptSwitchesTheFlagFromAppendToReplace() async throws {
    let agent = try standInAgent(script: argEchoScript)
    let optioned = SpawnSpec(
        mode: .start(sessionID: "00000000-0000-0000-0000-000000000000"),
        prompt: "ignored", model: .haiku,
        cwd: FileManager.default.temporaryDirectory.path,
        options: LaunchOptions(systemPrompt: "you are the whole prompt", replaceSystemPrompt: true)
    )
    let (handle, arguments) = try await spawnedArguments(of: agent, spec: optioned)
    let replaceIndex = try #require(arguments.firstIndex(of: "--system-prompt"))
    #expect(arguments[replaceIndex + 1] == "you are the whole prompt")
    #expect(!arguments.contains("--append-system-prompt"))
    try await agent.stop(handle)
}

@Test func allDefaultLaunchOptionsContributeNoFlags() async throws {
    // `spec` carries the default (empty) LaunchOptions — none of the option
    // flags may appear when no launch options were requested.
    let agent = try standInAgent(script: argEchoScript)
    let (handle, arguments) = try await spawnedArguments(of: agent, spec: spec)
    for flag in [
        "--allowed-tools", "--disallowed-tools", "--append-system-prompt",
        "--system-prompt", "--add-dir", "--permission-mode", "--effort",
        "--max-budget-usd",
    ] {
        #expect(!arguments.contains(flag))
    }
    try await agent.stop(handle)
}

// MARK: - session detachment (the SIGTTIN immunity)

@Test func theChildHasNoControllingTerminal() async throws {
    // The child runs in its OWN session (`POSIX_SPAWN_SETSID`), so it has no
    // controlling terminal and `open("/dev/tty")` fails outright — a
    // tty-prompting MCP server (e.g. an approved `sudo`) errors instead of
    // job-control-stopping the whole process group. Asserted from inside
    // the child, the same vantage the offending open(2) happens from. Under a
    // tty-less runner the parent has no controlling terminal either (the
    // expectation then holds regardless of detachment); a terminal-launched
    // `swift test` is the discriminating run.
    let agent = try standInAgent(script: """
    if ( : < /dev/tty ) 2>/dev/null; then echo 'has-tty'; else echo 'no-tty'; fi
    """)
    let handle = try await agent.spawn(spec)
    #expect(try await agent.readLine(handle) == .line("no-tty"))
    try await agent.stop(handle)
}

@Test func aSpecOptOutSuppressesThePermissionFlagsEvenWithAPlan() async throws {
    let plan = PermissionPromptLaunchPlan(
        serverBinary: URL(fileURLWithPath: "/opt/gazzo/GazzoMCP"),
        gazzoRoot: URL(fileURLWithPath: "/tmp/gazzo-root")
    )
    let agent = try standInAgent(script: argEchoScript, permissionPrompt: plan)
    let optOut = SpawnSpec(
        mode: .start(sessionID: "00000000-0000-0000-0000-000000000000"),
        prompt: "ignored", model: .haiku,
        cwd: FileManager.default.temporaryDirectory.path,
        permissionPrompt: false
    )
    let (handle, arguments) = try await spawnedArguments(of: agent, spec: optOut)
    #expect(!arguments.contains("--mcp-config"))
    #expect(!arguments.contains("--permission-prompt-tool"))
    try await agent.stop(handle)
}

@Test func cancellingAPendingReadTerminatesTheChildAndPropagatesTheCancellation() async throws {
    let agent = try standInAgent(script: """
    echo 'alive'
    exec sleep 30
    """)
    let handle = try await agent.spawn(spec)
    #expect(try await agent.readLine(handle) == .line("alive"))
    // Block on the next line (the child sleeps), then cancel: the handler
    // must SIGTERM the child so the read unblocks, and the cancellation must
    // reach the caller — this is the divert loop's terminate-on-cancel path.
    let read = Task {
        _ = try await agent.readLine(handle)
    }
    try await Task.sleep(for: .milliseconds(100)) // let the read park
    read.cancel()
    let outcome = await read.result
    #expect(throws: CancellationError.self) { try outcome.get() }
    // stop still reaps/releases cleanly after the cancel path.
    try await agent.stop(handle)
}

// NOTE on the SIGCONT-after-SIGTERM hardening in `ClaudeCLIAgent` (`stop`
// and `readLine`'s cancellation handler): it exists for job-control-STOPPED
// children (state `T`), where a plain SIGTERM stays *pending* forever,
// wedging the reap and the user's Stop. It is deliberately NOT unit-tested
// here: proving it needs an externally SIGSTOP-ed child, and signal
// delivery to test-spawned children is environment-dependent (sandboxed
// CI/agent harnesses observe ESRCH for pids that `ps` outside the sandbox
// can see). The behavior was verified live against a real wedged process
// tree instead: SIGTERM alone left a `T`-state `claude` stopped
// indefinitely; TERM+CONT reaped it instantly. Sending CONT to a running or
// already-dead child is a harmless no-op, so the happy paths above still
// cover the sequence's safety.
