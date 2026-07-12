import SwiftUI
import AppKit
import Contract

/// What a `TurnRow` call site injects to render its turn's images: the
/// loader (kernel-backed — `TurnRow` itself holds no kernel), the
/// session whose `indexedRef` resolves `.base64` refs, and the optional
/// "Show in Artifact Pane" relay (the live conversation wires it to
/// `ConversationViewModel`'s conduit; the spy preview passes none). `nil`
/// context on `TurnRow` hides images entirely — a call site without a loader
/// could never materialize them.
struct TurnImageContext {
    let loader: TurnImageLoader
    let sessionID: SessionID
    var onRevealArtifact: ((ArtifactID) -> Void)? = nil
}

/// One turn's inline images: a single thumbnail, or a horizontally scrolling
/// strip when the turn carries several. Rendered by `TurnRow` *outside* its
/// Hide Tool Use gate — a generated image is conversation content, not tool
/// chatter — at a fixed row height (≤ the card's ~240pt), so a thumbnail
/// arriving asynchronously never changes the row's height mid-stream (only
/// its width; both are committed inside `Transaction(animation: nil)` — the
/// streaming-autofollow AttributeGraph-cycle precedent,
/// `Binding.withoutAnimation`).
struct TurnImagesRow: View {
    let images: [TurnImageRef]
    let context: TurnImageContext

    /// The strip's fixed height — under the card's ~240pt thumbnail cap and
    /// matched to the cache's 240px decode bound.
    static let tileHeight: CGFloat = 200

    var body: some View {
        if images.count == 1, let ref = images.first {
            TurnImageThumb(ref: ref, context: context)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: Spacing.sm) {
                    ForEach(images) { ref in
                        TurnImageThumb(ref: ref, context: context)
                    }
                }
            }
            .frame(height: Self.tileHeight)
        }
    }
}

// MARK: - One thumbnail

private struct TurnImageThumb: View {
    let ref: TurnImageRef
    let context: TurnImageContext

    private enum Phase {
        case loading
        case image(NSImage)
        /// A `.file` ref whose PNG was deleted from `~/.gazzo/images`.
        case missing
        /// Every other degradation: stale index, drift, undecodable bytes.
        case failed
    }

    @State private var phase: Phase = .loading
    @State private var quickLookURL: URL?

    var body: some View {
        content
            .frame(height: TurnImagesRow.tileHeight)
            .clipShape(RoundedRectangle(cornerRadius: Radius.card))
            .overlay(RoundedRectangle(cornerRadius: Radius.card).strokeBorder(.quaternary, lineWidth: 1))
            .background(ArtifactQuickLookHost(pendingURL: $quickLookURL))
            .contentShape(RoundedRectangle(cornerRadius: Radius.card))
            .focusable()
            .onTapGesture { presentQuickLook() }
            .onKeyPress(.space) {
                presentQuickLook()
                return .handled
            }
            .contextMenu { contextMenuContent }
            .task(id: ref.id) {
                // Lazy stacks recreate this view on scroll — the shared
                // NSCache makes the re-fetch a synchronous-fast hit. The
                // phase write is wrapped so the thumbnail's arrival can never
                // animate a layout change into the streaming autofollow
                // transaction (the beachball precedent).
                let result = await context.loader.thumbnail(for: ref, in: context.sessionID)
                withTransaction(Transaction(animation: nil)) {
                    switch result {
                    case .image(let image): phase = .image(image)
                    case .missing: phase = .missing
                    case .failed: phase = .failed
                    }
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            placeholder {
                ProgressView().controlSize(.small)
            }
        case .image(let image):
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .help("Click or press Space to preview")
        case .missing:
            placeholder {
                VStack(spacing: 6) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.title2)
                    Text("Image was deleted")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
            }
        case .failed:
            placeholder {
                VStack(spacing: 6) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.title2)
                    Text("Failed to load image")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    private func placeholder(@ViewBuilder _ label: () -> some View) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: Radius.card)
                .fill(.quaternary.opacity(0.5))
            label()
        }
        .frame(width: TurnImagesRow.tileHeight)
    }

    /// Click / Space → QuickLook (toggle — `ArtifactQuickLookHostView`'s
    /// Finder-like behavior). The URL is resolved lazily: `.file` refs open
    /// the full-size PNG itself; `.base64` refs go through a one-per-ref
    /// temp file.
    private func presentQuickLook() {
        Task {
            guard let url = await context.loader.quickLookURL(for: ref, in: context.sessionID) else { return }
            quickLookURL = url
        }
    }

    @ViewBuilder
    private var contextMenuContent: some View {
        if let url = context.loader.existingFileURL(for: ref) {
            Button("Show in Finder", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            // `.file` refs are gazzo images by construction (see
            // `TurnImageRef`), so an existing file always has an Artifact
            // row — but the relay is only offered where a call site wired
            // it (the live conversation; the spy preview passes none).
            if let artifactID = context.loader.artifactID(for: ref),
               let onRevealArtifact = context.onRevealArtifact {
                Button("Show in Artifact Pane", systemImage: "photo.stack") {
                    onRevealArtifact(artifactID)
                }
            }
        }
        if case .image = phase {
            Button("Copy Image", systemImage: "doc.on.doc") {
                copyImage()
            }
        }
    }

    /// Copies the FULL-size image (not the 240px thumbnail) — read fresh at
    /// copy time, never held in memory afterwards.
    private func copyImage() {
        Task {
            guard let image = await context.loader.fullImage(for: ref, in: context.sessionID) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([image])
        }
    }
}
