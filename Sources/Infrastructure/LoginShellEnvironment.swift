import Foundation

// MARK: - Login-shell spawn environment (pure helpers)
//
// Why this exists: a GUI-launched app (Finder/Dock) inherits loginwindow's
// minimal environment (`PATH=/usr/bin:/bin:…`), not the user's shell
// environment — so `claude` installed via npm/homebrew/volta is *not on
// PATH*, and `/usr/bin/env claude` dies at exec with 127 before a single
// stream event. `ClaudeCLIAgent` therefore probes the user's login shell once
// (`$SHELL -l -c 'command -v claude; printf "\0"; /usr/bin/env -0'`), caches
// the result, and spawns children with the *merged* environment.
//
// These are the probe's pure halves — parsing its output and merging the two
// environments — factored out `package` so `Tests/InfrastructureTests` can
// assert the precedence rules without ever invoking a real shell (test-unit:
// hermetic, offline). The probe's process plumbing stays in the actor.

/// What one login-shell probe yielded: where `command -v claude` resolved (or
/// `nil`), and the shell's exported environment.
package struct LoginShellProbe: Sendable, Equatable {
    package let claudePath: String?
    package let environment: [String: String]

    package init(claudePath: String?, environment: [String: String]) {
        self.claudePath = claudePath
        self.environment = environment
    }
}

/// Parse the probe's stdout: everything before the first NUL is `command -v
/// claude`'s output (a path, or empty when not installed); the rest is
/// `/usr/bin/env -0` — `KEY=VALUE` records separated by NUL, chosen over
/// plain `env` because values may legally contain newlines. Defensive: a
/// non-path first segment (some shell printing a banner) and `=`-less
/// records are dropped, never thrown — a failed probe just means fallback.
package func parseLoginShellProbe(_ output: Data) -> LoginShellProbe {
    let segments = output.split(separator: UInt8(0), omittingEmptySubsequences: false)
    guard let head = segments.first else {
        return LoginShellProbe(claudePath: nil, environment: [:])
    }
    let pathText = String(decoding: head, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let claudePath = pathText.hasPrefix("/") ? pathText : nil

    var environment: [String: String] = [:]
    for record in segments.dropFirst() {
        let text = String(decoding: record, as: UTF8.self)
        guard let separator = text.firstIndex(of: "="), separator != text.startIndex else { continue }
        let key = String(text[..<separator])
        let value = String(text[text.index(after: separator)...])
        environment[key] = value
    }
    return LoginShellProbe(claudePath: claudePath, environment: environment)
}

/// Keys that describe the probe shell's own invocation, not the user's
/// environment — overlaying them onto the GUI process would be a lie (`PWD`
/// would claim the child runs where the probe shell started, etc.).
private let shellBookkeepingKeys: Set<String> = ["PWD", "OLDPWD", "SHLVL", "_"]

/// The environment a `claude` child is spawned with: start from the parent
/// process's own environment (never drop a var the GUI process already has —
/// e.g. one injected by a debugger or `swift run`'s terminal), overlay the
/// login shell's exports on top (login-shell values win on conflict — PATH in
/// particular must be the login shell's, that is the whole point), and skip
/// the probe shell's own bookkeeping keys.
package func mergedSpawnEnvironment(
    process: [String: String],
    loginShell: [String: String]
) -> [String: String] {
    var merged = process
    for (key, value) in loginShell where !shellBookkeepingKeys.contains(key) {
        merged[key] = value
    }
    return merged
}

// MARK: - Bounded stderr capture

/// The last `maxBytes` of a child's stderr — appended line-by-line by the
/// actor's per-child drain task, snapshotted into `StreamChunk.eof`. Bounded:
/// a chatty child (progress bars, debug spew) can never grow this without
/// limit; the *tail* is kept because the terminal error is what diagnoses a
/// failure. A class (reference) because the drain task and the actor share
/// it; the lock keeps the two sides safe (`@unchecked Sendable` is exactly
/// that lock's promise).
package final class StderrTailBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private var data = Data()

    package init(maxBytes: Int = 8192) {
        precondition(maxBytes > 0, "a zero-byte tail could never carry a diagnosis")
        self.maxBytes = maxBytes
    }

    package func append(line: String) {
        let chunk = Data((line + "\n").utf8)
        lock.lock()
        defer { lock.unlock() }
        data.append(chunk)
        if data.count > maxBytes {
            data.removeFirst(data.count - maxBytes)
        }
    }

    /// The captured tail as trimmed text — `nil` when the child wrote nothing
    /// (the common case), so `.eof` stays honest about "no diagnostics".
    package func snapshot() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !data.isEmpty else { return nil }
        let text = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
