import SwiftUI
import Contract

/// The spy browser, split into the two halves `RootView`'s single
/// `NavigationSplitView` composes (no split view of its own):
///
/// - `SpySidebar` — the sidebar half: the unmanaged native sessions
///   (last-modified descending, straight from the buffer), with the search
///   field above the list. Tab (or the toolbar button) toggles the scope
///   project ↔ all; selecting a row dispatches `selectSession`. Each row's
///   context menu carries the Import affordance.
/// - `SpyDetail` — the detail half: the selected session's conversation
///   preview. No toolbar items of its own — the window's top-right strip
///   stays gear-only.
///
/// The spy has no search field of its own — session search is the window-top
/// cross-catalog field (`CatalogSearchViewModel`), whose unified results
/// replace the whole sidebar while active. The row context menu's Import
/// action opens a name sheet (blank name allowed) and dispatches
/// `importSession` for that row's id; a successful import removes the row
/// from the catalog via the managed-session exclusion already applied in the
/// view model.
package struct SpySidebar: View {
    private let model: SpyViewModel
    /// The row whose Import was picked from the context menu — `nil` means
    /// the name sheet is closed. View-local UI state (same idiom as
    /// `SessionsSidebar.pendingDeleteID`): the target is the row the menu
    /// was opened on, not the selection, so it rides alongside the sheet.
    @State private var importTargetID: SessionID?
    @State private var importName = ""

    package init(model: SpyViewModel) {
        self.model = model
    }

    private var selection: Binding<SessionID?> {
        Binding(
            get: { model.selectedID },
            set: { if let id = $0 { model.select(id) } }
        )
    }

    package var body: some View {
        VStack(spacing: 0) {
            summariesList
            Divider()
            refreshBar
        }
        .navigationTitle("Spy")
        .task { model.fetchOnAppear() }
        .onChange(of: model.selectedID) { model.selectionDidSettle() }
        .toolbar {
            ToolbarItem {
                Button(action: model.toggleScope) {
                    Label(scopeLabel, systemImage: scopeSymbol)
                }
                .help("Toggle scope: project ↔ all (Tab)")
            }
        }
    }

    /// The manual-refresh bar pinned at the bottom of the sidebar — same
    /// structural idiom as `SessionsSidebar`'s bottom `Divider()` + `HStack`
    /// (`SessionsView.swift:156-165`). While `isLoading` the label swaps for a
    /// spinner and the button disables, so a second tap can't re-fire mid-fetch.
    private var refreshBar: some View {
        HStack {
            Button { model.refresh() } label: {
                if model.isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            .disabled(model.isLoading)
        }
        .padding(8)
    }

    private var summariesList: some View {
        List(selection: selection) {
            ForEach(model.summaries) { summary in
                SummaryRow(summary: summary)
                    .tag(summary.id)
                    .contextMenu {
                        Button {
                            importName = ""
                            importTargetID = summary.id
                        } label: {
                            Label("Import…", systemImage: "square.and.arrow.down")
                        }
                    }
            }
            // The infinite scroll's bottom sentinel: visible only while more
            // sessions remain (SpyState.remainingRefs); scrolling it into
            // view pages the next SpyCatalog.pageSize in. Re-appearance
            // (after the append pushes it back out of the viewport) is what
            // arms the next page — the ConversationView older-turns sentinel
            // precedent.
            if model.hasMoreSessions {
                HStack(spacing: 6) {
                    Spacer()
                    ProgressView().controlSize(.small)
                    Text("Loading more sessions…")
                    Spacer()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .onAppear { model.loadMoreSessions() }
            }
        }
        .sheet(isPresented: Binding(
            get: { importTargetID != nil },
            set: { if !$0 { importTargetID = nil } }
        )) {
            ImportSheet(
                name: $importName,
                onImport: {
                    if let id = importTargetID {
                        model.importSession(id, name: importName)
                    }
                    importTargetID = nil
                },
                onCancel: { importTargetID = nil }
            )
        }
        .overlay {
            if model.isLoading {
                ProgressView()
            } else if model.summaries.isEmpty {
                Text("No sessions in this scope")
                    .foregroundStyle(.secondary)
            }
        }
        .onKeyPress(.tab) {
            model.toggleScope()
            return .handled
        }
    }

    private var scopeLabel: String {
        switch model.scope {
        case .all: "All projects"
        case .project(let cwd): (cwd as NSString).lastPathComponent
        }
    }

    private var scopeSymbol: String {
        switch model.scope {
        case .all: "globe"
        case .project: "folder"
        }
    }
}

/// The detail half: the selected session's preview. Import is available from
/// the sidebar rows' context menu — no toolbar items here. See the pane overview
/// on `SpySidebar`.
package struct SpyDetail: View {
    private let model: SpyViewModel

    package init(model: SpyViewModel) {
        self.model = model
    }

    package var body: some View {
        if model.selectedID == nil {
            Text("Select a session to preview it")
                .foregroundStyle(.secondary)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(model.preview) { turn in
                        TurnRow(
                            turn: turn,
                            // Preview turns carry `.file` refs only (full
                            // parse, no byte ranges — see SpyViewModel.
                            // imageLoader); no Artifact relay here — the
                            // reveal conduit belongs to the live
                            // conversation.
                            imageContext: TurnImageContext(
                                loader: model.imageLoader,
                                sessionID: model.selectedID ?? ""
                            )
                        )
                    }
                }
                .padding()
            }
        }
    }
}

// MARK: - Rows

private struct SummaryRow: View {
    let summary: SessionSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(summary.firstPrompt ?? "(no prompt)")
                .lineLimit(2)
            HStack(spacing: 6) {
                Text(summary.cwd)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(summary.modifiedAt, format: .dateTime.month().day().hour().minute())
                Text("\(summary.turnCount) messages")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

/// The import name-input sheet — blank name is a valid submission (the
/// pipeline folds blank/whitespace-only into `nil`).
private struct ImportSheet: View {
    @Binding var name: String
    let onImport: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import session")
                .font(.headline)
            TextField("Name (optional)", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(onImport)
            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Import", action: onImport)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 320)
    }
}
