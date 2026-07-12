import Foundation
import Kernel
import KernelIntrospect
import KernelIntrospectSyntax
import Contract
import Compute
import Circuit
import Driver
import Infrastructure

// gazzo-introspect: project the REAL wiring truth into `.claude/introspect/
// index.json` — the architecture index the introspect MCP tools read.
// Everything here is derivation, never hand-authoring: the pipeline catalog
// comes from `circuitWiringIntrospection()` (real `Pipe` values, CI-fresh via
// WiringTests), the bound-symbol set from the real `wireAllDrivers` manifest,
// and the concrete type names off the live instances. The ONE sanctioned
// hand-authored piece is the protocol side of the bindings map below, which
// mirrors `wireAllDrivers`' signature 1:1 — a hole there throws at projection
// time and fails both the dump and the WiringTests schema case.
//
// `circuitWiringIntrospection()` is `#if DEBUG`, so the whole assembly is too:
// the dump is a debug-build tool and never ships in a release artifact
// (main.swift's `#else` arm refuses with a message instead).

#if DEBUG

/// gazzo's repository root, derived from this file's compile-time path
/// (`Sources/GazzoIntrospect/IndexAssembly.swift` → three levels up) — the
/// `debugOwnPackageBuildTree` idiom. Anchors both the `wireSite` path
/// normalization (stage descriptors carry absolute `#filePath`s under this
/// root) and the `.claude/introspect/index.json` output, so the dump lands in
/// the right place regardless of the invoking cwd.
package let gazzoRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()   // GazzoIntrospect/
    .deletingLastPathComponent()   // Sources/
    .deletingLastPathComponent()   // package root

/// Assemble the index projection from real instances + the real manifest.
///
/// `temporaryRoot` is where the Infrastructure actors are rooted —
/// `FileLock.init` creates its sentinel lock file at *construction* time
/// (`O_CREAT`), so building the stores over `~/.gazzo` would write there even
/// though no handler is ever invoked. The test-suite temp-directory
/// discipline applies to the dump too: `~/.gazzo` and `~/.claude` are never
/// touched.
package func gazzoIndexProjection(
    temporaryRoot: URL,
    generatedAt: Date = Date(),
    gitHead: String = "unknown",
    dirty: Bool = false,
    workingTreeHash: String? = nil
) throws -> IndexProjection {
    // 1. Hermetic store roots (created here — the factories expect them).
    let gazzoRoot = temporaryRoot.appendingPathComponent("gazzo", isDirectory: true)
    let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
    try FileManager.default.createDirectory(at: gazzoRoot, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: projectsRoot, withIntermediateDirectories: true)

    // 2. Real instances — stub-free by design: `concrete` below is read off
    // these very instances (`String(describing: type(of:))`), never written by
    // hand. The CLI agent gets a hermetic launch command (skips the login-
    // shell probe; nothing is ever spawned) and the settings store a scratch
    // defaults suite (its one-shot migration must never observe real
    // preferences), mirroring the test suites' discipline.
    let historyStore = makeHistoryStore(projectsRoot: projectsRoot)
    let sessionStore = makeSessionStore(root: gazzoRoot)
    let agent = makeCLIAgent(launchCommand: ["/usr/bin/false"])
    let permissionsStore = makePermissionsStore(root: gazzoRoot)
    let choicesStore = makeChoicesStore(root: gazzoRoot)
    let settingsStore = makeSettingsStore(root: gazzoRoot, legacyDefaultsSuiteName: "gazzo-introspect-scratch")
    let fileListing = makeFileListing()
    let subagentStore = makeSubagentStore(projectsRoot: projectsRoot)
    let imageGen = makeImageGenEngine(root: gazzoRoot)
    let artifactStore = makeArtifactStore(root: gazzoRoot)
    let modelDownloader = makeModelDownloader(root: gazzoRoot)
    let turnImageCacheStore = makeTurnImageCacheStore(root: gazzoRoot)
    // The pure devices are constructed HERE (not left to wireAllDrivers'
    // defaults) so the bindings map reads its concretes off the same instances
    // the manifest binds.
    let historyCompute = HistoryCompute()
    let streamCompute = StreamCompute()
    let agentCompute = AgentCompute()
    let sessionsCompute = SessionsCompute()
    let searchCompute = SearchCompute()
    let fileMentionCompute = FileMentionCompute()
    let subagentCompute = SubagentCompute()
    let imageGenCompute = ImageGenCompute()
    let artifactCompute = ArtifactCompute()
    let spyCircuit = SpyCircuit()
    let searchCircuit = SearchCircuit()
    let agentCircuit = AgentCircuit()
    let sessionsCircuit = SessionsCircuit()
    let permissionsCircuit = PermissionsCircuit()
    let choicesCircuit = ChoicesCircuit()
    let settingsCircuit = SettingsCircuit()
    let fileMentionCircuit = FileMentionCircuit()
    let subagentCircuit = SubagentCircuit()
    let artifactCircuit = ArtifactCircuit()
    let modelDownloadCircuit = ModelDownloadCircuit()
    let imageGenCircuit = ImageGenCircuit()
    let turnImagesCircuit = TurnImagesCircuit()

    // 3. The real manifest — `boundSymbolIDs` is the wiring truth the
    // projection classifies endpoints and enumerates symbols from.
    let builder = KernelBuilder()
    wireAllDrivers(
        into: builder,
        historyStore: historyStore,
        sessionStore: sessionStore,
        agent: agent,
        permissionsStore: permissionsStore,
        choicesStore: choicesStore,
        settingsStore: settingsStore,
        fileListing: fileListing,
        subagentStore: subagentStore,
        imageGen: imageGen,
        artifactStore: artifactStore,
        modelDownloader: modelDownloader,
        turnImageCacheStore: turnImageCacheStore,
        historyCompute: historyCompute,
        streamCompute: streamCompute,
        agentCompute: agentCompute,
        sessionsCompute: sessionsCompute,
        searchCompute: searchCompute,
        fileMentionCompute: fileMentionCompute,
        subagentCompute: subagentCompute,
        imageGenCompute: imageGenCompute,
        artifactCompute: artifactCompute,
        spyCircuit: spyCircuit,
        searchCircuit: searchCircuit,
        agentCircuit: agentCircuit,
        sessionsCircuit: sessionsCircuit,
        permissionsCircuit: permissionsCircuit,
        choicesCircuit: choicesCircuit,
        settingsCircuit: settingsCircuit,
        fileMentionCircuit: fileMentionCircuit,
        subagentCircuit: subagentCircuit,
        artifactCircuit: artifactCircuit,
        modelDownloadCircuit: modelDownloadCircuit,
        imageGenCircuit: imageGenCircuit,
        turnImagesCircuit: turnImagesCircuit
    )

    // 4. The bindings map — the protocol side mirrors `wireAllDrivers`'
    // signature 1:1 (compile-checked via the protocol metatypes), the concrete
    // side is derived from the live instances. A device wired above but
    // missing here makes `projectIndexDocument` throw — the schema validation
    // in WiringTests turns that into a CI failure.
    func binding(_ proto: Any.Type, _ instance: Any) -> DeviceBinding {
        DeviceBinding(
            protocolName: String(describing: proto),
            concrete: String(describing: type(of: instance))
        )
    }
    let bindings: [String: DeviceBinding] = [
        // Infrastructure (the required manifest parameters).
        "Infrastructure.History": binding((any HistoryStoring).self, historyStore),
        "Infrastructure.Sessions": binding((any SessionStoring).self, sessionStore),
        "Infrastructure.Agent": binding((any AgentProcessing).self, agent),
        "Infrastructure.Permissions": binding((any PermissionsStoring).self, permissionsStore),
        "Infrastructure.Choices": binding((any ChoicesStoring).self, choicesStore),
        "Infrastructure.Settings": binding((any SettingsStoring).self, settingsStore),
        "Infrastructure.Files": binding((any FileListing).self, fileListing),
        "Infrastructure.Subagent": binding((any SubagentStoring).self, subagentStore),
        "Infrastructure.ImageGen": binding((any ImageGenProcessing).self, imageGen),
        "Infrastructure.Artifact": binding((any ArtifactStoring).self, artifactStore),
        "Infrastructure.ModelDownload": binding((any ModelDownloading).self, modelDownloader),
        "Infrastructure.TurnImageCache": binding((any TurnImageCaching).self, turnImageCacheStore),
        // Compute (pure, defaulted in the manifest — constructed above).
        "Compute.History": binding((any HistoryComputing).self, historyCompute),
        "Compute.Stream": binding((any StreamComputing).self, streamCompute),
        "Compute.Agent": binding((any AgentComputing).self, agentCompute),
        "Compute.Sessions": binding((any SessionsComputing).self, sessionsCompute),
        "Compute.Search": binding((any SearchComputing).self, searchCompute),
        "Compute.FileMention": binding((any FileMentionComputing).self, fileMentionCompute),
        "Compute.Subagent": binding((any SubagentComputing).self, subagentCompute),
        "Compute.ImageGen": binding((any ImageGenComputing).self, imageGenCompute),
        "Compute.Artifact": binding((any ArtifactComputing).self, artifactCompute),
        // Circuit.
        "Circuit.Spy": binding((any SpyCircuiting).self, spyCircuit),
        "Circuit.Search": binding((any SearchCircuiting).self, searchCircuit),
        "Circuit.Agent": binding((any AgentCircuiting).self, agentCircuit),
        "Circuit.Sessions": binding((any SessionsCircuiting).self, sessionsCircuit),
        "Circuit.Permissions": binding((any PermissionsCircuiting).self, permissionsCircuit),
        "Circuit.Choices": binding((any ChoicesCircuiting).self, choicesCircuit),
        "Circuit.Settings": binding((any SettingsCircuiting).self, settingsCircuit),
        "Circuit.FileMention": binding((any FileMentionCircuiting).self, fileMentionCircuit),
        "Circuit.Subagent": binding((any SubagentCircuiting).self, subagentCircuit),
        "Circuit.Artifact": binding((any ArtifactCircuiting).self, artifactCircuit),
        "Circuit.ModelDownload": binding((any ModelDownloadCircuiting).self, modelDownloadCircuit),
        "Circuit.ImageGen": binding((any ImageGenCircuiting).self, imageGenCircuit),
        "Circuit.TurnImages": binding((any TurnImagesCircuiting).self, turnImagesCircuit),
    ]

    // 5. Project. The pipe shapes come straight from the registry — the pipes
    // are constructed (compile-checked probes) but never run, so no kernel is
    // built and no handler fires.
    let context = IndexGenerationContext(
        generatedAt: ISO8601DateFormatter().string(from: generatedAt),
        gitHead: gitHead,
        dirty: dirty,
        symbolUsage: .explicitSymbolIDStagesOnly(completedBy: "static-call-site-scan"),
        repositoryRoot: gazzoRepositoryRoot.path,
        workingTreeHash: workingTreeHash
    )
    let projection = try projectIndexDocument(
        pipelines: circuitWiringIntrospection(),
        boundSymbolIDs: builder.boundSymbolIDs,
        bindings: bindings,
        context: context
    )

    // 6. The static scan: what Pipe values cannot carry —
    // state access, drive sites, declaration anchors, parts/sharedStages,
    // fused symbol usage. gazzo's whole contribution is HERE: the convention
    // values and the explicit scan-root paths; the scanner is framework
    // cargo (KernelIntrospectSyntax).
    let scanned = scanAugmentedIndexDocument(
        projection.document,
        roots: IntrospectScanRoots(
            repositoryRoot: gazzoRepositoryRoot.path,
            circuit: gazzoRepositoryRoot.appendingPathComponent("Sources/Circuit").path,
            presentation: gazzoRepositoryRoot.appendingPathComponent("Sources/Presentation").path,
            app: gazzoRepositoryRoot.appendingPathComponent("Sources/App").path,
            contract: gazzoRepositoryRoot.appendingPathComponent("Sources/Contract").path
        ),
        conventions: gazzoScanConventions()
    )
    return IndexProjection(
        document: scanned.document,
        warnings: projection.warnings + scanned.warnings
    )
}

// MARK: - The scan conventions (gazzo's injected values)

/// gazzo's repository conventions, injected into the framework scanner:
/// - saga naming `verbNoun` (executor) / `verbNounPipe` (factory) — both
///   address the same registry title, whichever form the title uses;
/// - the `Callable.Layer.Device.method` re-namespacing facade — the path IS
///   the symbol id, so the drive-expression rule just strips the prefix
///   (candidates are still closed-vocabulary-checked by the scanner);
/// - part suffixes / repo layout: the framework defaults (concentric) match.
private func gazzoScanConventions() -> IntrospectScanConventions {
    IntrospectScanConventions(
        sagaEndpointTitles: { name in
            var candidates = [name, name + "Pipe"]
            if name.hasSuffix("Pipe") { candidates.append(String(name.dropLast("Pipe".count))) }
            return candidates
        },
        driveExpressionSymbolID: { expression, _ in
            expression.hasPrefix("Callable.") ? String(expression.dropFirst("Callable.".count)) : nil
        }
    )
}

// MARK: - The dump run (main.swift's whole body)

package struct GazzoIntrospectFailure: Error, CustomStringConvertible {
    package let description: String
}

/// Generate and atomically write `.claude/introspect/index.json`; print a
/// one-line summary to stdout and any projection warnings to stderr.
package func runGazzoIntrospectDump() throws {
    let temporaryRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-introspect-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: temporaryRoot) }

    let git = gitState(at: gazzoRepositoryRoot)
    let projection = try gazzoIndexProjection(
        temporaryRoot: temporaryRoot, gitHead: git.head, dirty: git.dirty, workingTreeHash: git.workingTreeHash
    )
    let data = try encodeIndexDocument(projection.document)

    // Atomic replace: temp file in the SAME directory, then rename(2) — a
    // concurrent reader (an MCP server, a Claude session) sees either the old
    // index or the new one, never a torn write.
    let outputDirectory = gazzoRepositoryRoot
        .appendingPathComponent(".claude", isDirectory: true)
        .appendingPathComponent("introspect", isDirectory: true)
    try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
    let output = outputDirectory.appendingPathComponent("index.json")
    let staging = outputDirectory.appendingPathComponent("index.json.tmp-\(UUID().uuidString)")
    try data.write(to: staging)
    guard rename(staging.path, output.path) == 0 else {
        let error = errno
        try? FileManager.default.removeItem(at: staging)
        throw GazzoIntrospectFailure(description: "rename to \(output.path) failed (errno \(error))")
    }

    for warning in projection.warnings {
        FileHandle.standardError.write(Data("warning: \(warning)\n".utf8))
    }
    print(
        "gazzo-introspect: wrote \(output.path) — "
        + "\(projection.document.endpoints.count) endpoints, "
        + "\(projection.document.symbols.count) symbols, "
        + "\(projection.document.states?.count ?? 0) states, "
        + "\(projection.document.parts?.count ?? 0) parts, "
        + "\(projection.document.sharedStages?.count ?? 0) shared stage columns, "
        + "\(projection.document.unresolved?.count ?? 0) unresolved, "
        + "\(projection.warnings.count) warning(s)"
    )
}

/// HEAD + dirtiness + working-tree content hash of the gazzo checkout —
/// dump-time facts for `meta`. Degrades to `("unknown", false, nil)` when git
/// is unavailable rather than failing the dump over metadata.
private func gitState(at root: URL) -> (head: String, dirty: Bool, workingTreeHash: String?) {
    func git(_ arguments: [String], environment: [String: String]? = nil) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = root
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        let stdout = Foundation.Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let head = git(["rev-parse", "HEAD"]) ?? "unknown"
    let dirty = git(["status", "--porcelain"]).map { !$0.isEmpty } ?? false
    let workingTreeHash = workingTreeContentHash(at: root, git: git)
    return (head, dirty, workingTreeHash)
}

/// Content hash of the whole working tree (tracked + untracked,
/// `.gitignore`-respecting): stage everything into a *scratch* index
/// (`GIT_INDEX_FILE` pointed at a fresh temp file, never gazzo's real index)
/// via `git add -A .`, then `git write-tree` the scratch index into a tree
/// object. This is what lets the introspect MCP server prove freshness even
/// while the working tree is dirty (see `computeStaleness` in
/// KernelIntrospectMCPCore).
///
/// Side effect: this writes a loose object into `.git/objects` (the tree,
/// and any blobs it references that weren't already there) — harmless,
/// `git gc` reclaims unreferenced objects in the ordinary course, and no ref
/// ever points at it. gazzo's own `.claude/` is gitignored, so regenerating
/// `index.json` under it never perturbs the hash it just computed.
private func workingTreeContentHash(at root: URL, git: ([String], [String: String]?) -> String?) -> String? {
    let scratchIndex = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-introspect-index-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: scratchIndex) }
    let environment = ["GIT_INDEX_FILE": scratchIndex.path]
    guard git(["add", "-A", "."], environment) != nil else { return nil }
    return git(["write-tree"], environment)
}

#endif
