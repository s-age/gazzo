import SwiftUI
import Contract

/// The unified search results — what the sidebar shows while a search is
/// active, replacing the selected pane's own list (switcher included; Esc
/// restores it). Rows are badged Managed/Unmanaged so the two catalogs read apart;
/// activating a row routes by source (`onOpen` — RootView switches the pane
/// and forwards to the matching open/select path). No `List` selection
/// binding: a hit is an *action* (open/preview it), not a persistent
/// selection state — the list stays up for opening several hits in a row.
package struct CatalogSearchResultsList: View {
    private let model: CatalogSearchViewModel
    private let onOpen: (CatalogSearchHit) -> Void

    package init(model: CatalogSearchViewModel, onOpen: @escaping (CatalogSearchHit) -> Void) {
        self.model = model
        self.onOpen = onOpen
    }

    package var body: some View {
        List(model.hits) { hit in
            Button {
                onOpen(hit)
            } label: {
                CatalogHitRow(hit: hit)
            }
            .buttonStyle(.plain)
        }
        .overlay {
            if !model.isSearching && model.hits.isEmpty {
                Text("No matches")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Search Results")
    }
}

/// One unified hit: source badge + snippet + the usual catalog caption line.
/// A name-only managed hit (`matchCount == 0`) says so instead of showing a
/// match count — its snippet *is* the matched name.
private struct CatalogHitRow: View {
    let hit: CatalogSearchHit

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                sourceBadge
                if let name = hit.name, hit.matchCount > 0 {
                    // A named managed session whose *content* matched: show
                    // the name too, so the row is recognizable — the snippet
                    // below carries the match.
                    Text(name)
                        .lineLimit(1)
                        .fontWeight(.medium)
                }
            }
            Text(hit.snippet)
                .lineLimit(2)
            HStack(spacing: 6) {
                Text(hit.cwd)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if hit.modifiedAt > .distantPast {
                    Text(hit.modifiedAt, format: .dateTime.month().day().hour().minute())
                }
                if hit.matchCount == 0 {
                    Text("Matched by name")
                } else {
                    Text(hit.matchCount == 1 ? "1 match" : "\(hit.matchCount) matches")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var sourceBadge: some View {
        switch hit.source {
        case .managed:
            Text("Managed")
                .font(.caption2.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(.blue))
        case .native:
            Text("Unmanaged")
                .font(.caption2.bold())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().stroke(.secondary))
        }
    }
}
