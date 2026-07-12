import SwiftUI

/// The card background used across turn rows, tool-use chips, permission/
/// choice cards and the setup sections: `.quaternary` at `Opacity
/// .cardBackground` by default, or a colored "wash" at `Opacity.cardWash` for
/// the two inline-prompt attention cards (blue for `ChoiceInlinePrompt`,
/// orange for `PermissionInlinePrompt`). `cornerRadius` is optional because
/// the two tinted attention cards fill a plain rectangle (no rounding) — pass
/// a radius only at the rounded-card call sites, to preserve each site's
/// existing shape exactly.
private struct CardBackground: ViewModifier {
    var tint: Color?
    var cornerRadius: CGFloat?

    private var style: AnyShapeStyle {
        if let tint {
            AnyShapeStyle(tint.opacity(Opacity.cardWash))
        } else {
            AnyShapeStyle(HierarchicalShapeStyle.quaternary.opacity(Opacity.cardBackground))
        }
    }

    func body(content: Content) -> some View {
        if let cornerRadius {
            content.background(style, in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            content.background(style)
        }
    }
}

extension View {
    /// Applies the shared card background. `tint` selects the subtle wash
    /// used by attention cards; omit it for the default neutral card fill.
    /// `cornerRadius` clips the fill to a rounded rect — omit it for a plain
    /// rectangle fill (the attention cards' existing shape).
    func cardBackground(_ tint: Color? = nil, cornerRadius: CGFloat? = nil) -> some View {
        modifier(CardBackground(tint: tint, cornerRadius: cornerRadius))
    }
}
