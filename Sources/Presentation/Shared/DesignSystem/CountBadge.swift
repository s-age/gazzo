import SwiftUI

/// A pill-shaped count badge — icon + bold monospaced-digit count on a filled
/// capsule. Shared shape behind the permission (orange lock) and choice (blue
/// question bubble) badges, used consistently across the tab strip
/// and the sidebar row in `SessionsView`. Callers gate on `count > 0`
/// themselves (this view always renders once asked).
struct CountBadge: View {
    let count: Int
    let color: Color
    let systemImage: String
    let help: String

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: systemImage)
                .font(.system(size: 8, weight: .bold))
            Text("\(count)")
                .font(.caption2.bold())
                .monospacedDigit()
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(Capsule().fill(color))
        .help(help)
    }
}
