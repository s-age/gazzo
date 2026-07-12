import AppKit
import SwiftUI
import UniformTypeIdentifiers
import Contract

/// The Artifact pane, split into the two halves `RootView`'s single
/// `NavigationSplitView` composes (the `SpySidebar`/`SpyDetail` and
/// `ImageGenSidebar`/`ImageGenDetail` shape):
///
/// - `ArtifactSidebar` — the thumbnail grid, newest first.
/// - `ArtifactDetail` — the selected image's fit preview + its metadata
///   (prompt with a copy button, model/size/steps/seed/cfg/sampler/duration/
///   origin), or a placeholder when nothing is selected.
package struct ArtifactSidebar: View {
    private let model: ArtifactViewModel

    package init(model: ArtifactViewModel) {
        self.model = model
    }

    package var body: some View {
        VStack(spacing: 0) {
            if model.catalog.isEmpty {
                emptyState
            } else {
                grid
            }
            Divider()
            refreshBar
        }
        .navigationTitle("Artifact")
        .task { model.refreshOnAppear() }
    }

    private var emptyState: some View {
        ContentUnavailableView(
            "No generated images yet",
            systemImage: "photo.on.rectangle.angled",
            description: Text("Images generated via the generate_image MCP tool appear here — ask Claude in a session to generate one.")
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 96, maximum: 140), spacing: Spacing.sm)],
                spacing: Spacing.sm
            ) {
                ForEach(model.catalog) { ref in
                    ArtifactTile(ref: ref, isSelected: model.selectedID == ref.id, model: model)
                }
            }
            .padding(Spacing.sm)
        }
    }

    /// The manual-refresh bar pinned at the bottom — the `ImageGenSidebar`/
    /// `SpySidebar` idiom.
    private var refreshBar: some View {
        HStack {
            Button {
                model.refresh()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
        }
        .padding(Spacing.sm)
    }
}

/// Presents a modal `NSSavePanel` for `ref`'s PNG and, once the user confirms
/// a destination, dispatches the download gesture — shared by the tile's
/// hover button, its context menu, and the detail view's Download action.
/// Overwrite confirmation is `NSSavePanel`'s
/// own standard behavior; `Infrastructure.Artifact.export` handles the actual
/// overwrite (remove + copy) once the payload lands.
@MainActor
private func presentExportPanel(for ref: ArtifactRef, model: ArtifactViewModel) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.png]
    panel.nameFieldStringValue = "\(ref.id).png"
    if panel.runModal() == .OK, let url = panel.url {
        model.export(ref.id, to: url)
    }
}

// MARK: - One tile

private struct ArtifactTile: View {
    let ref: ArtifactRef
    let isSelected: Bool
    let model: ArtifactViewModel

    @State private var thumbnail: NSImage?
    @State private var showDeleteConfirmation = false
    @State private var quickLookURL: URL?
    @State private var isHovering = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Radius.chip)
                .fill(.quaternary)
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: Radius.chip))
        .overlay(
            RoundedRectangle(cornerRadius: Radius.chip)
                .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
        )
        // Hover-revealed download affordance — opacity-only like TurnRow's
        // action bar, never conditional insertion, so the corner never
        // jumps under the pointer.
        .overlay(alignment: .topTrailing) {
            Button {
                presentExportPanel(for: ref, model: model)
            } label: {
                Image(systemName: "square.and.arrow.down.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.45))
                    .font(.title3)
            }
            .buttonStyle(.plain)
            .padding(6)
            .opacity(isHovering ? 1 : 0)
            .animation(AnimationTokens.quick, value: isHovering)
            .help("Download…")
        }
        .background(ArtifactQuickLookHost(pendingURL: $quickLookURL))
        .task(id: ref.id) {
            thumbnail = await ArtifactThumbnailCache.shared.thumbnail(for: ref)
        }
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .focusable()
        .onTapGesture(count: 2) { quickLookURL = ref.imageURL }
        .onTapGesture { model.select(ref.id) }
        .onKeyPress(.space) {
            quickLookURL = ref.imageURL
            return .handled
        }
        .help(ref.meta?.prompt ?? "No metadata")
        .contextMenu { contextMenuContent }
        .confirmationDialog(
            "Delete this image?", isPresented: $showDeleteConfirmation, titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { model.delete(ref.id) }
            Button("Cancel", role: .cancel) {}
        }
    }

    @ViewBuilder
    private var contextMenuContent: some View {
        Button("Show in Finder", systemImage: "folder") {
            NSWorkspace.shared.activateFileViewerSelecting([ref.imageURL])
        }
        Button("Download…", systemImage: "square.and.arrow.down") {
            presentExportPanel(for: ref, model: model)
        }
        if let prompt = ref.meta?.prompt {
            Button("Copy Prompt", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(prompt, forType: .string)
            }
        }
        if let originSessionID = ref.meta?.originSessionID,
           ref.meta?.origin == .mcp,
           model.originSessionExists(originSessionID) {
            Button("Open Originating Session", systemImage: "arrow.up.forward.app") {
                model.requestOpenOriginSession(originSessionID)
            }
        }
        Divider()
        Button("Delete…", systemImage: "trash", role: .destructive) {
            showDeleteConfirmation = true
        }
    }
}

// MARK: - Detail

package struct ArtifactDetail: View {
    private let model: ArtifactViewModel

    package init(model: ArtifactViewModel) {
        self.model = model
    }

    package var body: some View {
        if let selected = model.selected {
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.lg) {
                    downloadBar(selected)
                    preview(selected)
                    metaCard(selected)
                }
                .padding(Spacing.lg)
            }
        } else {
            ContentUnavailableView(
                "Select an image", systemImage: "photo.on.rectangle.angled",
                description: Text("Pick a thumbnail from the list to preview it here.")
            )
        }
    }

    /// Detail-view download entry point — unconditional on `meta` (unlike
    /// the copy-prompt button), since a download only needs the PNG, which
    /// every selected row has.
    private func downloadBar(_ ref: ArtifactRef) -> some View {
        HStack {
            Spacer()
            Button {
                presentExportPanel(for: ref, model: model)
            } label: {
                Label("Download…", systemImage: "square.and.arrow.down")
            }
        }
    }

    private func preview(_ ref: ArtifactRef) -> some View {
        AsyncImage(url: ref.imageURL) { phase in
            switch phase {
            case .success(let image):
                image
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            case .failure:
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 200)
            case .empty:
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 200)
            @unknown default:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: 480)
        .clipShape(RoundedRectangle(cornerRadius: Radius.card))
    }

    @ViewBuilder
    private func metaCard(_ ref: ArtifactRef) -> some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            if let meta = ref.meta {
                HStack(alignment: .top, spacing: Spacing.sm) {
                    Text(meta.prompt)
                        .font(.callout)
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(meta.prompt, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.plain)
                    .help("Copy prompt")
                }
                if !meta.negativePrompt.isEmpty {
                    Text("Negative: \(meta.negativePrompt)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Divider()
                Grid(alignment: .leading, verticalSpacing: 4) {
                    metaRow("Model", meta.model)
                    metaRow("Family", Self.familyDisplayName(meta.family))
                    metaRow("Size", "\(meta.width) × \(meta.height)")
                    metaRow("Steps", "\(meta.steps)")
                    metaRow("Seed", String(meta.seed))
                    metaRow("CFG", String(format: "%.1f", meta.cfg))
                    if let distilledGuidance = meta.distilledGuidance {
                        metaRow("Distilled Guidance", String(format: "%.1f", distilledGuidance))
                    }
                    metaRow("Sampler", meta.sampler.rawValue)
                    metaRow("Duration", "\(Int(meta.durationSec))s")
                    metaRow("Origin", meta.origin.rawValue)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else {
                Text("No metadata available")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground(cornerRadius: Radius.card)
    }

    private func metaRow(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label)
            Text(value)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
    }

    /// The meta card's own family label — short, for a dense info row (the
    /// settings imagegen tab's section titles spell the same
    /// `ImageModelFamily` case out more fully; the two are independent
    /// display strings).
    private static func familyDisplayName(_ family: ImageModelFamily) -> String {
        switch family {
        case .sd: "SD"
        case .fluxDev: "FLUX.1 dev"
        case .fluxSchnell: "FLUX.1 schnell"
        }
    }
}
