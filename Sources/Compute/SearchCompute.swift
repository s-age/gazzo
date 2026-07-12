import Foundation
import Contract

// MARK: - SearchCompute — the cross-catalog search's merge
//
// Pure leaf handler behind `Callable.Compute.Search.mergeCatalogHits`, moved
// here from `Circuit/Search/SearchCatalog.swift` ("Compute decides, Circuit
// translates" — arch-circuit.md): the managed/native classification, the name
// match, the `CatalogSearchHit` composition and the sort policy are all
// decisions/compositions, so they live here; the Circuit stage only fetches
// the managed catalog and translates the merged rows into `.next`. The rich
// behavioral contract lives as the doc comment on the port requirement
// (`Contract/Ports/Compute.swift`).

extension SearchCompute {
    package func mergeCatalogHits(_ payload: MergeCatalogHitsComputePayload) -> [CatalogSearchHit] {
        let managedByID = Dictionary(
            payload.managed.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var hits = payload.content.map { hit -> CatalogSearchHit in
            let meta = managedByID[hit.id]
            return CatalogSearchHit(
                id: hit.id,
                source: meta == nil ? .native : .managed,
                name: meta?.name,
                cwd: hit.cwd,
                modifiedAt: hit.modifiedAt,
                matchCount: hit.matchCount,
                snippet: hit.snippet
            )
        }
        // trim + lowercase: the same case-insensitive substring semantics as
        // `HistoryCompute.match` (content side) — deliberately two
        // implementations, cross-referenced on both port docs.
        let needle = payload.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !needle.isEmpty {
            let contentIDs = Set(payload.content.map(\.id))
            for meta in payload.managed where !contentIDs.contains(meta.id) {
                guard let name = meta.name, name.lowercased().contains(needle) else { continue }
                hits.append(CatalogSearchHit(
                    id: meta.id,
                    source: .managed,
                    name: name,
                    cwd: meta.cwd,
                    modifiedAt: meta.lastResumedAt ?? .distantPast,
                    matchCount: 0,
                    snippet: name
                ))
            }
        }
        return hits.sorted {
            $0.modifiedAt == $1.modifiedAt ? $0.id < $1.id : $0.modifiedAt > $1.modifiedAt
        }
    }
}
