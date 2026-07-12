#if DEBUG
import Foundation
import Testing
import Kernel
import KernelIntrospect
import Contract
import Circuit
import Driver
import GazzoIntrospect

// MARK: - Architecture-index schema validation
//
// `swift run gazzo-introspect` projects the real wiring into
// `.claude/introspect/index.json`; this case runs the SAME package-level
// assembly (`gazzoIndexProjection`, imported off the executable target —
// the same pattern `GazzoMCPTests` uses) and enforces the schema the MCP
// tools rely on:
//
//   (a) the projection does not throw and every required field is populated —
//       throwing IS the schema failure for a device with a missing/incomplete
//       binding, so hand-authoring can't drift back in silently;
//   (b) every symbol names a real concrete — never empty, never a wiring-only
//       stub (`Unreachable*`) leaked in place of the live instances;
//   (c) every device carries a full (protocol, concrete) binding — proven by
//       (a)'s no-throw across all bound symbols, spot-checked below.

private func allStages(_ stages: [StageEntry]) -> [StageEntry] {
    stages.flatMap { [$0] + $0.branches.flatMap(allStages) }
}

@Test func theIntrospectIndexProjectionSatisfiesItsSchema() throws {
    // (a) — a throw here is the CI signal that a wired device lost its
    // bindings-map entry (IndexProjectionError names it). The projection+scan
    // is computed once (see `scannedProjection` below) and shared with the
    // static-scan cases — it re-wires every device and parses all four rings,
    // so each case paying that cost separately would double the suite time.
    let document = try scannedDocument()

    // The index mirrors the registry 1:1 (order included), and every bound
    // `Circuit.*` symbol appears in it classified as an endpoint.
    let registry = circuitWiringIntrospection()
    #expect(document.endpoints.map(\.key) == registry.map(\.key))
    let endpointsByKey = Dictionary(uniqueKeysWithValues: document.endpoints.map { ($0.key, $0) })
    let boundCircuit = boundSymbolIDs().filter { $0.hasPrefix("Circuit.") }
    for id in boundCircuit.sorted() {
        #expect(
            endpointsByKey[id]?.kind == .endpoint,
            "bound Circuit endpoint missing from the index or misclassified: \(id)"
        )
    }
    // Registry entries that back no bound symbol are divert targets, not a
    // third thing.
    for entry in document.endpoints where !boundCircuit.contains(entry.key) {
        #expect(entry.kind == .divertTarget, "\(entry.key): unbound but not classified divertTarget")
    }

    // (a) required fields, endpoint + stage level. Nullable fields (note,
    // symbolID, description, wireSite, branchArity) are validated only where
    // required-ness applies: a fork stage must declare its arity.
    for endpoint in document.endpoints {
        #expect(!endpoint.key.isEmpty)
        #expect(!endpoint.title.isEmpty, "\(endpoint.key): empty title")
        #expect(!endpoint.inputType.isEmpty, "\(endpoint.key): empty inputType")
        #expect(!endpoint.binding.protocolName.isEmpty, "\(endpoint.key): empty binding.protocol")
        #expect(!endpoint.binding.concrete.isEmpty, "\(endpoint.key): empty binding.concrete")
        for stage in allStages(endpoint.stages) {
            #expect(!stage.kind.isEmpty, "\(endpoint.key): stage with empty kind")
            #expect(!stage.flows.isEmpty, "\(endpoint.key): stage with empty flows")
            if stage.kind == "fork(branches)" {
                #expect(stage.branchArity != nil, "\(endpoint.key): fork stage without branchArity")
            }
        }
    }

    // (b) — the dump must build the real devices, never the wiring-only test
    // stubs; symbols cover the whole bound set.
    #expect(document.symbols.map(\.id) == boundSymbolIDs().sorted())
    for symbol in document.symbols {
        #expect(!symbol.concrete.isEmpty, "\(symbol.id): empty concrete")
        #expect(
            !symbol.concrete.hasPrefix("Unreachable"),
            "\(symbol.id): wiring-only stub leaked into the index: \(symbol.concrete)"
        )
        #expect(!symbol.ring.isEmpty && !symbol.device.isEmpty, "\(symbol.id): empty ring/device")
    }

    // (c) spot-check that bindings resolve to the convention's names — the
    // full coverage is (a)'s no-throw.
    #expect(endpointsByKey["Circuit.Sessions.loadConversation"]?.binding
        == DeviceBinding(protocolName: "SessionsCircuiting", concrete: "SessionsCircuit"))
}

// MARK: - Static-scan augmentation — consumer exhaustiveness
//
// The framework scanner's own semantics are proven against fixtures in
// swift-kernelee (KernelIntrospectSyntaxTests); these cases enforce what only
// gazzo can promise about its OWN sources. The unresolved-zero strictness for
// mutate sites is a gazzo-local bar, not a framework requirement — the
// framework only guarantees misses are declared, never dropped.
//
// The projection+scan is computed once (it re-wires every device and parses
// all four rings) and shared across the cases below.

private let scannedProjection: Result<IndexProjection, any Error> = Result {
    let temporaryRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("gazzo-introspect-scan-tests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: temporaryRoot) }
    return try gazzoIndexProjection(temporaryRoot: temporaryRoot, gitHead: "test", dirty: false)
}

private func scannedDocument() throws -> IndexDocument {
    try scannedProjection.get().document
}

/// `awaitBufferCondition` (`Sources/Presentation/Shared/BufferConditionAwaiter.swift`
/// — the arm-and-launch Observation bridge) is generic over the buffer state
/// type: `kernel.buffer.read(type)` where `type: State.Type` is a parameter,
/// never a literal `SomeState.self`. The framework's static scanner
/// (`KernelIntrospectSyntax`, swift-kernelee) resolves a buffer-access site's
/// state by pattern-matching a literal `X.self` argument; a generic
/// parameter is structurally unresolvable to it — the scanner was built to
/// model concrete per-state pipeline/VM reads, never a generic accessor. A
/// known, accepted gap, not a hidden regression: the util's own unit tests
/// (`Tests/PresentationTests/BufferConditionAwaiterTests.swift`) exercise
/// every one of its buffer-read code paths directly. Keyed on file +
/// occurrence COUNT (never line numbers, since those drift on unrelated
/// edits), so a genuinely new unresolved site elsewhere — or a drifted
/// count here — still fails loudly.
private let genericBufferReadSiteCounts: [String: Int] = [
    "Sources/Presentation/Shared/BufferConditionAwaiter.swift": 3,
]

/// The site's file, stripped of its `:line` suffix — `UnresolvedEntry.site`
/// is `"path/to/File.swift:NN"`.
private func sourceFile(of entry: UnresolvedEntry) -> String {
    guard let site = entry.site else { return "" }
    return String(site[..<(site.lastIndex(of: ":") ?? site.endIndex)])
}

/// (a) Every Circuit `buffer.mutate` (and `buffer.read`) site is attributed
/// to a pipeline — an unresolved access means a helper drifted outside every
/// attribution rule and the state graph silently lost a writer.
@Test func everyCircuitStateAccessIsAttributed() throws {
    let unresolved = try #require(try scannedDocument().unresolved)
    let accessMisses = unresolved.filter { $0.kind == "stateWrite" || $0.kind == "stateRead" }
    let isAllowlisted: (UnresolvedEntry) -> Bool = { genericBufferReadSiteCounts[sourceFile(of: $0)] != nil }

    let unexpectedMisses = accessMisses.filter { !isAllowlisted($0) }
    #expect(unexpectedMisses.isEmpty, "unattributed state accesses:\n\(unexpectedMisses)")

    let allowlistedMisses = accessMisses.filter(isAllowlisted)
    for (file, expectedCount) in genericBufferReadSiteCounts {
        let actualCount = allowlistedMisses.filter { sourceFile(of: $0) == file }.count
        let message = "\(file): expected \(expectedCount) generic-buffer-read unresolved site(s), found "
            + "\(actualCount) — update genericBufferReadSiteCounts in the SAME change that added/removed a site"
        #expect(actualCount == expectedCount, "\(message)")
    }

    // The sanctioned leftovers: kernel-owned states, so their declarations
    // are (correctly) outside the Contract scan. KernelErrorState is read by
    // the global error banner; TimeTravelState by the time-travel banner
    // (`TimeTravelViewModel`) — the same "Presentation reads a framework
    // channel" shape. Anything new showing up here must be triaged, not
    // waved through.
    let other = unresolved.filter { $0.kind != "stateDeclaration" && !isAllowlisted($0) }
    #expect(other.isEmpty, "unexpected unresolved entries:\n\(other)")
    #expect(unresolved.filter { $0.kind == "stateDeclaration" }.map(\.detail) == ["KernelErrorState", "TimeTravelState"])
}

/// Teardown-only Circuit endpoints: a saga's own release fallback
/// `kernel.dispatch`es these — fire-and-forget, idempotent — from INSIDE
/// Circuit itself (`DownloadModel.swift`), never from Presentation/App. The
/// framework's drive-site scanner (`KernelIntrospectSyntax`, swift-kernelee)
/// only walks the `presentation`/`app` roots `IntrospectScanRoots` names, so
/// a Circuit-internal dispatch call site is structurally invisible to it: a
/// known, accepted gap in `drivenBy` completeness, not a hidden regression
/// (the site is exercised by its owning saga's own release-path tests). A
/// genuinely undriven endpoint elsewhere still fails loudly — this
/// allowlist is intentionally narrow.
private let teardownOnlyCircuitEndpoints: Set<String> = [
    "Circuit.ModelDownload.release",
]

/// (b) Every dispatch/call endpoint is actually driven from somewhere
/// (Presentation view models or App boot) — divert targets excluded, they
/// are reached by `.divert`, never driven; teardown-only Circuit-internal
/// endpoints excluded too, per `teardownOnlyCircuitEndpoints`'s doc.
@Test func everyEndpointIsDrivenFromPresentationOrAppBoot() throws {
    let document = try scannedDocument()
    for endpoint in document.endpoints where endpoint.kind == .endpoint {
        guard !teardownOnlyCircuitEndpoints.contains(endpoint.key) else { continue }
        #expect(!endpoint.drivenBy.isEmpty, "\(endpoint.key): bound endpoint with no drive site")
    }
    for endpoint in document.endpoints where endpoint.kind == .divertTarget {
        #expect(endpoint.drivenBy.isEmpty, "\(endpoint.key): divert target with a drive site")
    }
    // The allowlist itself must stay accurate — every named entry really is
    // an endpoint with an empty drivenBy (never a stale exception hiding a
    // site the scanner actually could have found).
    let endpointsByKey = Dictionary(uniqueKeysWithValues: document.endpoints.map { ($0.key, $0) })
    for key in teardownOnlyCircuitEndpoints {
        let endpoint = try #require(endpointsByKey[key], "\(key): allowlisted but missing from the index")
        #expect(endpoint.kind == .endpoint, "\(key): allowlisted but not a bound endpoint")
        #expect(endpoint.drivenBy.isEmpty, "\(key): allowlisted as undetectable but the scanner found a drive site — shrink the allowlist")
    }
}

/// (c) kernel.call elimination is complete: the "kernel.call, never
/// dispatch" prose convention is absent from every note, and no production
/// endpoint is ever driven in `.call` mode — every real drive site the
/// scanner finds is `.dispatch` or `.run`.
/// `Tests/WiringTests/KernelCallRatchetTests.swift` is the corresponding
/// zero-tolerance floor over `Sources/` itself; this is the introspection
/// index's own corroborating check over the scanned drive sites.
@Test func callModeIsAbsentFromEveryDriveSite() throws {
    let document = try scannedDocument()
    let stillClaimed = document.endpoints.filter {
        guard let note = $0.note else { return false }
        return note.contains("kernel.call") && note.contains("never dispatch")
    }
    #expect(
        stillClaimed.isEmpty,
        "the \"kernel.call, never dispatch\" prose convention should be fully retired: \(stillClaimed.map(\.key))"
    )
    for endpoint in document.endpoints {
        for drive in endpoint.drivenBy {
            #expect(
                drive.mode != .call,
                "\(endpoint.key): driven in call mode by \(drive.site) — kernel.call elimination claims zero production call sites"
            )
        }
    }
}

/// (d) The canonical fused symbol (`resolveRef`, called from inside
/// verb-stage closures) names its stage users.
@Test func symbolUsageIsScanCompleteIncludingFusedStages() throws {
    let document = try scannedDocument()
    #expect(document.meta.symbolUsage.complete == true)
    #expect(document.meta.symbolUsage.coverage == "explicit-symbolID-stages+static-call-site-scan")
    let resolveRef = try #require(document.symbols.first { $0.id == "Infrastructure.History.resolveRef" })
    for user in ["Circuit.Spy.selectSession", "Circuit.Spy.importSession", "Circuit.Sessions.loadConversation"] {
        #expect(resolveRef.usedByStagesOf.contains(user), "resolveRef lost fused user \(user)")
    }
}

/// Representative state-graph values: ConversationState's writer set and
/// the shared reload column's two users.
@Test func representativeStateGraphValuesHold() throws {
    let document = try scannedDocument()
    let conversationWriters = Set(
        document.endpoints
            .filter { $0.writesState.contains { $0.state == "ConversationState" } }
            .map(\.key)
    )
    for writer in ["Circuit.Sessions.loadConversation", "Circuit.Agent.streamLoop", "Circuit.Agent.endingReasonSettle"] {
        #expect(conversationWriters.contains(writer), "ConversationState lost writer \(writer)")
    }
    let sharedStages = try #require(document.sharedStages)
    let reload = try #require(sharedStages.first { $0.name == "appendingSharedReloadStages" })
    #expect(reload.usedBy == ["Circuit.Sessions.loadConversation", "Circuit.Sessions.reloadRewatch"])
}
#endif
