import Foundation

/// One user-added picker model — the settings models tab's unit of "a new
/// model shipped and I don't want to wait for an app update". Merged into the
/// builtin `ModelCatalog` lineup by `ModelCatalog.effective(_:)`; never a
/// replacement for the builtin definitions, which stay in code so records
/// they wrote keep resolving (see `hiddenBuiltinModelIDs`).
package struct UserModelSpec: Sendable, Equatable, Codable {
    /// Picker label, e.g. `"Mythos 5"`.
    package var displayName: String
    /// The value `claude --model` receives — treated exactly like a builtin
    /// `ModelInfo.alias` by `ModelCatalog.resolve` (a dated snapshot id
    /// extends it as a prefix) and persisted into `SessionMeta.model` by a
    /// started session.
    package var id: String
    /// The usage gauge's denominator for sessions this model serves.
    package var contextWindow: Int
    /// Which picker section the model lands in — `false` = current models,
    /// `true` = legacy.
    package var isLegacy: Bool

    package init(displayName: String, id: String, contextWindow: Int, isLegacy: Bool) {
        self.displayName = displayName
        self.id = id
        self.contextWindow = contextWindow
        self.isLegacy = isLegacy
    }
}

/// The settings' image-generation section (`GazzoSettings.imageGen`) — the
/// image-generation tab's user knobs: per-family generation-default overrides plus
/// the engine's idle-unload lease. Same compat policy as the parent: every
/// field defaults and decodes via `decodeIfPresent`, so a settings.json
/// written before (or after) any field existed keeps decoding.
package struct ImageGenSettings: Sendable, Equatable, Codable {
    /// Per-family overrides of the generation defaults (steps / cfg /
    /// sampler / distilledGuidance — `ImageGenFamilyOverride`), keyed by
    /// `ImageModelFamily` (JSON keys are the raw values: `"sd"` /
    /// `"flux-dev"` / `"flux-schnell"`). A missing family = no overrides —
    /// its constants from the `ImageModelFamily` table apply. These sit on
    /// the middle rung of `normalize`'s priority ladder: a tool argument
    /// always wins over them.
    package var familyOverrides: [ImageModelFamily: ImageGenFamilyOverride] = [:]
    /// Seconds of engine inactivity after which the resident image model is
    /// freed. `nil` = the built-in default (the `GazzoMCP` process's env /
    /// 300 s fallback resolution); `0` or negative = never unload — the
    /// consumer maps that, this field only persists the raw user value.
    package var idleUnloadSeconds: Double?
    /// The `generate_image` tool's default model when a call omits `model` —
    /// this field's answer to "several models are installed" (the
    /// resolution ladder otherwise dead-ends there). Same
    /// addressing vocabulary `resolveGenerateImageModel` accepts: a bare
    /// model file name, a FLUX model *directory* name, or an absolute path.
    /// `nil` = unset — the ladder falls through to `GAZZO_IMAGEGEN_MODEL` /
    /// the sole-installed-model rule exactly as before this field existed.
    package var defaultModel: String?

    package init(
        familyOverrides: [ImageModelFamily: ImageGenFamilyOverride] = [:],
        idleUnloadSeconds: Double? = nil,
        defaultModel: String? = nil
    ) {
        self.familyOverrides = familyOverrides
        self.idleUnloadSeconds = idleUnloadSeconds
        self.defaultModel = defaultModel
    }

    private enum CodingKeys: String, CodingKey {
        case familyOverrides
        case idleUnloadSeconds
        case defaultModel
    }

    /// The parent's compat policy, applied one level down: both fields
    /// `decodeIfPresent` + default.
    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        familyOverrides = try container.decodeIfPresent(
            [ImageModelFamily: ImageGenFamilyOverride].self, forKey: .familyOverrides
        ) ?? [:]
        idleUnloadSeconds = try container.decodeIfPresent(Double.self, forKey: .idleUnloadSeconds)
        defaultModel = try container.decodeIfPresent(String.self, forKey: .defaultModel)
    }
}

/// The persisted app settings — the whole value of `~/.gazzo/settings.json`,
/// laid down as the persistence base the later settings tabs (models / tools /
/// prompt) add their domain fields to.
///
/// The compatibility policy is fixed here, before any field exists: every
/// future field ships with a default and decodes via `decodeIfPresent` (the
/// custom `init(from:)` below), so an older file (missing keys) and a newer
/// file (unknown keys — `JSONDecoder` ignores them) both decode. The store
/// falls back to `GazzoSettings()` only when the file is missing or
/// structurally unreadable — settings must never block boot.
package struct GazzoSettings: Sendable, Equatable, Codable {
    /// The models tab's user-defined additions, merged into the picker/gauge
    /// catalog by `ModelCatalog.effective(_:)`.
    package var userModels: [UserModelSpec] = []
    /// Builtin models hidden from the picker, by `ModelInfo.alias`. Hiding is
    /// presentation-only — the builtin definitions stay in code, so
    /// `ModelCatalog.resolve(cliValue:)` / `contextWindow(forModel:)` keep
    /// answering for records a hidden model wrote, and unhiding is a plain
    /// removal here (nothing to restore).
    package var hiddenBuiltinModelIDs: [String] = []
    /// The tools tab's user-added completion candidates —
    /// environment-specific names the builtin list can't know (MCP tool ids
    /// like `mcp__gazzo__ask_permission`, `Bash(git *)` patterns). Merged
    /// into the token fields' catalog by `ToolCatalog.effective(userTools:)`;
    /// never a replacement for `ToolCatalog.builtin`.
    package var userTools: [String] = []
    /// `--allowed-tools` entries pre-filled into a *new* session's
    /// launch-options card — an editable starting point, nothing more (the
    /// send carries whatever the card holds). Resume composers ignore this:
    /// a session's persisted `LaunchOptions` are re-applied by Circuit.
    package var defaultAllowedTools: [String] = []
    /// `--disallowed-tools` twin of `defaultAllowedTools`.
    package var defaultDisallowedTools: [String] = []
    /// The prompt tab's new-session default model, as a
    /// `claude --model` value (an effective-catalog alias, typically). `nil` =
    /// the conventional default (`ModelID.haiku` — the pre-settings
    /// `GazzoApp` hardcode). An id the effective catalog no longer resolves
    /// falls back the same way (`ModelCatalog.defaultModel(_:)`) — a stale
    /// setting must never block a session from starting. Resume composers
    /// ignore this: `SessionMeta.model` stays authoritative there.
    package var defaultModelID: String?
    /// The prompt tab's new-session working directories: the
    /// first entry is the new-session default cwd — a missing entry, or one
    /// that no longer exists, falls back to the dynamic
    /// `usableWorkingDirectory()` resolution (`defaultWorkingDirectory(_:)`).
    /// Entries beyond the first are quick picks the composer's directory
    /// candidate menu offers (`.saved`). Empty = dynamic resolution, exactly
    /// the pre-settings behavior.
    package var savedDirectories: [String] = []
    /// Which key sends the prompt: `false` (default) = Enter sends and
    /// Shift+Enter inserts a newline; `true` = Cmd+Enter sends and plain
    /// Enter inserts a newline (Presentation maps it via
    /// `ComposerKeymap.init(settings:)`). The field name predates that
    /// send-key reading — it is the persisted JSON key and the pre-settings
    /// `UserDefaults` key (`legacyKeymapDefaultsKey`) migrated by the store's
    /// one-shot load migration, so it stays. settings.json is the only
    /// source the app reads from here on.
    package var keymapSwapped: Bool = false
    /// The image-generation tab's knobs: per-family
    /// generation-default overrides + the idle-unload lease. The `GazzoMCP`
    /// process reads these through the shared `~/.gazzo` store, so a change
    /// here reaches the next `generate_image` call without a GUI restart.
    package var imageGen: ImageGenSettings = ImageGenSettings()

    /// The `UserDefaults` key the keymap toggle lived under before it
    /// moved into `keymapSwapped` — referenced only by
    /// `GazzoSettingsStore`'s one-shot load migration (the key itself is left
    /// in place, just never read again). Lives here rather than next to
    /// `ComposerKeymap` because the migration runs in Infrastructure, which
    /// cannot see Presentation.
    package static let legacyKeymapDefaultsKey = "gazzo.composer.keymapSwapped"

    package init(
        userModels: [UserModelSpec] = [],
        hiddenBuiltinModelIDs: [String] = [],
        userTools: [String] = [],
        defaultAllowedTools: [String] = [],
        defaultDisallowedTools: [String] = [],
        defaultModelID: String? = nil,
        savedDirectories: [String] = [],
        keymapSwapped: Bool = false,
        imageGen: ImageGenSettings = ImageGenSettings()
    ) {
        self.userModels = userModels
        self.hiddenBuiltinModelIDs = hiddenBuiltinModelIDs
        self.userTools = userTools
        self.defaultAllowedTools = defaultAllowedTools
        self.defaultDisallowedTools = defaultDisallowedTools
        self.defaultModelID = defaultModelID
        self.savedDirectories = savedDirectories
        self.keymapSwapped = keymapSwapped
        self.imageGen = imageGen
    }

    private enum CodingKeys: String, CodingKey {
        case userModels
        case hiddenBuiltinModelIDs
        case userTools
        case defaultAllowedTools
        case defaultDisallowedTools
        case defaultModelID
        case defaultDirectory
        case savedDirectories
        case keymapSwapped
        case imageGen
    }

    /// The compat policy in code: every field `decodeIfPresent` + default, so
    /// a settings.json written before the field existed decodes to the same
    /// value a fresh `GazzoSettings()` carries. New fields join this
    /// initializer (and `CodingKeys` — encoding stays synthesized), never the
    /// synthesized decoder, which would throw on the missing key.
    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        userModels = try container.decodeIfPresent([UserModelSpec].self, forKey: .userModels) ?? []
        hiddenBuiltinModelIDs = try container.decodeIfPresent([String].self, forKey: .hiddenBuiltinModelIDs) ?? []
        userTools = try container.decodeIfPresent([String].self, forKey: .userTools) ?? []
        defaultAllowedTools = try container.decodeIfPresent([String].self, forKey: .defaultAllowedTools) ?? []
        defaultDisallowedTools = try container.decodeIfPresent([String].self, forKey: .defaultDisallowedTools) ?? []
        defaultModelID = try container.decodeIfPresent(String.self, forKey: .defaultModelID)
        // One-shot migration: an older file's single `defaultDirectory` string
        // becomes `savedDirectories`' first entry, only while the newer field
        // is itself absent/empty — a persisted `savedDirectories` always wins,
        // same shape as the keymap migration below.
        let legacyDefault = try container.decodeIfPresent(String.self, forKey: .defaultDirectory)
        savedDirectories = try container.decodeIfPresent([String].self, forKey: .savedDirectories) ?? []
        if savedDirectories.isEmpty, let legacy = legacyDefault {
            savedDirectories = [legacy]
        }
        keymapSwapped = try container.decodeIfPresent(Bool.self, forKey: .keymapSwapped) ?? false
        imageGen = try container.decodeIfPresent(ImageGenSettings.self, forKey: .imageGen) ?? ImageGenSettings()
    }

    // NOTE: encoding cannot stay synthesized while `.defaultDirectory` remains
    // in `CodingKeys` as a decode-only case. Swift's `Encodable` synthesis
    // requires every `CodingKeys` case to match a stored property;
    // `.defaultDirectory` has none (the stored property was removed), so
    // synthesis fails to compile. An explicit `encode(to:)` is required
    // instead — it simply never touches `.defaultDirectory`, so only
    // `savedDirectories` is ever written, matching the *written* file's
    // intended shape.
    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(userModels, forKey: .userModels)
        try container.encode(hiddenBuiltinModelIDs, forKey: .hiddenBuiltinModelIDs)
        try container.encode(userTools, forKey: .userTools)
        try container.encode(defaultAllowedTools, forKey: .defaultAllowedTools)
        try container.encode(defaultDisallowedTools, forKey: .defaultDisallowedTools)
        try container.encodeIfPresent(defaultModelID, forKey: .defaultModelID)
        try container.encode(savedDirectories, forKey: .savedDirectories)
        try container.encode(keymapSwapped, forKey: .keymapSwapped)
        try container.encode(imageGen, forKey: .imageGen)
    }
}
