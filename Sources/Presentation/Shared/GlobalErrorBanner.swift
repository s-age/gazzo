import SwiftUI
import Observation
import Kernel

/// Reads the global error channel from the buffer and clears it — the single
/// place Presentation observes `KernelErrorState`. Written by the kernel's
/// default error sink when a dispatched command fails, and by the agent
/// executors' `catch` (`publishAgentRunFailure`) for big-picture run failures
/// (the sagas are `call`-driven, so the dispatch sink never sees them).
///
/// `dismiss()` mutates the buffer — the one sanctioned exception to
/// Presentation's never-write rule: `KernelErrorState` is the *kernel's own*
/// channel, documented "cleared by whoever displays it" — not an app state a
/// pipeline owns.
@Observable
@MainActor
package final class GlobalErrorViewModel {
    private let kernel: Kernel

    package init(kernel: Kernel) {
        self.kernel = kernel
    }

    var message: String? { kernel.buffer.read(KernelErrorState.self).message }

    func dismiss() {
        kernel.buffer.mutate(KernelErrorState.self) { $0.message = nil }
    }
}

/// The global banner: renders `KernelErrorState.message` across the top of
/// the window whenever one is set; hidden otherwise. Kept deliberately dumb —
/// one message, one dismiss.
package struct GlobalErrorBanner: View {
    private let model: GlobalErrorViewModel

    package init(model: GlobalErrorViewModel) {
        self.model = model
    }

    package var body: some View {
        if let message = model.message {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                // Whole message, wrapping (never truncated) and selectable —
                // the banner is the only place a dispatch/run failure's full
                // text exists, so the user must be able to read and copy it.
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Spacer()
                Button {
                    model.dismiss()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss error")
            }
            .font(.callout)
            .padding(10)
            .background(.quaternary)
        }
    }
}
