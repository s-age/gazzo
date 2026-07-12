import SwiftUI
import Contract

/// The settings tools tab: what the launch-options card's
/// allowed/disallowed token fields offer as completion — the builtin
/// `ToolCatalog` names (read-only reference) plus the user-added ones
/// (`GazzoSettings.userTools`, the "my MCP server's tool ids" escape hatch)
/// — and the default allowed/disallowed selections pre-filled into a *new*
/// session's card (`defaultAllowedTools`/`defaultDisallowedTools`; resume
/// never pre-fills — Circuit re-applies the session's persisted options).
///
/// Every edit goes through a single seam — read
/// `model.settings`, mutate a copy, `model.save(_:)` the whole value; no new
/// dispatch path, no Presentation-side copy of the settings.
package struct ToolsSettingsView: View {
    private let model: SettingsViewModel

    package init(model: SettingsViewModel) {
        self.model = model
    }

    /// The catalog the default-tools fields complete from — the same
    /// derivation the composers' injected `toolCatalog` providers use, so
    /// a tool added in the section above is offerable right below.
    private var effectiveCatalog: [String] {
        ToolCatalog.effective(userTools: model.settings.userTools)
    }

    package var body: some View {
        Form {
            Section("Builtin Tools (reference — always included as completion candidates)") {
                Text(ToolCatalog.builtin.joined(separator: ", "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Section("User-Added Tools") {
                Text("Add MCP tool names (e.g. mcp__gazzo__ask_permission) or patterns as completion candidates.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ToolTokenField(
                    title: "Additional completion candidates",
                    prompt: "Type a tool name and press Enter",
                    tokens: model.settings.userTools,
                    catalog: [], // free input only — this list IS the catalog's source
                    onAdd: { addUserTool($0) },
                    onRemove: { removeUserTool($0) }
                )
            }
            Section("New Session Defaults") {
                Text("Pre-filled into a new session's launch-options card — freely editable before sending.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ToolTokenField(
                    title: "--allowed-tools",
                    prompt: "Tools allowed by default",
                    tokens: model.settings.defaultAllowedTools,
                    catalog: effectiveCatalog,
                    onAdd: { addDefaultTool($0, disallowed: false) },
                    onRemove: { removeDefaultTool($0, disallowed: false) }
                )
                ToolTokenField(
                    title: "--disallowed-tools",
                    prompt: "Tools disallowed by default",
                    tokens: model.settings.defaultDisallowedTools,
                    catalog: effectiveCatalog,
                    onAdd: { addDefaultTool($0, disallowed: true) },
                    onRemove: { removeDefaultTool($0, disallowed: true) }
                )
                if let message = conflictMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Validation

    /// The both-lists warning: the CLI accepts the contradiction (disallow
    /// wins), so the entry is kept — flagged, not rejected — and the user
    /// resolves it by removing one chip.
    private var conflictMessage: String? {
        let conflicts = model.settings.defaultAllowedTools.filter {
            model.settings.defaultDisallowedTools.contains($0)
        }
        guard !conflicts.isEmpty else { return nil }
        return "Listed in both allowed and disallowed (disallowed takes priority): \(conflicts.joined(separator: ", "))"
    }

    // MARK: - Edits (read settings → mutate a copy → save the whole value)

    /// Trimmed, deduped, blank ignored — the composer card's `addTool`
    /// discipline. A builtin's name is also rejected as a duplicate:
    /// `ToolCatalog.effective` would collapse it anyway, so the chip would
    /// be a no-op lie.
    private func addUserTool(_ raw: String) {
        let tool = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tool.isEmpty, !effectiveCatalog.contains(tool) else { return }
        var settings = model.settings
        settings.userTools.append(tool)
        model.save(settings)
    }

    private func removeUserTool(_ tool: String) {
        var settings = model.settings
        settings.userTools.removeAll { $0 == tool }
        model.save(settings)
    }

    private func addDefaultTool(_ raw: String, disallowed: Bool) {
        let tool = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tool.isEmpty else { return }
        var settings = model.settings
        if disallowed {
            guard !settings.defaultDisallowedTools.contains(tool) else { return }
            settings.defaultDisallowedTools.append(tool)
        } else {
            guard !settings.defaultAllowedTools.contains(tool) else { return }
            settings.defaultAllowedTools.append(tool)
        }
        model.save(settings)
    }

    private func removeDefaultTool(_ tool: String, disallowed: Bool) {
        var settings = model.settings
        if disallowed {
            settings.defaultDisallowedTools.removeAll { $0 == tool }
        } else {
            settings.defaultAllowedTools.removeAll { $0 == tool }
        }
        model.save(settings)
    }
}
