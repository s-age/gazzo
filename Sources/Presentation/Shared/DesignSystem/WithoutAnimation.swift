import SwiftUI

extension Binding {
    /// Wraps this binding's setter in a `Transaction(animation: nil)` so the
    /// write it drives is never animated — even if the call site (or, for a
    /// `DisclosureGroup`, SwiftUI's own internal toggle) would otherwise wrap
    /// it in `withAnimation`. The transaction is resolved at the point the
    /// value is written, which is what suppresses the built-in disclosure
    /// expand/collapse animation on `ThoughtRow`, `ToolUseRow` and
    /// `PermissionInlinePrompt`: their accordions must resize in one shot,
    /// never mid-frame, or a layout change landing during a streaming
    /// turn's autoscroll can start an AttributeGraph feedback loop that
    /// hangs the main thread.
    func withoutAnimation() -> Binding<Value> {
        // `self` is captured by value into two escaping closures below; a
        // Binding isn't Sendable, so bind it through a local that opts out —
        // both closures still only ever run on the view's own actor (SwiftUI
        // invokes accessors where the binding was read), same as any other
        // derived `Binding(get:set:)` in this codebase.
        nonisolated(unsafe) let base = self
        return Binding(
            get: { base.wrappedValue },
            set: { newValue in
                withTransaction(Transaction(animation: nil)) { base.wrappedValue = newValue }
            }
        )
    }
}
