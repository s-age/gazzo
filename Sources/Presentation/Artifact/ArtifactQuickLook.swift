import AppKit
import Quartz
import SwiftUI

/// Space / double-click preview for one Artifact tile —
/// `QLPreviewPanel`, the only macOS preview surface with no SwiftUI-native
/// equivalent, so this is a thin `NSViewRepresentable` bridge rather than a
/// pure SwiftUI construct.
///
/// One data source per tile (`ArtifactQuickLookController`), armed with
/// exactly the tile's own URL — simpler than a single shared panel-wide
/// controller juggling "which tile is current," at the cost of the panel
/// only ever showing one image at a time with no arrow-key paging across the
/// grid (an acceptable scope: double-click/Space previews the selected tile,
/// not a full-catalog QuickLook slideshow).
///
/// `url` is a one-shot trigger: the view sets it to open/toggle the panel,
/// and `updateNSView` resets it to `nil` immediately after acting on it —
/// the same "publish an intent, consume it once" shape
/// `SpyViewModel.importedSessionID` uses for its own one-shot conduit.
final class ArtifactQuickLookController: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    fileprivate var currentURL: URL?

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        currentURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        currentURL as NSURL?
    }
}

/// The first-responder-capable host view: `QLPreviewPanel` is controlled via
/// the standard AppKit responder-chain protocol
/// (`acceptsPreviewPanelControl`/`beginPreviewPanelControl`/
/// `endPreviewPanelControl`), which only an `NSResponder` can implement.
final class ArtifactQuickLookHostView: NSView {
    let controller = ArtifactQuickLookController()

    override var acceptsFirstResponder: Bool { true }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    // `beginPreviewPanelControl`/`endPreviewPanelControl` override an
    // unaudited AppKit(QuickLookUI) category method, so the override itself
    // stays `nonisolated` even though `QLPreviewPanel.dataSource`/`delegate`
    // are `@MainActor`. AppKit only ever calls the responder-control methods
    // on the main thread, so `assumeIsolated` is safe here.
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = controller
            panel.delegate = controller
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            panel.delegate = nil
        }
    }

    /// Toggle the panel for `url` — closes it if already open (a second
    /// Space/double-click on the same tile dismisses, matching Finder's own
    /// QuickLook toggle behavior).
    func toggle(url: URL) {
        controller.currentURL = url
        window?.makeFirstResponder(self)
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible {
            panel.orderOut(nil)
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
        panel.reloadData()
    }
}

/// Invisible host — one per tile, sized to zero and placed behind the tile's
/// own content via `.background`.
struct ArtifactQuickLookHost: NSViewRepresentable {
    @Binding var pendingURL: URL?

    func makeNSView(context: Context) -> ArtifactQuickLookHostView {
        ArtifactQuickLookHostView()
    }

    func updateNSView(_ nsView: ArtifactQuickLookHostView, context: Context) {
        guard let url = pendingURL else { return }
        nsView.toggle(url: url)
        DispatchQueue.main.async { self.pendingURL = nil }
    }
}
