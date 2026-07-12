import Foundation

// MARK: - Model catalog
//
// The current Claude model lineup, per Anthropic's models overview
// (platform.claude.com/docs/ja/about-claude/models/overview, captured
// 2026-07-03). One place to update when a model ships or retires — the
// composer's picker sections and the usage gauge's context-window
// denominator both read from here; nothing else may bake model ids.
//
// The settings models tab layers on top rather than replacing:
// `effective(_:)` derives the lineup actually on offer (builtins minus the
// hidden ones, plus the user-defined models), and `resolve`/`contextWindow`
// gain variants taking that lineup. The static builtin forms stay as the
// defaults and as the fallback for records a since-hidden model wrote.

/// One selectable Claude model: what the picker shows, what `claude --model`
/// receives, and the context window the usage gauge divides by.
package struct ModelInfo: Sendable, Hashable, Identifiable {
    /// Picker label, e.g. `"Opus 4.8"`.
    package let displayName: String
    /// The Claude API alias — also what `claude --model` accepts and what
    /// `SessionMeta.model` persists (e.g. `"claude-opus-4-8"`). Since the
    /// 4.6 generation these are pinned snapshots without a date suffix;
    /// older models' dated ids extend this alias as a prefix.
    package let alias: String
    package let contextWindow: Int

    package var id: String { alias }

    package init(displayName: String, alias: String, contextWindow: Int) {
        self.displayName = displayName
        self.alias = alias
        self.contextWindow = contextWindow
    }
}

package enum ModelCatalog {
    /// The picker's two sections as one value — what `effective(_:)` derives
    /// from the settings and what the composer picker / usage gauge take by
    /// injection (`ComposerViewModel.modelCatalog`,
    /// `ConversationViewModel`'s denominator resolution).
    package typealias Lineup = (current: [ModelInfo], legacy: [ModelInfo])

    /// The overview's headline comparison table, in its order.
    /// Mythos 5 is deliberately absent — Project Glasswing invite-only; the
    /// picker's Custom entry covers it.
    package static let current: [ModelInfo] = [
        ModelInfo(displayName: "Fable 5", alias: "claude-fable-5", contextWindow: 1_000_000),
        ModelInfo(displayName: "Opus 4.8", alias: "claude-opus-4-8", contextWindow: 1_000_000),
        ModelInfo(displayName: "Sonnet 5", alias: "claude-sonnet-5", contextWindow: 1_000_000),
        ModelInfo(displayName: "Haiku 4.5", alias: "claude-haiku-4-5", contextWindow: 200_000),
    ]

    /// The overview's "Legacy models" accordion, in its order. Opus 4.1 is
    /// deprecated (retires 2026-08-05) and omitted from the picker on
    /// purpose; `contextWindow(forModel:)` still resolves records it wrote.
    package static let legacy: [ModelInfo] = [
        ModelInfo(displayName: "Opus 4.7", alias: "claude-opus-4-7", contextWindow: 1_000_000),
        ModelInfo(displayName: "Opus 4.6", alias: "claude-opus-4-6", contextWindow: 1_000_000),
        ModelInfo(displayName: "Sonnet 4.6", alias: "claude-sonnet-4-6", contextWindow: 1_000_000),
        ModelInfo(displayName: "Sonnet 4.5", alias: "claude-sonnet-4-5", contextWindow: 200_000),
        ModelInfo(displayName: "Opus 4.5", alias: "claude-opus-4-5", contextWindow: 200_000),
    ]

    package static let all: [ModelInfo] = current + legacy

    /// The builtin lineup untouched by settings — the injection points'
    /// default value, and the fallback `contextWindow(forModel:in:)` consults
    /// for hidden builtins' records.
    package static let builtin: Lineup = (current, legacy)

    /// The lineup the settings actually put on offer: the builtin sections
    /// minus the hidden aliases, then the user-defined models appended to
    /// their chosen section (in their stored order). Hiding never deletes a
    /// definition — the static builtin forms below keep resolving records a
    /// hidden model wrote.
    package static func effective(_ settings: GazzoSettings) -> Lineup {
        let hidden = Set(settings.hiddenBuiltinModelIDs)
        var current = current.filter { !hidden.contains($0.alias) }
        var legacy = legacy.filter { !hidden.contains($0.alias) }
        for spec in settings.userModels {
            let info = ModelInfo(
                displayName: spec.displayName,
                alias: spec.id,
                contextWindow: spec.contextWindow
            )
            if spec.isLegacy {
                legacy.append(info)
            } else {
                current.append(info)
            }
        }
        return (current, legacy)
    }

    /// The model a *new* session defaults to: the prompt tab's
    /// `defaultModelID` resolved against the effective lineup — a pick lands
    /// on its pinned alias, exactly like the composer picker sends it. An
    /// unset id, or one the effective catalog no longer resolves (the user
    /// model was deleted, the builtin since hidden), falls back to the
    /// conventional `.haiku` — the pre-settings `GazzoApp` hardcode — so a
    /// stale setting can never stop a session from starting.
    package static func defaultModel(_ settings: GazzoSettings) -> ModelID {
        guard let id = settings.defaultModelID,
              let info = resolve(cliValue: id, in: effective(settings))
        else { return .haiku }
        return .raw(info.alias)
    }

    /// The catalog entry a `claude --model` value resolves to: the three CLI
    /// tier aliases land on their current-generation model; anything else
    /// matches by alias prefix (dated snapshot ids like
    /// `claude-sonnet-4-5-20250929` extend their alias). `nil` for values
    /// the catalog doesn't know — the composer treats those as Custom.
    package static func resolve(cliValue: String) -> ModelInfo? {
        resolve(cliValue: cliValue, in: builtin)
    }

    /// `resolve(cliValue:)` against an effective lineup instead of the
    /// builtin one — user-defined ids resolve, hidden builtins don't (the
    /// composer lands those on Custom, so a resume whose `SessionMeta.model`
    /// names a since-hidden model keeps working without resurrecting it).
    package static func resolve(cliValue: String, in lineup: Lineup) -> ModelInfo? {
        switch cliValue {
        case "opus": return lineup.current.first { $0.alias.contains("opus") }
        case "sonnet": return lineup.current.first { $0.alias.contains("sonnet") }
        case "haiku": return lineup.current.first { $0.alias.contains("haiku") }
        default: return (lineup.current + lineup.legacy).first { cliValue.hasPrefix($0.alias) }
        }
    }

    /// The context-window denominator for a full model id as session records
    /// report it (jsonl `message.model`, stream `modelUsage` keys) — or a
    /// CLI alias from an old `SessionMeta`. Unknown ids get the conservative
    /// 200k; `[1m]`-suffixed ids and Glasswing's Mythos run 1M.
    package static func contextWindow(forModel model: String?) -> Int {
        contextWindow(forModel: model, in: builtin)
    }

    /// `contextWindow(forModel:)` against an effective lineup — user-defined
    /// models' windows drive the gauge. A model the lineup doesn't know falls
    /// back to the **builtin** definitions before the conservative 200k:
    /// hiding a builtin is picker-only and must never shrink the gauge
    /// denominator of history it served.
    package static func contextWindow(forModel model: String?, in lineup: Lineup) -> Int {
        guard let model = model?.lowercased(), !model.isEmpty else { return 200_000 }
        if model.contains("[1m]") || model.contains("mythos") { return 1_000_000 }
        if let info = resolve(cliValue: model, in: lineup) { return info.contextWindow }
        if let info = resolve(cliValue: model, in: builtin) { return info.contextWindow }
        // Retired/deprecated ids the picker no longer offers but history
        // still contains (opus 4.1 and older) all ran a 200k window.
        return 200_000
    }
}
