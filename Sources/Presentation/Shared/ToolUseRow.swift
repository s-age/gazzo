import SwiftUI
import Contract

/// The global "Hide Tool Use" setting — one `UserDefaults` key shared by the
/// controls (the Sessions menu + the settings display tab) and every consumer
/// (`TurnRow` hides its tool rows when set). Default **true**: tool chatter
/// is noise until the user opts in.
package enum ToolUseDisplay {
    package static let hideDefaultsKey = "hideToolUses"
}

/// One tool invocation under an assistant turn. A summary without expandable
/// content stays the classic one-line chip; one with a body and/or result
/// becomes an accordion — the chip is the disclosure label, the expansion
/// shows the tool's input (unified diff for Edit/Write, pretty JSON
/// otherwise) and, once matched, its result.
struct ToolUseRow: View {
    let tool: ToolUseSummary
    /// Asked to decode the tool's lazy body/result on first expansion —
    /// windowed hydration keeps only a `payloadRef` (byte ranges); the
    /// dispatch fills the buffer, which re-renders this row with the real
    /// content. `nil` (spy preview) leaves ref-only rows as plain chips.
    var onLoadDetail: (() -> Void)? = nil

    @State private var isExpanded = false

    /// A payload that exists on disk but is not in memory yet — expandable,
    /// loading on first expansion. Requires a loader: without one the ref
    /// can never be filled, so the row stays a plain chip.
    private var needsDetailLoad: Bool {
        tool.body == nil && tool.result == nil && tool.payloadRef != nil && onLoadDetail != nil
    }

    var body: some View {
        if tool.body == nil && tool.result == nil && !needsDetailLoad {
            chip
        } else {
            DisclosureGroup(isExpanded: $isExpanded.withoutAnimation()) {
                Group {
                    if needsDetailLoad {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Loading…")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    } else {
                        details
                    }
                }
                .padding(.leading, 2)
                .padding(.top, 4)
            } label: {
                chip
            }
            .onChange(of: isExpanded) { _, expanded in
                if expanded, needsDetailLoad { onLoadDetail?() }
            }
        }
    }

    private var chip: some View {
        HStack(spacing: 4) {
            Image(systemName: "wrench.adjustable")
            Text(tool.name).bold()
            if let detail = tool.detail {
                Text(detail).lineLimit(1)
            }
        }
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch tool.body {
            case .diff(let path, let lines):
                if let path {
                    Text(path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                }
                diffView(lines)
            case .generic(let inputJSON):
                codeBlock(inputJSON)
            case nil:
                EmptyView()
            }
            if let result = tool.result {
                HStack(spacing: 4) {
                    Image(systemName: result.isError ? "xmark.circle" : "arrow.turn.down.right")
                    Text(result.isError ? "Error" : "Result")
                }
                .font(.caption2)
                .foregroundStyle(result.isError ? AnyShapeStyle(.red) : AnyShapeStyle(.tertiary))
                if result.text.isEmpty {
                    Text("(No output)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                } else {
                    codeBlock(result.text, tint: result.isError ? Color.red : nil)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Unified diff: one row per line, +/- gutter, green/red tint. Lines wrap
    /// (Compute already caps pathological sizes) so the row never scrolls
    /// horizontally inside the conversation column.
    private func diffView(_ lines: [DiffLine]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .top, spacing: 6) {
                    Text(marker(of: line.kind))
                        .foregroundStyle(color(of: line.kind) ?? Color.secondary)
                    Text(line.text.isEmpty ? " " : line.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption.monospaced())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background((color(of: line.kind) ?? .clear).opacity(0.14))
            }
        }
        .textSelection(.enabled)
        .clipShape(RoundedRectangle(cornerRadius: Radius.chip))
        .overlay(RoundedRectangle(cornerRadius: Radius.chip).stroke(.quaternary, lineWidth: 1))
    }

    private func marker(of kind: DiffLine.Kind) -> String {
        switch kind {
        case .added: "+"
        case .removed: "−"
        case .context: " "
        }
    }

    private func color(of kind: DiffLine.Kind) -> Color? {
        switch kind {
        case .added: .green
        case .removed: .red
        case .context: nil
        }
    }

    private func codeBlock(_ text: String, tint: Color? = nil) -> some View {
        Text(text)
            .font(.caption.monospaced())
            .foregroundStyle(tint.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(6)
            .cardBackground(cornerRadius: Radius.chip)
    }
}
