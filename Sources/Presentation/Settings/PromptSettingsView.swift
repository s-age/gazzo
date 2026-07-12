import AppKit
import SwiftUI
import Contract

/// The settings prompt tab: a *new* session's initial values — default model
/// and working directories — plus the send-key choice (Enter sends,
/// Slack-style, or Cmd+Enter sends with Enter as newline; persisted as
/// `GazzoSettings.keymapSwapped`, not `UserDefaults`).
///
/// **Working Directories** replaces the old single "Default Directory" field
/// with a managed list (`GazzoSettings.savedDirectories`): the first entry is
/// the new-session default cwd (`defaultWorkingDirectory(_:)`); every entry —
/// first included — is offered as a `.saved` quick pick in the composer's
/// directory candidate menu (`ComposerViewModel.directoryCandidates`).
///
/// Resume composers are deliberately out of scope: their model/cwd come from
/// the session's own `SessionMeta`, and Circuit re-applies its persisted
/// launch options — only the send key (a per-user habit, not a per-session
/// value) reaches them.
///
/// Every edit goes through the settings screen's single seam — read
/// `model.settings`, mutate a copy, `model.save(_:)` the whole value; no new
/// dispatch path, no Presentation-side copy of the settings.
package struct PromptSettingsView: View {
    private let model: SettingsViewModel

    package init(model: SettingsViewModel) {
        self.model = model
    }

    /// The lineup the model picker offers — the same effective-catalog
    /// derivation the composers' injected `modelCatalog` providers use, so
    /// a model added/hidden in the models tab is offered/withheld here too.
    private var effectiveCatalog: ModelCatalog.Lineup {
        ModelCatalog.effective(model.settings)
    }

    package var body: some View {
        Form {
            Section("New Session's Default Model") {
                Text("The initial selection in a new session's model picker — freely changeable before sending.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                modelPicker
                if let message = staleModelMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Section("Working Directories") {
                Text("The first entry is the working directory for a new session. All entries appear as quick picks in the composer's directory menu.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                workingDirectoriesList
                addDirectoryButton
            }
            Section("Send Key") {
                Picker("Key that sends the prompt", selection: sendsWithCommandEnterBinding) {
                    Text("Enter sends — newline is Shift+Enter").tag(false)
                    Text("Cmd+Enter sends — Enter is newline").tag(true)
                }
                .pickerStyle(.radioGroup)
                Text(
                    model.settings.keymapSwapped
                        ? "A new session's working directory is chosen from the composer's directory chip."
                        : "Cmd+Enter picks a new session's working directory then sends."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Default model (effective-catalog picker + "keep default" = nil)

    private var modelPicker: some View {
        Picker("Default Model", selection: defaultModelIDBinding) {
            Text("Keep default (equivalent to Haiku 4.5)").tag(String?.none)
            Section("Current Models") {
                ForEach(effectiveCatalog.current) { pickerRow($0) }
            }
            Section("Legacy") {
                ForEach(effectiveCatalog.legacy) { pickerRow($0) }
            }
            // A stored id the effective catalog no longer resolves (the user
            // model was deleted, the builtin since hidden) still needs a row —
            // an unmatched Picker selection renders blank. Kept, not rejected
            // (the tools tab's warn-don't-refuse policy); the runtime falls
            // back to the conventional default (`ModelCatalog.defaultModel`).
            if let stale = staleModelID {
                Section {
                    Text(stale).tag(String?.some(stale))
                }
            }
        }
    }

    private func pickerRow(_ info: ModelInfo) -> some View {
        Text("\(info.displayName) — \(info.alias)").tag(String?.some(info.alias))
    }

    private var defaultModelIDBinding: Binding<String?> {
        Binding(
            get: { model.settings.defaultModelID },
            set: { newValue in
                var settings = model.settings
                settings.defaultModelID = newValue
                model.save(settings)
            }
        )
    }

    /// The stored default id when the effective catalog no longer resolves it
    /// — drives the picker's extra row and the warning below it.
    private var staleModelID: String? {
        guard let id = model.settings.defaultModelID,
              ModelCatalog.resolve(cliValue: id, in: effectiveCatalog) == nil
        else { return nil }
        return id
    }

    private var staleModelMessage: String? {
        staleModelID.map {
            "\"\($0)\" cannot be resolved in the current catalog — new sessions will start with the default (equivalent to Haiku 4.5)."
        }
    }

    // MARK: - Working directories (managed list + NSOpenPanel + missing warning)

    /// Drag-to-reorder (`onMove`) + a per-row delete button — the bound
    /// collection is a copy of `model.settings.savedDirectories`, edited and
    /// saved back through the same settings-save seam, same as every other
    /// list on this tab.
    private var workingDirectoriesList: some View {
        let directories = model.settings.savedDirectories
        return Group {
            if directories.isEmpty {
                Text("None yet — the working directory resolves dynamically from the current location.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                List {
                    ForEach(Array(directories.enumerated()), id: \.element) { index, path in
                        directoryRow(path, isDefault: index == 0)
                            .contextMenu {
                                if index != 0 {
                                    Button("Set as Default") { setAsDefault(path) }
                                }
                                Button("Remove", role: .destructive) { removeDirectory(path) }
                            }
                    }
                    .onMove(perform: moveDirectories)
                }
                .frame(minHeight: CGFloat(directories.count) * 28 + 8, maxHeight: 200)
            }
        }
    }

    private func directoryRow(_ path: String, isDefault: Bool) -> some View {
        HStack(spacing: 8) {
            if isDefault {
                Text("Default")
                    .font(.caption2)
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }
            Text(path)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if !directoryExists(path) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help("This directory does not currently exist.")
            }
            Button {
                removeDirectory(path)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .help("Remove")
        }
    }

    private var addDirectoryButton: some View {
        Button {
            presentDirectoryPanel()
        } label: {
            Label("Add Directory…", systemImage: "folder.badge.plus")
        }
    }

    private func moveDirectories(from source: IndexSet, to destination: Int) {
        var settings = model.settings
        settings.savedDirectories.move(fromOffsets: source, toOffset: destination)
        model.save(settings)
    }

    /// Move an existing entry to the front — the "Set as Default" context
    /// menu action. A no-op when it's already first.
    private func setAsDefault(_ path: String) {
        var settings = model.settings
        guard let index = settings.savedDirectories.firstIndex(of: path), index != 0 else { return }
        settings.savedDirectories.remove(at: index)
        settings.savedDirectories.insert(path, at: 0)
        model.save(settings)
    }

    private func removeDirectory(_ path: String) {
        var settings = model.settings
        settings.savedDirectories.removeAll { $0 == path }
        model.save(settings)
    }

    /// `NSOpenPanel` with multi-select — every picked directory not already
    /// in the list is appended (order: as returned by the panel).
    private func presentDirectoryPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        guard panel.runModal() == .OK else { return }
        var settings = model.settings
        for url in panel.urls where !settings.savedDirectories.contains(url.path) {
            settings.savedDirectories.append(url.path)
        }
        guard settings != model.settings else { return }
        model.save(settings)
    }

    /// Warned, not rejected (the tools tab's policy): the runtime falls back
    /// to `usableWorkingDirectory()` (first entry) or is simply skipped as a
    /// candidate (other entries — `ComposerViewModel.directoryCandidates`)
    /// while the warning stands, and the setting comes back to life if the
    /// directory reappears.
    private func directoryExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    // MARK: - Send key

    /// `false` = Enter sends (the default) / `true` = Cmd+Enter sends and
    /// plain Enter inserts a newline — the persisted bool's meaning; the
    /// keymap side of the mapping lives in `ComposerKeymap.init(settings:)`.
    private var sendsWithCommandEnterBinding: Binding<Bool> {
        Binding(
            get: { model.settings.keymapSwapped },
            set: { newValue in
                var settings = model.settings
                settings.keymapSwapped = newValue
                model.save(settings)
            }
        )
    }
}
