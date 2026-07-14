// swift-tools-version: 6.0
import Foundation
import PackageDescription

let package = Package(
    name: "gazzo",
    platforms: [.macOS(.v15)],
    products: [
        // The `gazzo` executable bundles every ring
        // (Contract/Compute/Infrastructure/Circuit/Driver/Presentation) plus the
        // SwiftUI @main shell in Sources/App.
        .executable(name: "gazzo", targets: ["gazzo"]),
        // The stdio MCP server the spawned `claude -p` children talk to
        // (separate process, shared `~/.gazzo` store): `ask_permission`
        // (GUI permission prompts for headless sessions), `ask_choice`
        // (multiple-choice prompts), and `generate_image` (local Stable
        // Diffusion / FLUX generation).
        .executable(name: "GazzoMCP", targets: ["GazzoMCP"]),
        // The architecture-index dump: projects the real wiring + pipe
        // registry into `.claude/introspect/index.json` via
        // KernelIntrospect. Debug-build tool — product name `gazzo-introspect`
        // (the CLI name), target name `GazzoIntrospect` (the importable
        // module WiringTests validates).
        .executable(name: "gazzo-introspect", targets: ["GazzoIntrospect"]),
        // The stdio MCP server (`kernel-introspect` in `.mcp.json`): gazzo's
        // own thin launcher over swift-kernelee's `KernelIntrospectMCPCore`
        // library — SwiftPM cannot build/`swift run` a dependency's
        // executable product, so this target exists so gazzo's own
        // `swift build` always ships an up-to-date server (mirrors the
        // `gazzo-introspect` naming precedent above).
        .executable(name: "gazzo-introspect-mcp", targets: ["GazzoIntrospectMCP"]),
    ],
    dependencies: [
        // The kernel framework: Kernel + CallableMacros (`@callable`) + the DEBUG
        // tooling (KernelDebugUI / KernelDebugUISyntaxTools).
        // To develop against the local checkout instead of the tag:
        //   swift package edit swift-kernelee --path ../swift-kernelee   (undo: unedit)
        .package(url: "https://github.com/s-age/swift-kernelee.git", from: "0.1.0"),
        // The official MCP swift-sdk (Server + StdioTransport) for the
        // GazzoMCP executable.
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.7.0"),
        // swift-syntax backs the WiringTests arch lint (anonymous verb-stage /
        // executor-budget rules parsed off the real Circuit sources). Same
        // version range as swift-kernelee's, so the graph resolves to one copy.
        .package(url: "https://github.com/swiftlang/swift-syntax.git", "600.0.0"..<"700.0.0"),
    ],
    targets: [
        // Contract: ports (Symbol declarations) + model (entities/DTOs) + buffer
        // states + errors. Imports CallableMacros: `@callable` is applied here,
        // on the port protocols.
        .target(
            name: "Contract",
            dependencies: [
                .product(name: "Kernel", package: "swift-kernelee"),
                .product(name: "CallableMacros", package: "swift-kernelee"),
            ],
            path: "Sources/Contract"
        ),
        // Compute: computational device — pure business logic (no I/O, no kernel dep).
        .target(name: "Compute", dependencies: ["Contract"], path: "Sources/Compute"),
        // Infrastructure: I/O device — file stores (~/.gazzo, ~/.claude/projects)
        // + the `claude` CLI process actor. No SwiftData.
        .target(name: "Infrastructure", dependencies: ["Contract"], path: "Sources/Infrastructure"),
        // Circuit: orchestration device — routes between devices via the kernel
        // (rules, no logic).
        .target(
            name: "Circuit",
            dependencies: [.product(name: "Kernel", package: "swift-kernelee"), "Contract"],
            path: "Sources/Circuit"
        ),
        // Driver: binds ports to concrete devices during wiring.
        .target(
            name: "Driver",
            dependencies: [
                .product(name: "Kernel", package: "swift-kernelee"),
                "Contract", "Infrastructure", "Compute", "Circuit",
            ],
            path: "Sources/Driver"
        ),
        // Presentation: SwiftUI views + view models (talk only to Kernel + Contract).
        .target(
            name: "Presentation",
            dependencies: [.product(name: "Kernel", package: "swift-kernelee"), "Contract"],
            path: "Sources/Presentation"
        ),
        // App: the @main shell that wires every driver into the kernel — the only
        // target that sees every ring plus the DEBUG tooling.
        .executableTarget(
            name: "gazzo",
            dependencies: [
                .product(name: "Kernel", package: "swift-kernelee"),
                .product(name: "KernelDebugUI", package: "swift-kernelee"),
                // The pure, swift-syntax-free index model — decodes
                // `.claude/introspect/index.json` for the wiring graph's
                // impl-jump resolver (makeIndexBackedImplResolver). Replaces the
                // KernelDebugUISyntaxTools link, which dragged swift-syntax (and
                // its outsized DWARF) into the debugged app binary.
                .product(name: "KernelIntrospect", package: "swift-kernelee"),
                "Contract", "Infrastructure", "Compute", "Circuit", "Driver", "Presentation",
            ],
            path: "Sources/App"
        ),
        // GazzoMCP: the stdio MCP server `claude -p` children spawn via
        // `--mcp-config`. Deliberately lean: Contract (shared vocabulary) +
        // Infrastructure (the shared `~/.gazzo` queues, SDEngine + the
        // engine lock) + Compute (the pure generate_image normalize) + the
        // MCP SDK — no kernel, no GUI rings.
        .executableTarget(
            name: "GazzoMCP",
            dependencies: [
                "Contract", "Infrastructure", "Compute",
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "Sources/GazzoMCP"
        ),
        // GazzoIntrospect: the `gazzo-introspect` dump executable. Sees every
        // non-UI ring (it re-runs the real wiring over temp-rooted instances
        // and reads the real pipe registry) plus KernelIntrospect for the
        // schema + projection. main.swift is thin; the assembly lives in
        // package functions so WiringTests can import and validate them.
        .executableTarget(
            name: "GazzoIntrospect",
            dependencies: [
                .product(name: "Kernel", package: "swift-kernelee"),
                .product(name: "KernelIntrospect", package: "swift-kernelee"),
                // The SwiftSyntax static scan — gazzo only injects its
                // conventions and the scan-root paths; the scanner itself
                // is framework cargo (#if DEBUG, empty in release like
                // KernelDebugUISyntaxTools).
                .product(name: "KernelIntrospectSyntax", package: "swift-kernelee"),
                "Contract", "Compute", "Circuit", "Driver", "Infrastructure",
            ],
            path: "Sources/GazzoIntrospect"
        ),
        // GazzoIntrospectMCP: the `gazzo-introspect-mcp` thin launcher.
        // Depends on `KernelIntrospectMCPCore` only — no Circuit, no other
        // gazzo ring — it just bakes gazzo's own defaults (index path, repo
        // root, refresh command) into `Configuration` and calls
        // `runKernelIntrospectMCPServer`.
        .executableTarget(
            name: "GazzoIntrospectMCP",
            dependencies: [
                .product(name: "KernelIntrospectMCPCore", package: "swift-kernelee"),
            ],
            path: "Sources/GazzoIntrospectMCP"
        ),
        // WiringTests: exhaustiveness smoke tests over the real Driver manifest —
        // wires unreachable stub actors (keys only, never invoked) and cross-checks
        // the derived bound-symbol set against the WiringIntrospection registry.
        // Also imports the GazzoIntrospect executable target (the GazzoMCPTests
        // precedent) to validate the index projection against its schema.
        // `Presentation`: `TurnImageLoaderMaterializeIntegrationTests` needs
        // BOTH a real kernel + real Circuit (this target's whole reason to
        // exist) AND `TurnImageLoader` itself (internal to Presentation,
        // not `package`) — `Tests/PresentationTests` deliberately stays
        // kernel-free per its own doc comment, so a real-Circuit-driven
        // Presentation type test belongs here instead.
        .testTarget(
            name: "WiringTests",
            dependencies: [
                .product(name: "Kernel", package: "swift-kernelee"),
                .product(name: "KernelIntrospect", package: "swift-kernelee"),
                "Contract", "Circuit", "Driver", "GazzoIntrospect", "Presentation",
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftParser", package: "swift-syntax"),
            ],
            path: "Tests/WiringTests"
        ),
        // ComputeTests: the pure decoders vs captured fixtures — real
        // `~/.claude/projects` jsonl files under Fixtures/ (data resources,
        // never compiled). When Claude Code's format drifts, the fixture
        // update IS the regression test.
        .testTarget(
            name: "ComputeTests",
            dependencies: ["Contract", "Compute"],
            path: "Tests/ComputeTests",
            resources: [.copy("Fixtures")]
        ),
        // PresentationTests: the kernel-free composer pieces — the
        // `ComposerViewModel` submission mapping (directory pick → the next
        // send's `cwdPolicy`; the pick-first-then-type flow must never be
        // dropped) and the pure `ComposerKeymap` decision. Deliberately
        // narrow: the screen VMs need a kernel and stay covered by
        // WiringTests + hand verification; only the closure-seamed composer
        // logic is unit-testable without one.
        .testTarget(
            name: "PresentationTests",
            dependencies: ["Contract", "Presentation"],
            path: "Tests/PresentationTests"
        ),
        // InfrastructureTests: the flock-guarded `~/.gazzo` store, exercised
        // through its `package` port + factory surface (`SessionStoring` /
        // `makeSessionStore(root:)`) against a per-test temp directory — never
        // the real `~/.gazzo`.
        .testTarget(
            name: "InfrastructureTests",
            dependencies: ["Contract", "Infrastructure"],
            path: "Tests/InfrastructureTests"
        ),
        // GazzoMCPTests: the ask_permission tool's pure decision core
        // (argument decode, result-JSON composition, timeout/malformed →
        // deny) — the executable target is importable since Swift 5.5;
        // main.swift's top-level server bootstrap never runs under tests.
        .testTarget(
            name: "GazzoMCPTests",
            dependencies: [
                "GazzoMCP", "Contract", "Infrastructure",
                .product(name: "MCP", package: "swift-sdk"),
            ],
            path: "Tests/GazzoMCPTests"
        ),
    ]
)

// MARK: - stable-diffusion.cpp (CStableDiffusion + sd-spike)
//
// The vendored stable-diffusion.cpp static libraries are produced by
// `scripts/build-sdcpp.sh` (pinned clone into vendor/ + CMake Metal Release
// build into .build-sdcpp/ — both gitignored). The C wrapper target and the
// verification spike are appended ONLY when those artifacts exist, so a
// fresh clone stays `swift build`-green before the script has ever run.
//
// unsafeFlags is fine here: gazzo is a root package, never a dependency.
let sdcppRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let sdcppLibDir = sdcppRoot.appendingPathComponent(".build-sdcpp/lib")
if FileManager.default.fileExists(
    atPath: sdcppLibDir.appendingPathComponent("libstable-diffusion.a").path)
{
    package.products.append(
        // Spike executable — verification only, not a ring.
        .executable(name: "sd-spike", targets: ["sd-spike"]))
    // Give Infrastructure the real engine. The dependency AND
    // the link flags are conditional so a fresh clone (no static libs) still
    // builds green — `SDEngine.swift` falls back to its stub variant via
    // `#if canImport(CStableDiffusion)`. The linker settings live on the
    // Infrastructure target and propagate to every executable that links it
    // (gazzo, GazzoMCP, GazzoIntrospect, the test runners).
    if let infrastructure = package.targets.first(where: { $0.name == "Infrastructure" }) {
        infrastructure.dependencies.append("CStableDiffusion")
        infrastructure.linkerSettings = (infrastructure.linkerSettings ?? []) + [
            .unsafeFlags([
                "-L", sdcppLibDir.path,
                "-lstable-diffusion",
                "-lggml", "-lggml-base", "-lggml-cpu", "-lggml-metal", "-lggml-blas",
                "-lc++",
            ]),
            .linkedFramework("Metal"),
            .linkedFramework("MetalKit"),
            .linkedFramework("MetalPerformanceShaders"),
            .linkedFramework("Accelerate"),
            .linkedFramework("Foundation"),
        ]
    }
    package.targets.append(contentsOf: [
        // CStableDiffusion: the raw C API. Header-only wrapper — the shim
        // header re-exports vendor/stable-diffusion.cpp/include/stable-diffusion.h
        // by relative path; symbols come from the static libs at link time.
        .target(name: "CStableDiffusion", path: "Sources/CStableDiffusion"),
        // sd-spike: thin main proving Metal-backed generation, the
        // Unmanaged progress-callback trampoline, PNG output via ImageIO,
        // and sd_cancel_generation (SIGINT / --cancel-after). Excluded from
        // tests by design.
        .executableTarget(
            name: "sd-spike",
            dependencies: ["CStableDiffusion"],
            path: "Sources/sd-spike",
            linkerSettings: [
                .unsafeFlags([
                    "-L", sdcppLibDir.path,
                    "-lstable-diffusion",
                    "-lggml", "-lggml-base", "-lggml-cpu", "-lggml-metal", "-lggml-blas",
                    "-lc++",
                ]),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("MetalPerformanceShaders"),
                .linkedFramework("Accelerate"),
                .linkedFramework("Foundation"),
            ]
        ),
    ])
}
