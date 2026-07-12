import SwiftUI
import Contract

/// The settings models tab: what the composer picker and the
/// usage gauge actually offer/measure — the builtin `ModelCatalog` lineup
/// with per-model visibility toggles, plus the user-defined models
/// (`GazzoSettings.userModels`) with an add/edit/delete form.
///
/// Hiding a builtin only grays it out of the picker
/// (`hiddenBuiltinModelIDs`); the definition stays in code, so records it
/// wrote keep resolving and an app update can still ship new builtins.
///
/// Every edit goes through a single seam — read
/// `model.settings`, mutate a copy, `model.save(_:)` the whole value; no new
/// dispatch path, no Presentation-side copy of the settings. The form drafts
/// below are UI-local `@State` (arch-presentation: drafts stay in the view
/// layer, never the buffer).
package struct ModelsSettingsView: View {
    private let model: SettingsViewModel

    // MARK: Add/edit form drafts

    /// Blank falls back to the model id — a label is nice-to-have, the id is
    /// the identity.
    @State private var displayNameDraft = ""
    @State private var idDraft = ""
    /// Free text like the composer's `maxBudgetText` — parsed on commit so
    /// partial input never fights the user; unparsable disables the commit.
    @State private var contextWindowDraft = ""
    @State private var isLegacyDraft = false
    /// Non-`nil` while the form edits an existing user model (its current
    /// `UserModelSpec.id`); `nil` = the form adds a new one.
    @State private var editingID: String?

    package init(model: SettingsViewModel) {
        self.model = model
    }

    package var body: some View {
        Form {
            Section("Builtin — Current Models") {
                ForEach(ModelCatalog.current) { builtinRow($0) }
            }
            Section("Builtin — Legacy") {
                ForEach(ModelCatalog.legacy) { builtinRow($0) }
            }
            Section("User-Defined Models") {
                if model.settings.userModels.isEmpty {
                    Text("None yet — add one below when a new model ships.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(model.settings.userModels, id: \.id) { userModelRow($0) }
            }
            formSection
        }
        .formStyle(.grouped)
    }

    // MARK: - Builtin rows (visibility toggle only — never editable/deletable)

    private func builtinRow(_ info: ModelInfo) -> some View {
        let hidden = model.settings.hiddenBuiltinModelIDs.contains(info.alias)
        return HStack {
            modelLabel(displayName: info.displayName, id: info.alias, contextWindow: info.contextWindow)
                .opacity(hidden ? 0.4 : 1)
            Spacer()
            Button {
                toggleHidden(info.alias)
            } label: {
                Image(systemName: hidden ? "eye.slash" : "eye")
                    .foregroundStyle(hidden ? .secondary : .primary)
            }
            .buttonStyle(.plain)
            .help(hidden ? "Show in picker again" : "Hide from picker (the definition stays, so existing sessions' gauge resolution keeps working)")
        }
    }

    private func toggleHidden(_ alias: String) {
        var settings = model.settings
        if let index = settings.hiddenBuiltinModelIDs.firstIndex(of: alias) {
            settings.hiddenBuiltinModelIDs.remove(at: index)
        } else {
            settings.hiddenBuiltinModelIDs.append(alias)
        }
        model.save(settings)
    }

    // MARK: - User model rows

    private func userModelRow(_ spec: UserModelSpec) -> some View {
        HStack {
            modelLabel(displayName: spec.displayName, id: spec.id, contextWindow: spec.contextWindow)
            if spec.isLegacy {
                Text("Legacy")
                    .font(.caption2)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
            }
            Spacer()
            Button {
                beginEditing(spec)
            } label: {
                Image(systemName: "pencil")
            }
            .buttonStyle(.plain)
            .help("Edit")
            Button {
                delete(spec)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .help("Delete")
        }
    }

    private func modelLabel(displayName: String, id: String, contextWindow: Int) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(displayName)
            Text("\(id) — \(contextWindow.formatted()) tok")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func beginEditing(_ spec: UserModelSpec) {
        editingID = spec.id
        displayNameDraft = spec.displayName
        idDraft = spec.id
        contextWindowDraft = String(spec.contextWindow)
        isLegacyDraft = spec.isLegacy
    }

    private func delete(_ spec: UserModelSpec) {
        var settings = model.settings
        settings.userModels.removeAll { $0.id == spec.id }
        model.save(settings)
        if editingID == spec.id { resetForm() }
    }

    // MARK: - Add/edit form

    private var formSection: some View {
        Section(editingID == nil ? "Add User-Defined Model" : "Edit User-Defined Model") {
            TextField("Display Name", text: $displayNameDraft, prompt: Text("Shows the model id when blank"))
            TextField("model id", text: $idDraft, prompt: Text("The value passed to claude --model"))
            TextField("Context Window (tok)", text: $contextWindowDraft, prompt: Text("200000"))
            Picker("Section", selection: $isLegacyDraft) {
                Text("Current").tag(false)
                Text("Legacy").tag(true)
            }
            .pickerStyle(.segmented)
            if let message = validationMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack {
                if editingID != nil {
                    Button("Cancel") { resetForm() }
                }
                Spacer()
                Button(editingID == nil ? "Add" : "Update") { commitDraft() }
                    .disabled(!canCommit)
            }
        }
    }

    private var trimmedID: String {
        idDraft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var draftWindow: Int? {
        Int(contextWindowDraft.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The card's validation: a builtin-colliding id (hidden or not — hiding
    /// is presentation-only, the definition is still taken) and a duplicate
    /// user id are rejected with a message; an empty id / unparsable window
    /// just keeps the commit disabled (an incomplete form isn't an error).
    private var validationMessage: String? {
        guard !trimmedID.isEmpty else { return nil }
        if ModelCatalog.all.contains(where: { $0.alias == trimmedID }) {
            return "Cannot add a model with the same id as a builtin (even a hidden one)."
        }
        if model.settings.userModels.contains(where: { $0.id == trimmedID && $0.id != editingID }) {
            return "A user-defined model with this id already exists."
        }
        return nil
    }

    private var canCommit: Bool {
        guard !trimmedID.isEmpty, validationMessage == nil else { return false }
        guard let window = draftWindow, window > 0 else { return false }
        return true
    }

    private func commitDraft() {
        guard canCommit, let window = draftWindow else { return }
        let trimmedName = displayNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let spec = UserModelSpec(
            displayName: trimmedName.isEmpty ? trimmedID : trimmedName,
            id: trimmedID,
            contextWindow: window,
            isLegacy: isLegacyDraft
        )
        var settings = model.settings
        if let editingID, let index = settings.userModels.firstIndex(where: { $0.id == editingID }) {
            settings.userModels[index] = spec
        } else {
            settings.userModels.append(spec)
        }
        model.save(settings)
        resetForm()
    }

    private func resetForm() {
        editingID = nil
        displayNameDraft = ""
        idDraft = ""
        contextWindowDraft = ""
        isLegacyDraft = false
    }
}
