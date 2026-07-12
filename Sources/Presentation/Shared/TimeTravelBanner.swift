import SwiftUI
import Observation
import Kernel

/// Drives the DEBUG time-travel preview from the main window: reports whether
/// a past snapshot is currently reflected into the live buffer, and exits back
/// to the present.
/// `TimeTravelState` is a *kernel-owned* monitor state (like
/// `KernelErrorState` for the error banner), so reading it — and calling the
/// kernel's own `exitTimeTravel` — stays within Presentation's membrane: no
/// app pipeline owns this state. In release the preview state is never
/// allocated, so this always reports "live" and the banner compiles away.
@Observable
@MainActor
package final class TimeTravelViewModel {
    private let kernel: Kernel

    package init(kernel: Kernel) {
        self.kernel = kernel
    }

    package var isPreviewing: Bool {
        #if DEBUG
        kernel.buffer.read(TimeTravelState.self).previewRoot != nil
        #else
        false
        #endif
    }

    /// Short hex tag of the previewed flow root, mirroring the monitor's label.
    package var previewTag: String? {
        #if DEBUG
        kernel.buffer.read(TimeTravelState.self).previewRoot.map { String($0.uuidString.prefix(6)) }
        #else
        nil
        #endif
    }

    package func exit() {
        #if DEBUG
        kernel.exitTimeTravel()
        #endif
    }
}

/// The time-travel band: pinned to the top while the app shows a past
/// snapshot, it names the previewed flow and is the only live control until
/// you return to the present (`RootView` disables everything under it).
package struct TimeTravelBanner: View {
    let tag: String?
    let onReturn: () -> Void

    package init(tag: String?, onReturn: @escaping () -> Void) {
        self.tag = tag
        self.onReturn = onReturn
    }

    package var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "clock.arrow.circlepath")
            Text(tag.map { "Time-travel preview — flow \($0)" } ?? "Time-travel preview")
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Return to present", action: onReturn)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .foregroundStyle(.white)
        .background(.indigo, in: RoundedRectangle(cornerRadius: 8))
        .padding(8)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}
