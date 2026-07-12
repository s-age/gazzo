import SwiftUI

/// The spacing rhythm already in use across Presentation (padding/`spacing:`
/// arguments) — named in place of the recurring 4/8/12/16 literals. Not every
/// call site has been migrated to these constants (a few one-off values exist
/// deliberately, e.g. tab-strip chrome); this enum exists so new code has a
/// name to reach for instead of retyping a magic number.
package enum Spacing {
    package static let xs: CGFloat = 4
    package static let sm: CGFloat = 8
    package static let md: CGFloat = 12
    package static let lg: CGFloat = 16
}

/// The two corner radii in use across Presentation: 6 for chips/inputs, 8 for
/// cards/popovers.
package enum Radius {
    package static let chip: CGFloat = 6
    package static let card: CGFloat = 8
}

/// The two "wash" opacities behind `CardBackground`: the neutral default card
/// fill, and the more subtle tinted-attention-card wash.
package enum Opacity {
    package static let cardBackground: Double = 0.5
    package static let cardWash: Double = 0.08
}
