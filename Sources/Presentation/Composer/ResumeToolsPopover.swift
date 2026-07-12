import SwiftUI

/// A compact "wrench" trigger the resume composer's controls row shows next
/// to the model picker/cwd chip — the resume-only allowed/disallowed-tools
/// re-specification this popover provides. Absent entirely from the start composer
/// (`ComposerView` only renders this when `!model.collectsLaunchOptions`):
/// start already collects tools in `NewSessionSetupView`'s full setup card,
/// which this is deliberately not a smaller copy of — it edits only the two
/// tool fields, via the same `ToolTokenField` the setup card and the settings
/// tools tab already share.
///
/// The edit here is call-scoped, not a rewrite of the session's persisted
/// `SessionMeta.launchOptions` — see `ComposerViewModel.resumeToolsOverride`'s
/// doc comment. `hasToolsOverride` badges the trigger so the popover being
/// closed never hides an active override from the user.
struct ResumeToolsPopover: View {
    let model: ComposerViewModel
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "wrench.and.screwdriver")
                .overlay(alignment: .topTrailing) {
                    if model.hasToolsOverride {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 6, height: 6)
                            .offset(x: 4, y: -2)
                    }
                }
        }
        .buttonStyle(.borderless)
        .help("Re-specify allowed/disallowed tools for this send only — evaporates after sending")
        .popover(isPresented: $isPresented) {
            content
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Tools for this send")
                .font(.headline)
            ToolTokenField(
                title: "--allowed-tools",
                prompt: "Allowed tools (e.g. Bash(git *))",
                tokens: model.allowedTools,
                catalog: model.toolCatalog,
                onAdd: { model.addTool($0) },
                onRemove: { model.removeTool($0) }
            )
            ToolTokenField(
                title: "--disallowed-tools",
                prompt: "Disallowed tools",
                tokens: model.disallowedTools,
                catalog: model.toolCatalog,
                onAdd: { model.addTool($0, disallowed: true) },
                onRemove: { model.removeTool($0, disallowed: true) }
            )
        }
        .padding(12)
        .frame(minWidth: 320, maxWidth: 380)
    }
}
