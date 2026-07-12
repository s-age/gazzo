import SwiftUI
import Contract

/// One session's conversation reduced to the composer gauge's numbers.
/// Derived by `ConversationViewModel.stats(for:)` from `ConversationState`
/// (deduped by `Turn.messageID`: an API call is one `message.id`, a tool
/// use is one `tool_use` block, the context size is the newest
/// usage-bearing record's `contextTokens`).
package struct ConversationStats: Equatable {
    let apiCalls: Int
    let toolUses: Int
    /// The session's current context occupancy in tokens — `0` when no
    /// record carried usage (a session hydrating, or drift).
    let contextTokens: Int
    /// Session-lifetime tokens *newly written into* context (fresh input +
    /// cache creation, summed per API call). Deliberately excludes cache
    /// reads — those replay existing context and would dwarf everything.
    let cumulativeNewInputTokens: Int
    /// Session-lifetime output tokens, summed per API call.
    let cumulativeOutputTokens: Int
    /// The model id that served the newest usage-bearing call — what picked
    /// the `contextWindow` denominator. `nil` → conservative 200k.
    let model: String?
    /// The gauge's denominator for `contextTokens` — resolved by
    /// `ConversationViewModel` against the **effective** model catalog
    /// (`ModelCatalog.contextWindow(forModel:in:)`), so a user-defined
    /// model's window sizes the donut and the gauge never resolves models
    /// itself.
    let contextWindow: Int

    init(
        apiCalls: Int,
        toolUses: Int,
        contextTokens: Int,
        cumulativeNewInputTokens: Int = 0,
        cumulativeOutputTokens: Int = 0,
        model: String? = nil,
        contextWindow: Int = 200_000
    ) {
        self.apiCalls = apiCalls
        self.toolUses = toolUses
        self.contextTokens = contextTokens
        self.cumulativeNewInputTokens = cumulativeNewInputTokens
        self.cumulativeOutputTokens = cumulativeOutputTokens
        self.model = model
        self.contextWindow = contextWindow
    }
}

/// The composer controls row's session gauge: `API Call: X / Tool Use: Y`
/// plus a donut of the current context-window occupancy. Replaces the
/// per-turn "1,125→118 tok" header text, which under-read the context by
/// orders of magnitude (the bulk of a call's prompt arrives as cache reads,
/// not `input_tokens`). Lifetime consumption stays tooltip-only, in absolute
/// tokens — a cumulative *percentage* of the window proved meaningless
/// (window-multiples read as an error, not a measure).
struct ComposerUsageGauge: View {
    let stats: ConversationStats

    /// The gauge's denominator, from the model that actually served the
    /// session's newest call (the jsonl's own `message.model` — NOT the
    /// composer's picker, which is only the *next* run's alias). Resolution
    /// happened in `ConversationViewModel.stats(for:)` against the effective
    /// catalog — the same lineup the picker offers, user models included.
    private var window: Int { stats.contextWindow }

    private var fraction: Double {
        Double(stats.contextTokens) / Double(window)
    }

    /// The user's thresholds: green below 50%, yellow from 50%, red from 75%.
    private var gaugeColor: Color {
        switch fraction {
        case ..<0.5: .green
        case ..<0.75: .yellow
        default: .red
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            fullLayout
            compactLayout // no width for labels: donut + percentage only
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .help(gaugeHelp)
    }

    private var fullLayout: some View {
        HStack(spacing: 6) {
            Text("API Call: \(stats.apiCalls) / Tool Use: \(stats.toolUses)")
                .fixedSize(horizontal: true, vertical: false) // guard against a stray sub-pixel wrap after ViewThatFits picks this layout
            percentGauge
        }
    }

    private var compactLayout: some View {
        percentGauge
    }

    private var percentGauge: some View {
        HStack(spacing: 6) {
            donut
            Text(fraction, format: .percent.precision(.fractionLength(0)))
                .monospacedDigit()
        }
    }

    private var gaugeHelp: String {
        let model = stats.model ?? "Unknown model (assuming 200k)"
        return """
        API calls: \(stats.apiCalls) / Tool uses: \(stats.toolUses)
        Current context: \(stats.contextTokens.formatted()) / \(window.formatted()) tok — \(model)
        Lifetime (excluding cache reads): input \(stats.cumulativeNewInputTokens.formatted()) / output \(stats.cumulativeOutputTokens.formatted()) tok
        """
    }

    private var donut: some View {
        ZStack {
            Circle()
                .stroke(.quaternary, lineWidth: 3)
            Circle()
                .trim(from: 0, to: min(fraction, 1))
                .stroke(gaugeColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(-90)) // 12 o'clock start
        }
        .frame(width: 14, height: 14)
        .animation(AnimationTokens.gauge, value: fraction)
    }
}
