import Foundation

// gazzo-introspect: dump the architecture index (`.claude/introspect/
// index.json`) from the real wiring — see IndexAssembly.swift, which holds
// the whole assembly (this file stays thin so WiringTests can import the
// target and validate the same projection main runs; the GazzoMCPTests
// precedent — top-level code here never runs under tests).
//
// Debug-build only: the pipeline registry (`circuitWiringIntrospection()`)
// is `#if DEBUG`, so a release build has nothing to project.

#if DEBUG
try runGazzoIntrospectDump()
#else
FileHandle.standardError.write(Data(
    "gazzo-introspect requires a debug build — Circuit's WiringIntrospection registry is #if DEBUG. Run `swift run gazzo-introspect` (debug is the default configuration).\n".utf8
))
exit(1)
#endif
