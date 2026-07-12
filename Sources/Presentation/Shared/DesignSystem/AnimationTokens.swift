import SwiftUI

/// Named durations for the three `.easeInOut` animations used across
/// Presentation — values unchanged, just given a shared name in place of
/// magic numbers.
package enum AnimationTokens {
    /// `TurnRow`'s hover action-bar fade (120ms).
    package static let quick: Animation = .easeInOut(duration: 0.12)
    /// `ConversationView`'s scroll-to-bottom chip fade (150ms).
    package static let standard: Animation = .easeInOut(duration: 0.15)
    /// `ComposerUsageGauge`'s budget-ring update (200ms).
    package static let gauge: Animation = .easeInOut(duration: 0.2)
}
