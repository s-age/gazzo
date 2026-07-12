import Foundation
import Contract

/// The Artifact browser's pure decision: sidecar decoding +
/// PNG/sidecar pairing + sort. Stateless — `Infrastructure.Artifact.scan`
/// already read every file's bytes; this device only decodes and orders them.
package struct ArtifactCompute: ArtifactComputing {
    package init() {}

    package func pair(_ entries: [ArtifactFileEntry]) -> [ArtifactRef] {
        entries
            .map { entry -> ArtifactRef in
                let meta = entry.metaData.flatMap { data in
                    try? Self.makeDecoder().decode(GenImageMeta.self, from: data)
                }
                return ArtifactRef(
                    id: entry.id,
                    imageURL: URL(fileURLWithPath: entry.imagePath),
                    meta: meta,
                    createdAt: meta?.createdAt ?? entry.fileCreatedAt
                )
            }
            .sorted { lhs, rhs in
                lhs.createdAt == rhs.createdAt ? lhs.id > rhs.id : lhs.createdAt > rhs.createdAt
            }
    }

    /// Same on-disk date convention as every other `~/.gazzo` writer/reader —
    /// `GenImageMeta`'s own `.iso8601` encoder (`SDEngine.writeOutputs`).
    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
