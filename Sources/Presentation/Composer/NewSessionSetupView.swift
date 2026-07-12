import SwiftUI
import AppKit
import Contract

/// The new-session tab's setup card — fills the area a conversation will
/// occupy once the session starts, which is exactly the lifetime of these
/// inputs: everything here is a start-time `claude -p` flag (plus gazzo's
/// own session name), impossible to change after the first send. Always
/// expanded (no disclosure): the header states that **only the prompt below
/// is required** and that model/working-directory should be checked on the
/// composer's own controls, so an untouched card is self-evidently fine.
///
/// Binds the same start `ComposerViewModel` the composer below uses —
/// `ComposerViewModel.submit` folds the card's state into
/// `ComposerSubmission.options`; this view never sends anything itself.
package struct NewSessionSetupView: View {
    @Bindable private var model: ComposerViewModel

    package init(model: ComposerViewModel) {
        self.model = model
    }

    package var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                nameSection
                toolsSection
                systemPromptSection
                runControlsSection
                addDirsSection
            }
            .padding(20)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("New Session", systemImage: "square.and.pencil")
                .font(.title2.bold())
            Text("Only the prompt in the composer below is required — everything in this card is optional.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text("Check the model and working directory in the composer's picker / folder chip before sending.")
                .font(.callout)
                .foregroundStyle(.orange)
        }
    }

    // MARK: - Name

    private var nameSection: some View {
        section("Name", systemImage: "tag") {
            TextField("Name (optional) — shown in the sidebar and tab", text: $model.name)
                .textFieldStyle(.roundedBorder)
        }
    }

    // MARK: - Allowed / disallowed tools

    private var toolsSection: some View {
        section("Tool Permissions", systemImage: "wrench.and.screwdriver") {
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
    }

    // MARK: - System prompt

    private var systemPromptSection: some View {
        section("System Prompt", systemImage: "text.alignleft") {
            TextEditor(text: $model.systemPromptText)
                .font(.body)
                .frame(minHeight: 60, maxHeight: 140)
                .overlay(alignment: .topLeading) {
                    if model.systemPromptText.isEmpty {
                        Text("Leave blank to omit the flag")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
                .overlay { RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(.separator) }
            Toggle(isOn: $model.replaceSystemPrompt) {
                Text("Replace the default (--system-prompt)")
                    .font(.callout)
            }
            .toggleStyle(.checkbox)
            .help("Off (default): --append-system-prompt — appends to the default system prompt. On: --system-prompt — replaces the default premise entirely, including CLAUDE.md discovery.")
        }
    }

    // MARK: - Permission mode / effort / budget

    private var runControlsSection: some View {
        section("Run Controls", systemImage: "dial.medium") {
            HStack(spacing: 16) {
                Picker("Permission mode", selection: $model.permissionModeChoice) {
                    Text("CLI default").tag(PermissionMode?.none)
                    ForEach(PermissionMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(PermissionMode?.some(mode))
                    }
                }
                .fixedSize()
                Picker("Effort", selection: $model.effortChoice) {
                    Text("CLI default").tag(EffortLevel?.none)
                    ForEach(EffortLevel.allCases, id: \.self) { level in
                        Text(level.rawValue).tag(EffortLevel?.some(level))
                    }
                }
                .fixedSize()
            }
            HStack(spacing: 6) {
                Text("Max budget (USD)")
                    .font(.callout)
                TextField("e.g. 5.00", text: $model.maxBudgetText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 90)
                    .help("--max-budget-usd — this session's API spending cap. Left blank or non-numeric, the flag is omitted.")
            }
        }
    }

    // MARK: - Additional directories

    private var addDirsSection: some View {
        section("Additional Directories", systemImage: "folder.badge.plus") {
            if !model.addDirs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(model.addDirs, id: \.self) { dir in
                        HStack(spacing: 6) {
                            Image(systemName: "folder")
                                .foregroundStyle(.secondary)
                            Text(dir)
                                .font(.callout)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button {
                                model.removeDirectory(dir)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            Button {
                presentAddDirPanel()
            } label: {
                Label("Add Directory… (--add-dir)", systemImage: "plus")
                    .font(.callout)
            }
            .help("Grant tool access to a directory outside the working directory")
        }
    }

    private func presentAddDirPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        if panel.runModal() == .OK {
            for url in panel.urls { model.addDirectory(url.path) }
        }
    }

    // MARK: - Section chrome

    private func section(
        _ title: String, systemImage: String,
        @ViewBuilder content: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: systemImage)
                .font(.headline)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .cardBackground(cornerRadius: Radius.card)
    }
}
