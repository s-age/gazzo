import Foundation
import Testing
import Infrastructure

// MARK: - Login-shell probe parsing + spawn-environment merge (pure)
//
// The probe's process plumbing (running `$SHELL -l -c …`) stays untested by
// design — tests must never depend on the real login shell (test-unit:
// hermetic, offline; the `launchCommand` injection hook skips the probe
// entirely). What IS asserted here are the two pure halves the probe feeds:
// how its `command -v claude` + `env -0` output is parsed, and the merge
// precedence between the GUI process's environment and the login shell's.

private func probeOutput(_ head: String, env: [String]) -> Data {
    var data = Data(head.utf8)
    data.append(0)
    data.append(Data(env.joined(separator: "\0").utf8))
    return data
}

// MARK: - parseLoginShellProbe

@Test func aResolvedClaudePathAndTheEnvironmentAreParsedApart() {
    let output = probeOutput("/opt/homebrew/bin/claude\n", env: [
        "PATH=/opt/homebrew/bin:/usr/bin:/bin",
        "HOME=/Users/someone",
    ])
    let probe = parseLoginShellProbe(output)
    #expect(probe.claudePath == "/opt/homebrew/bin/claude")
    #expect(probe.environment == [
        "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
        "HOME": "/Users/someone",
    ])
}

@Test func aMissingClaudeParsesAsNilPathButTheEnvironmentStillLands() {
    // `command -v claude` prints nothing when not installed — the merged
    // PATH may still rescue the `/usr/bin/env claude` fallback.
    let output = probeOutput("", env: ["PATH=/somewhere/bin"])
    let probe = parseLoginShellProbe(output)
    #expect(probe.claudePath == nil)
    #expect(probe.environment == ["PATH": "/somewhere/bin"])
}

@Test func aNonPathHeadSegmentIsDroppedNotTrusted() {
    // Some profile printing a banner where the path was expected must not
    // become an "executable".
    let output = probeOutput("welcome to zsh!", env: ["PATH=/usr/bin"])
    #expect(parseLoginShellProbe(output).claudePath == nil)
}

@Test func valuesWithNewlinesAndEqualsSignsSurviveParsing() {
    // env -0 exists precisely because values may contain newlines; values may
    // also contain further `=` (only the first one splits).
    let output = probeOutput("/usr/local/bin/claude", env: [
        "MULTI=first\nsecond",
        "QUERY=a=b=c",
    ])
    let probe = parseLoginShellProbe(output)
    #expect(probe.environment["MULTI"] == "first\nsecond")
    #expect(probe.environment["QUERY"] == "a=b=c")
}

@Test func malformedRecordsAndEmptyOutputDegradeToNothingNeverThrow() {
    #expect(parseLoginShellProbe(Data()) == LoginShellProbe(claudePath: nil, environment: [:]))
    let output = probeOutput("/usr/local/bin/claude", env: ["NO_SEPARATOR", "=headless", "OK=yes"])
    #expect(parseLoginShellProbe(output).environment == ["OK": "yes"])
}

// MARK: - mergedSpawnEnvironment

@Test func loginShellValuesWinOnConflictPATHInParticular() {
    let merged = mergedSpawnEnvironment(
        process: ["PATH": "/usr/bin:/bin", "HOME": "/Users/someone"],
        loginShell: ["PATH": "/opt/homebrew/bin:/usr/bin:/bin"]
    )
    #expect(merged["PATH"] == "/opt/homebrew/bin:/usr/bin:/bin")
    #expect(merged["HOME"] == "/Users/someone")
}

@Test func processOnlyVariablesAreNeverDropped() {
    // e.g. one injected by a debugger or the terminal that launched swift run.
    let merged = mergedSpawnEnvironment(
        process: ["DYLD_SPECIAL": "1", "PATH": "/usr/bin"],
        loginShell: ["PATH": "/opt/homebrew/bin", "EXTRA": "from-shell"]
    )
    #expect(merged["DYLD_SPECIAL"] == "1")
    #expect(merged["EXTRA"] == "from-shell")
}

@Test func theProbeShellsOwnBookkeepingKeysAreNotOverlaid() {
    // PWD/OLDPWD/SHLVL/_ describe the probe shell's invocation, not the
    // user's environment — overlaying them would lie about where the child runs.
    let merged = mergedSpawnEnvironment(
        process: ["PWD": "/Applications", "SHLVL": "0"],
        loginShell: ["PWD": "/Users/someone", "OLDPWD": "/", "SHLVL": "1", "_": "/usr/bin/env", "PATH": "/opt/homebrew/bin"]
    )
    #expect(merged["PWD"] == "/Applications")
    #expect(merged["SHLVL"] == "0")
    #expect(merged["OLDPWD"] == nil)
    #expect(merged["_"] == nil)
    #expect(merged["PATH"] == "/opt/homebrew/bin")
}
