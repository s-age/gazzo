import SwiftUI
import Contract

/// Presentation-side styling for `RunStatus` (Contract) — the single source
/// of truth for status → color/icon, replacing three independently-written
/// switches (`ConversationView`'s status footer, `SessionsView`'s tab dot and
/// status badge). Each call site keeps its own visual *shape* (dot vs icon vs
/// footer text, and the "streaming" state's differing signifier); only the
/// color/icon-name mapping is deduplicated here.
extension RunStatus {
    /// The tint used for this status everywhere it renders (dot fill, icon
    /// foreground).
    package var tintColor: Color {
        switch self {
        case .streaming: .blue
        case .done: .green
        case .failed: .red
        case .stopped: .secondary
        }
    }

    /// The SF Symbol used for this status's icon call sites (the plain-dot
    /// call sites only need `tintColor`).
    package var symbolName: String {
        switch self {
        case .streaming: "dot.radiowaves.left.and.right"
        case .done: "checkmark.circle"
        case .failed: "xmark.circle"
        case .stopped: "stop.circle"
        }
    }
}
