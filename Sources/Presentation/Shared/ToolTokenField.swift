import SwiftUI

// MARK: - Token field (chips + catalog completion + free text)

/// One tools input: committed entries as removable chips, a text field that
/// commits on Enter, and a completion menu filtered from the injected
/// catalog. Shared by the new-session setup card (`NewSessionSetupView`,
/// catalog = `ComposerViewModel.toolCatalog`) and the settings tools tab
/// (`ToolsSettingsView` — the default allowed/disallowed fields against the
/// effective catalog, plus a catalog-less use for the user-tool additions:
/// an empty `catalog` simply disables the picker button). Free-form patterns
/// (`Bash(git *)`, `mcp__…` ids) commit via Enter regardless of the catalog.
struct ToolTokenField: View {
    let title: String
    let prompt: String
    let tokens: [String]
    let catalog: [String]
    let onAdd: (String) -> Void
    let onRemove: (String) -> Void

    @State private var draft = ""
    @State private var isCatalogPresented = false

    /// Catalog entries matching the draft (all of them when it's empty).
    /// Committed entries stay listed — checked — so the picker can also
    /// *un*check them; hiding them would make it add-only.
    private var catalogMatches: [String] {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalog.filter { candidate in
            trimmed.isEmpty || candidate.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            if !tokens.isEmpty {
                FlowLayout(spacing: 4) {
                    ForEach(tokens, id: \.self) { token in
                        HStack(spacing: 3) {
                            Text(token)
                                .font(.callout)
                            Button {
                                onRemove(token)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(.quaternary))
                    }
                }
            }
            HStack(spacing: 6) {
                TextField(prompt, text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(commitDraft)
                // A popover with check rows, not a `Menu`: a menu dismisses
                // on every click, which makes picking several tools a
                // reopen-per-pick chore. The popover stays up across toggles
                // and closes on outside click / Esc.
                Button {
                    isCatalogPresented.toggle()
                } label: {
                    Image(systemName: "list.bullet")
                }
                .buttonStyle(.borderless)
                .disabled(catalogMatches.isEmpty)
                .help("Pick from the catalog (multiple allowed) — free-form entries add via Enter")
                .popover(isPresented: $isCatalogPresented) {
                    catalogPicker
                }
            }
        }
    }

    /// The multi-select catalog list: one check row per (draft-filtered)
    /// catalog entry, toggling membership without dismissing.
    private var catalogPicker: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(catalogMatches, id: \.self) { candidate in
                    let isOn = tokens.contains(candidate)
                    Button {
                        isOn ? onRemove(candidate) : onAdd(candidate)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: isOn ? "checkmark.square.fill" : "square")
                                .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
                            Text(candidate)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(6)
                }
            }
            .padding(4)
        }
        .frame(minWidth: 220, maxHeight: 280)
    }

    private func commitDraft() {
        onAdd(draft)
        draft = ""
    }
}

/// Minimal wrapping layout for the token chips — wraps to a new row when the
/// proposed width runs out (`Layout` protocol, macOS 13+).
struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal: proposal, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let placement = arrange(proposal: proposal, subviews: subviews)
        for (subview, position) in zip(subviews, placement.positions) {
            subview.place(
                at: CGPoint(x: bounds.minX + position.x, y: bounds.minY + position.y),
                proposal: .unspecified
            )
        }
    }

    private func arrange(
        proposal: ProposedViewSize, subviews: Subviews
    ) -> (size: CGSize, positions: [CGPoint]) {
        let maxWidth = proposal.width ?? .infinity
        var positions: [CGPoint] = []
        var origin = CGPoint.zero
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if origin.x > 0, origin.x + size.width > maxWidth {
                origin.x = 0
                origin.y += rowHeight + spacing
                rowHeight = 0
            }
            positions.append(origin)
            rowHeight = Swift.max(rowHeight, size.height)
            origin.x += size.width + spacing
            totalWidth = Swift.max(totalWidth, origin.x - spacing)
        }
        return (CGSize(width: totalWidth, height: origin.y + rowHeight), positions)
    }
}
