import Foundation

/// A `posix_spawn`-based stand-in for Foundation's `Process` that launches
/// the child as the leader of a **new session** (`POSIX_SPAWN_SETSID`), i.e.
/// with **no controlling terminal**.
///
/// Why not `Process`: it offers no session control — its children are process
/// -group leaders *inside the parent's session*, so under a terminal-launched
/// gazzo (`swift run` dev flow) they are background pgroups **on the user's
/// tty**. Any tty read from that tree — an `ask_permission` prompt on
/// `/dev/tty` was the live incident (2026-07-02), an approved `sudo`/`ssh`
/// would do it too — raises SIGTTIN, which job-control-STOPS the whole group:
/// no exit, no stdout EOF, `readLine` parked forever. Session detachment
/// removes the hazard at the root instead of curating which MCP servers may
/// load: with no controlling terminal, `open("/dev/tty")` fails immediately
/// (ENXIO) and the offender gets an error instead of freezing the run. This
/// is the "full immunity" follow-up flagged in the SIGTTIN incident notes.
///
/// Mirrors the slice of `Process`'s surface `ClaudeCLIAgent` actually uses
/// (configure properties → `run()` → `processIdentifier` / termination
/// callback), with two deliberate differences: stdin is always `/dev/null`
/// (a `claude -p` child must never wait on the GUI's stdin), and the
/// termination handler receives the status directly — exit code if the child
/// exited, signal number if it died to one (`Process.terminationStatus`'s
/// semantics, minus the reason enum nobody read).
///
/// Spawn hygiene matches `Process`: `POSIX_SPAWN_CLOEXEC_DEFAULT` closes
/// every inherited descriptor except the stdio the file actions wire up —
/// without it each child would hold its *siblings'* pipe write ends open and
/// delay their EOFs until it exits — and the signal mask/dispositions reset
/// to defaults so the child never inherits GUI-process signal state.
final class DetachedChildProcess {
    var executableURL: URL?
    var arguments: [String] = []
    /// `nil` = inherit the parent's environment (snapshotted at `run()`).
    var environment: [String: String]?
    var currentDirectoryURL: URL?
    var standardOutput: Pipe?
    var standardError: Pipe?
    /// Called exactly once from a per-child reaper thread, with the exit code
    /// (normal exit) or the fatal signal number. Set before `run()`.
    var terminationHandler: (@Sendable (Int32) -> Void)?
    private(set) var processIdentifier: pid_t = 0

    func run() throws {
        guard let executablePath = executableURL?.path else {
            throw POSIXError(.ENOENT)
        }
        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, 0, "/dev/null", O_RDONLY, 0)
        // The self-dup2 on a nil pipe is the documented CLOEXEC_DEFAULT idiom
        // for "keep the parent's descriptor" (a plain inherit would be closed).
        posix_spawn_file_actions_adddup2(
            &fileActions, standardOutput?.fileHandleForWriting.fileDescriptor ?? 1, 1
        )
        posix_spawn_file_actions_adddup2(
            &fileActions, standardError?.fileHandleForWriting.fileDescriptor ?? 2, 2
        )
        if let cwd = currentDirectoryURL?.path {
            posix_spawn_file_actions_addchdir_np(&fileActions, cwd)
        }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var noSignals = sigset_t()
        var allSignals = sigset_t()
        sigemptyset(&noSignals)
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        posix_spawnattr_setflags(&attributes, Int16(
            POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        ))

        var argv = ([executablePath] + arguments).map { strdup($0) }
        argv.append(nil)
        var envp = (environment ?? ProcessInfo.processInfo.environment)
            .map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executablePath, &fileActions, &attributes, argv, envp)
        guard rc == 0 else {
            // posix_spawn reports file-action failures (bad cwd, bad
            // executable) synchronously as its return value — surface them
            // the way `Process.run()` would, as a thrown error.
            throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .EIO)
        }
        processIdentifier = pid

        // The parent's copies of the pipe write ends must close now, or the
        // child's exit would never EOF the read ends (`Process` does this
        // internally; here it is explicit).
        try? standardOutput?.fileHandleForWriting.close()
        try? standardError?.fileHandleForWriting.close()

        // One blocking-waitpid reaper thread per child: unlike a dispatch
        // source registered after the fact, it cannot miss an exit that
        // already happened (the zombie waits for us), and it never blocks a
        // cooperative-pool thread. Children are per-session and few.
        let handler = terminationHandler
        let reapedPid = pid
        Thread.detachNewThread {
            var status: Int32 = 0
            while waitpid(reapedPid, &status, 0) == -1 && errno == EINTR {}
            let terminationStatus: Int32
            if (status & 0x7f) == 0 {
                terminationStatus = (status >> 8) & 0xff // WEXITSTATUS
            } else {
                terminationStatus = status & 0x7f // WTERMSIG
            }
            handler?(terminationStatus)
        }
    }
}
