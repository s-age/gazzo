import Foundation
import Testing
import Contract
import Compute

// MARK: - Compute.Stream.mcpServerFailureWarning — the init-handshake health check
//
// "When does a run warn about its permission server" is assertable without a
// kernel; the stream loop's effect stage raises the global error banner iff
// this returns a message.

private let compute = StreamCompute()

private func handshake(_ servers: [MCPServerStatus]) -> StreamInit {
    StreamInit(claudeSessionID: "abc", model: "haiku", mcpServers: servers)
}

private func warning(_ servers: [MCPServerStatus], sessionID: SessionID = "session-1") -> String? {
    compute.mcpServerFailureWarning(
        MCPServerWarningComputePayload(handshake: handshake(servers), sessionID: sessionID)
    )
}

@Test func aPresentButFailedGazzoServerWarns() {
    let message = warning([MCPServerStatus(name: "gazzo", status: "failed")])
    #expect(message != nil)
    #expect(message?.contains("GazzoMCP") == true)
    #expect(message?.contains("failed") == true)
    #expect(message?.contains("session-1") == true)
}

@Test func aConnectedGazzoServerIsSilent() {
    #expect(warning([MCPServerStatus(name: "gazzo", status: "connected")]) == nil)
}

@Test func aPendingGazzoServerIsSilentToo() {
    // A healthy run's init event reports the stdio server as "pending" — the
    // MCP handshake settles after init, and the permission tool then works
    // normally. Warning here would false-positive every healthy session;
    // only "failed" is a proven-dead server.
    #expect(warning([MCPServerStatus(name: "gazzo", status: "pending")]) == nil)
}

@Test func anAbsentGazzoServerIsSilentHere() {
    // Absent = the spawn went flag-less (no plan) — that case is owned by the
    // App-boot resolution warning (`PermissionsState.promptToolUnavailableHint`),
    // not by the per-run handshake check; warning twice would double-report.
    #expect(warning([]) == nil)
}

@Test func anUnrelatedFailedServerIsNotOurWarning() {
    #expect(warning([MCPServerStatus(name: "other-server", status: "failed")]) == nil)
}
