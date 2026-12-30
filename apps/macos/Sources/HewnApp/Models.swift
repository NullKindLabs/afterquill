import Foundation

enum SpokenLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case en
    case es
    case fr
    case hi
    case kn
    case bn
    case ta
    case te
    case ml
    case mr
    case gu
    case pa
    case ur
    case ne
    case de
    case it
    case pt
    case ja
    case ko
    case zh
    case ar
    case ru
    var supportsTranslationToEnglish: Bool { self != .en }

    /// Mirrors `SpokenLanguage::speech_is_reliable` in hewn-core, which decides what goes to Review.
    /// scripts/language-parity.test.mjs keeps the two lists equal.
    var isExperimental: Bool {
        switch self {
        case .kn, .bn, .te, .ml, .mr, .gu, .pa, .ur, .ne: return true
        default: return false
        }
    }

    /// Mirrors `SpokenLanguage::prefers_large_speech_model` in hewn-core.
    /// scripts/language-parity.test.mjs keeps the two lists equal.
    var prefersLargeSpeechModel: Bool {
        switch self {
        case .hi, .ta, .kn, .bn, .te, .ml, .mr, .gu, .pa, .ur, .ne: return true
        default: return false
        }
    }

    /// The large speech model fixes Kannada, but not the other experimental languages.
    /// Mirrors `SpokenLanguage::large_speech_is_reliable` in hewn-core.
    func isExperimental(withLargeModel large: Bool) -> Bool {
        isExperimental && !(large && self == .kn)
    }

    /// Picker label. Says up front which languages the installed speech model struggles with.
    func pickerLabel(withLargeModel large: Bool) -> String {
        isExperimental(withLargeModel: large) ? "\(displayName) (experimental)" : displayName
    }

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .en: return "English"
        case .es: return "Spanish"
        case .fr: return "French"
        case .hi: return "Hindi"
        case .kn: return "Kannada"
        case .bn: return "Bengali"
        case .ta: return "Tamil"
        case .te: return "Telugu"
        case .ml: return "Malayalam"
        case .mr: return "Marathi"
        case .gu: return "Gujarati"
        case .pa: return "Punjabi"
        case .ur: return "Urdu"
        case .ne: return "Nepali"
        case .de: return "German"
        case .it: return "Italian"
        case .pt: return "Portuguese"
        case .ja: return "Japanese"
        case .ko: return "Korean"
        case .zh: return "Chinese"
        case .ar: return "Arabic"
        case .ru: return "Russian"
        }
    }
}

/// Curated models with a special role. Mirrors hewn-runtime `models.rs`.
let defaultSpeechModelId = "whisper-small-q5_1"
let largeSpeechModelId = "whisper-large-v3-q5_0"
/// Runtime of speech models that write only English.
let parakeetRuntime = "parakeet"
/// Runtime of small speech packs that each write only their listed languages.
let tinyASRRuntime = "tinyasr"

/// What to expect from one language with the installed models, and the model that would help.
struct LanguageGuidance: Equatable, Sendable {
    var note: String
    var needsModel: Bool = false
}

func languageGuidance(
    spoken: SpokenLanguage,
    mode: OutputMode,
    hasLargeSpeech: Bool,
    hasTranslator: Bool
) -> LanguageGuidance? {
    let name = spoken.displayName
    let toEnglish = mode == .translateToEnglish
    if spoken == .hi {
        guard !hasLargeSpeech else { return nil }
        return LanguageGuidance(
            note: toEnglish
                ? "The standard speech model got about half of our Hindi to English tests wrong, so results open in Review. The large one got most of them right."
                : "The standard speech model makes many Hindi spelling mistakes. The large one makes far fewer.",
            needsModel: true
        )
    }
    guard spoken.isExperimental || (toEnglish && spoken == .ta) else { return nil }
    if spoken == .kn && toEnglish && !hasLargeSpeech {
        return LanguageGuidance(note: "Kannada to English needs two optional models: the large speech model and the local translation model. Until you add them the English is usually wrong, so results open in Review.", needsModel: true)
    }
    if spoken == .kn && !hasLargeSpeech {
        return LanguageGuidance(note: "The standard speech model gets Kannada wrong. The large one writes it well. Until you add it, results open in Review and are never pasted for you.", needsModel: true)
    }
    if spoken == .ta && !hasLargeSpeech {
        return LanguageGuidance(note: "English made directly from Tamil speech can be wrong, so it opens in Review. The large speech model makes fewer mistakes.", needsModel: true)
    }
    if !hasLargeSpeech {
        let quality = spoken == .bn || spoken == .te ? "the standard speech model is often wrong" : "we have not tested it"
        return LanguageGuidance(note: "\(name) is experimental, and \(quality). The large speech model can do better. Results always open in Review and are never pasted for you.", needsModel: true)
    }
    if toEnglish && [.ta, .te, .bn].contains(spoken) {
        return LanguageGuidance(note: "English made from \(name) speech is often wrong, even with the large speech model. It always opens in Review, so read it before you use it.")
    }
    if toEnglish && !hasTranslator {
        return LanguageGuidance(note: "English made directly from \(name) speech can be wrong. With the local translation model, Afterquill writes your \(name) down first and then translates it. Translations open in Review.", needsModel: true)
    }
    if toEnglish {
        return LanguageGuidance(note: "Afterquill writes your \(name) down first, then translates it on this Mac. Numbers and small words can still come out wrong, so the English opens in Review.")
    }
    if spoken == .kn {
        return LanguageGuidance(note: "Kannada uses the large speech model. Expect a few small spelling mistakes.")
    }
    return LanguageGuidance(note: "\(name) is experimental, even with the large speech model. Results always open in Review and are never pasted for you.")
}

enum ScriptPreference: String, Codable, CaseIterable, Identifiable, Sendable {
    case native
    case romanized

    var id: String { rawValue }

    func label(for language: SpokenLanguage) -> String {
        switch (language, self) {
        case (.hi, .native): return "Devanagari"
        case (.hi, .romanized): return "Hinglish (Latin)"
        case (.kn, .native): return "Kannada script"
        case (.kn, .romanized): return "Kanglish (Latin)"
        default: return rawValue.capitalized
        }
    }
}

enum OutputMode: String, Codable, Equatable, Sendable {
    case plain
    case translateToEnglish
    case hinglish

    var displayName: String {
        switch self {
        case .plain: return "Plain"
        case .translateToEnglish: return "Translate to English"
        case .hinglish: return "Hinglish"
        }
    }
}

enum SpeechTask: String, Codable, Equatable, Sendable {
    case transcribe
    case translateToEnglish
}

enum ThemePreference: String, Codable, CaseIterable, Identifiable, Sendable {
    case dark
    case light
    case system

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .dark: return "Dark"
        case .light: return "Light"
        case .system: return "System"
        }
    }

    var description: String {
        switch self {
        case .dark: return "Smoked native macOS glass"
        case .light: return "Frosted native macOS glass"
        case .system: return "Follows macOS appearance live"
        }
    }
}

enum AccentPreference: String, Codable, CaseIterable, Identifiable, Sendable {
    case graphite
    case petrol
    case purple

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .graphite: return "Graphite"
        case .petrol: return "Petrol"
        case .purple: return "Purple"
        }
    }
}

enum HistoryRetention: String, Codable, CaseIterable, Identifiable, Sendable {
    case sevenDays
    case keepAll

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .sevenDays: return "7 days"
        case .keepAll: return "Keep all"
        }
    }
}

struct GlobalPreferences: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var spokenLanguage: SpokenLanguage
    var hiScript: ScriptPreference
    var knScript: ScriptPreference
    var outputMode: OutputMode? = nil

    static let `default` = GlobalPreferences(
        schemaVersion: 1,
        spokenLanguage: .auto,
        hiScript: .native,
        knScript: .native,
        outputMode: nil
    )
}

struct ResolvedPreferences: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var spokenLanguage: SpokenLanguage
    var hiScript: ScriptPreference
    var knScript: ScriptPreference
    var resolvedFromApp: String?
    var spokenLanguageOverridden: Bool
    var hiScriptOverridden: Bool
    var knScriptOverridden: Bool
    var outputMode: OutputMode? = nil
    var outputModeOverridden: Bool? = nil
    var removeHesitations = false
    var hesitationWords: [String] = []
}

// Older session snapshots predate hesitation cleanup. Keep their original delivery behavior.
extension ResolvedPreferences {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        spokenLanguage = try values.decode(SpokenLanguage.self, forKey: .spokenLanguage)
        hiScript = try values.decode(ScriptPreference.self, forKey: .hiScript)
        knScript = try values.decode(ScriptPreference.self, forKey: .knScript)
        resolvedFromApp = try values.decodeIfPresent(String.self, forKey: .resolvedFromApp)
        spokenLanguageOverridden = try values.decode(Bool.self, forKey: .spokenLanguageOverridden)
        hiScriptOverridden = try values.decode(Bool.self, forKey: .hiScriptOverridden)
        knScriptOverridden = try values.decode(Bool.self, forKey: .knScriptOverridden)
        outputMode = try values.decodeIfPresent(OutputMode.self, forKey: .outputMode)
        outputModeOverridden = try values.decodeIfPresent(Bool.self, forKey: .outputModeOverridden)
        removeHesitations = try values.decodeIfPresent(Bool.self, forKey: .removeHesitations) ?? false
        hesitationWords = try values.decodeIfPresent([String].self, forKey: .hesitationWords) ?? []
    }
}

struct AppOverride: Codable, Equatable, Identifiable, Sendable {
    var id: String { appId }
    var appId: String
    var appName: String?
    var spokenLanguage: SpokenLanguage?
    var hiScript: ScriptPreference?
    var knScript: ScriptPreference?
    var outputMode: OutputMode? = nil
}

enum PromptButtonPreference {
    static let enabledKey = "afterquill.promptButton"
    static let defaultEnabled = false

    static func isEnabled(storedValue: Any?) -> Bool {
        (storedValue as? Bool) ?? defaultEnabled
    }

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        isEnabled(storedValue: defaults.object(forKey: enabledKey))
    }
}

enum AppSettingsSource: String, Codable, Equatable, Sendable {
    case freshProfile
    case legacyMissingSaveHistory
    case existingExplicit
}

struct AppSettingsMigration: Codable, Equatable, Sendable {
    var source: AppSettingsSource
    var saveHistoryNeedsChoice: Bool
    var legacyKeepAllRetention: Bool
    var missingCopyDictationToClipboard: Bool
}

enum AppSettingsPersistenceGuard {
    static func isReadFailure(_ migration: AppSettingsMigration?) -> Bool {
        migration == nil
    }

    static func canSave(settingsReadFailed: Bool) -> Bool {
        !settingsReadFailed
    }

    static func sanitizeAfterReadFailure(_ settings: AppSettings) -> AppSettings {
        var copy = settings
        copy.saveHistory = false
        copy.historyRetention = nil
        return copy
    }

    static func applyingSaveHistory(_ enabled: Bool, to settings: AppSettings) -> AppSettings {
        var next = settings
        next.saveHistory = enabled
        if enabled && next.historyRetention == nil {
            next.historyRetention = .sevenDays
        }
        return next
    }

    static func applyingCopyDictationToClipboard(_ enabled: Bool, to settings: AppSettings) -> AppSettings {
        var next = settings
        next.copyDictationToClipboard = enabled
        return next
    }

    static func migrationAfterSave(
        current: AppSettingsMigration?,
        previous: AppSettings,
        saved: AppSettings,
        historyChoiceExplicitlyResolved: Bool
    ) -> AppSettingsMigration? {
        guard var migration = current else { return nil }
        if historyChoiceExplicitlyResolved || saved.saveHistory != previous.saveHistory {
            migration.source = .existingExplicit
            migration.saveHistoryNeedsChoice = false
            migration.legacyKeepAllRetention = saved.saveHistory && saved.historyRetention == nil
        }
        migration.missingCopyDictationToClipboard = false
        return migration
    }
}

struct AppSettings: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var theme: ThemePreference
    var onboardingComplete: Bool
    var rewriteEnabled: Bool
    var saveHistory: Bool
    var shortcut: String
    var accent: AccentPreference = .graphite
    var historyRetention: HistoryRetention? = nil
    /// Automatically copy delivered dictation text to the clipboard. Off by default and on
    /// upgrades missing this key; manual Copy remains independent.
    var copyDictationToClipboard: Bool = false
    static let defaultWarmHelperIdleSecs = 0

    var warmSpeechHelper: Bool = true
    /// Idle seconds before unloading the warm speech helper (`nil` and `0` both disable idle expiry).
    var warmHelperIdleSecs: Int? = nil
    var latencyDiagnostics: Bool = false
    /// Dictate with an installed Parakeet model instead of Whisper. It writes only English.
    var useParakeet: Bool = false
    /// Prefer installed TinyASR packs for the languages they list. `useParakeet` wins over it.
    var useTinyAsr: Bool = false
    /// On System default, record from another real microphone when the default is Bluetooth.
    /// A Bluetooth microphone that the user pinned, or that is the only one, is still used.
    var avoidBluetoothMicrophone: Bool = true
    var removeParakeetHesitations = true
    var removeHesitations = false
    var hesitationWords: [String] = []

    static let `default` = AppSettings(
        schemaVersion: 1,
        theme: .dark,
        onboardingComplete: false,
        rewriteEnabled: false,
        saveHistory: false,
        shortcut: "Option",
        accent: .graphite,
        historyRetention: .sevenDays,
        copyDictationToClipboard: false,
        warmSpeechHelper: true,
        warmHelperIdleSecs: nil,
        latencyDiagnostics: false
    )

    var effectiveWarmHelperIdleSecs: Int {
        warmHelperIdleSecs ?? Self.defaultWarmHelperIdleSecs
    }

    /// Existing opted-in records without an explicit choice keep all existing entries so an
    /// upgrade never silently purges them. New opt-ins explicitly store `.sevenDays`.
    var effectiveHistoryRetention: HistoryRetention {
        if let historyRetention { return historyRetention }
        return saveHistory ? .keepAll : .sevenDays
    }

    init(
        schemaVersion: Int,
        theme: ThemePreference,
        onboardingComplete: Bool,
        rewriteEnabled: Bool,
        saveHistory: Bool,
        shortcut: String,
        accent: AccentPreference = .graphite,
        historyRetention: HistoryRetention? = nil,
        copyDictationToClipboard: Bool = false,
        warmSpeechHelper: Bool = true,
        warmHelperIdleSecs: Int? = nil,
        latencyDiagnostics: Bool = false,
        useParakeet: Bool = false,
        useTinyAsr: Bool = false,
        avoidBluetoothMicrophone: Bool = true,
        removeHesitations: Bool = false,
        hesitationWords: [String] = []
    ) {
        self.schemaVersion = schemaVersion
        self.theme = theme
        self.onboardingComplete = onboardingComplete
        self.rewriteEnabled = rewriteEnabled
        self.saveHistory = saveHistory
        self.shortcut = shortcut
        self.accent = accent
        self.historyRetention = historyRetention
        self.copyDictationToClipboard = copyDictationToClipboard
        self.warmSpeechHelper = warmSpeechHelper
        self.warmHelperIdleSecs = warmHelperIdleSecs
        self.latencyDiagnostics = latencyDiagnostics
        self.useParakeet = useParakeet
        self.useTinyAsr = useTinyAsr
        self.avoidBluetoothMicrophone = avoidBluetoothMicrophone
        self.removeHesitations = removeHesitations
        self.hesitationWords = hesitationWords
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, theme, onboardingComplete, rewriteEnabled, saveHistory, shortcut, accent, historyRetention
        case copyDictationToClipboard, warmSpeechHelper, warmHelperIdleSecs, latencyDiagnostics, useParakeet, useTinyAsr
        case avoidBluetoothMicrophone, removeHesitations, removeParakeetHesitations, hesitationWords
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        theme = try container.decodeIfPresent(ThemePreference.self, forKey: .theme) ?? .dark
        onboardingComplete = try container.decodeIfPresent(Bool.self, forKey: .onboardingComplete) ?? false
        rewriteEnabled = try container.decodeIfPresent(Bool.self, forKey: .rewriteEnabled) ?? false
        // Missing preferences keep history off. Explicit null throws, matching Rust serde.
        if container.contains(.saveHistory) {
            saveHistory = try container.decode(Bool.self, forKey: .saveHistory)
        } else {
            saveHistory = false
        }
        shortcut = try container.decodeIfPresent(String.self, forKey: .shortcut) ?? "Option"
        accent = try container.decodeIfPresent(AccentPreference.self, forKey: .accent) ?? .graphite
        historyRetention = try container.decodeIfPresent(HistoryRetention.self, forKey: .historyRetention)
        if container.contains(.copyDictationToClipboard) {
            copyDictationToClipboard = try container.decode(Bool.self, forKey: .copyDictationToClipboard)
        } else {
            copyDictationToClipboard = false
        }
        warmSpeechHelper = try container.decodeIfPresent(Bool.self, forKey: .warmSpeechHelper) ?? true
        warmHelperIdleSecs = try container.decodeIfPresent(Int.self, forKey: .warmHelperIdleSecs)
        latencyDiagnostics = try container.decodeIfPresent(Bool.self, forKey: .latencyDiagnostics) ?? false
        useParakeet = try container.decodeIfPresent(Bool.self, forKey: .useParakeet) ?? false
        useTinyAsr = try container.decodeIfPresent(Bool.self, forKey: .useTinyAsr) ?? false
        removeParakeetHesitations = try container.decodeIfPresent(Bool.self, forKey: .removeParakeetHesitations) ?? true
        removeHesitations = try container.decodeIfPresent(Bool.self, forKey: .removeHesitations) ?? false
        hesitationWords = try container.decodeIfPresent([String].self, forKey: .hesitationWords) ?? []
        avoidBluetoothMicrophone = try container.decodeIfPresent(Bool.self, forKey: .avoidBluetoothMicrophone) ?? true
    }
}

enum HesitationWords {
    static let suggestions = ["ooh", "oh", "ah", "er", "hmm"]
    static let limit = 50

    static func addition(_ input: String, to words: [String]) -> String? {
        let word = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard words.count < limit, (2...32).contains(word.utf8.count),
              word.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        let normalized = word.lowercased()
        guard !["uh", "um", "erm"].contains(normalized), !words.contains(normalized) else { return nil }
        return normalized
    }
}

struct GlossaryEntry: Codable, Equatable, Identifiable, Sendable {
    var id: String { term }
    var term: String
    var note: String?
}

struct Glossary: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var entries: [GlossaryEntry]

    static let empty = Glossary(schemaVersion: 1, entries: [])
}

struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var createdAtUnix: UInt64
    var appName: String?
    var text: String
}

struct HistoryStateResponse: Codable, Equatable, Sendable {
    var revision: UInt64
    var epoch: UInt64
    var entries: [HistoryEntry]
}

struct WorkerStatus: Codable, Equatable, Sendable {
    var whisperCliPath: String?
    var llamaCliPath: String?
    var speechHelperAvailable: Bool? = nil
    var whisperAvailable: Bool
    var llamaAvailable: Bool
}

struct ModelCompatibility: Codable, Equatable, Sendable {
    var compatible: Bool
    var reason: String?
}

struct ModelFileInfo: Codable, Equatable, Sendable {
    var installName: String
    var sizeBytes: UInt64
    var sha256: String?
    var url: String?
}

struct LicenseInfo: Codable, Equatable, Sendable {
    var name: String
    var url: String?
    var notice: String?
}

struct ModelEntry: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var kind: String
    var displayName: String
    var modelVersion: String
    var runtime: String
    var license: LicenseInfo
    var downloadSizeBytes: UInt64
    var description: String?
    var statusNote: String?
    var isDefault: Bool?
    var contextTokens: Int?
    var files: [ModelFileInfo]?
    /// Language codes that the model can write.
    var languages: [String]?

    var licenseName: String { license.name }
}

struct LanguagePackInfo: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var bcp47: String
    var displayName: String?
    var status: String?
    var defaultOutputScript: String?
    var optionalScript: String?
}

struct CatalogPayload: Codable, Equatable, Sendable {
    var keyId: String
    var sequence: UInt64
    var models: [ModelEntry]
    var languagePacks: [LanguagePackInfo]
    var compatibility: [String: ModelCompatibility]
}

struct InstalledModelFile: Codable, Equatable, Sendable {
    var installName: String
    var blobSha256: String
    var sizeBytes: UInt64
}

struct InstalledModel: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var kind: String
    var displayName: String
    var modelVersion: String
    var runtime: String
    var promptTemplate: String?
    var installedAtUnix: UInt64
    var verifiedAtUnix: UInt64?
    var files: [InstalledModelFile]
    var licenseName: String
    var contextTokens: Int?
    var downloadSizeBytes: UInt64
    var sourceUrl: String?

    var isParakeet: Bool { kind == "speech" && runtime == parakeetRuntime }
    var isTinyASR: Bool { kind == "speech" && runtime == tinyASRRuntime }
    var isWhisper: Bool { kind == "speech" && !isParakeet && !isTinyASR }
}

/// The Whisper model for most languages. Same order as the backend: the default model, then an
/// import. The large model is an addition for some languages, so it comes last.
func whisperModel(in models: [InstalledModel]) -> InstalledModel? {
    let speech = models.filter(\.isWhisper)
    return speech.first { $0.id == defaultSpeechModelId }
        ?? speech.first { $0.id != largeSpeechModelId }
        ?? speech.first
}

/// The Parakeet model to dictate with: when the user chose it, or when there is no Whisper model.
/// All dictation is in English then. Keep in step with parakeet_in_use in models.rs.
func parakeetInUse(models: [InstalledModel], settings: AppSettings) -> InstalledModel? {
    if tinyASRSelected(models: models, settings: settings) { return nil }
    guard settings.useParakeet || whisperModel(in: models) == nil else { return nil }
    return models.first { $0.isParakeet }
}

/// Whether the user chose TinyASR and has a pack. Other languages, Auto and translation still use Whisper.
func tinyASRSelected(models: [InstalledModel], settings: AppSettings) -> Bool {
    settings.useTinyAsr && !settings.useParakeet && models.contains { $0.isTinyASR }
}

/// The installed pack for a language. The signed catalog, not the pack name, says what it writes.
/// Keep in step with tiny_asr_model in models.rs.
func tinyASRModel(for language: SpokenLanguage, models: [InstalledModel], catalog: [ModelEntry]) -> InstalledModel? {
    guard let entry = catalog.first(where: {
        $0.runtime == tinyASRRuntime && $0.languages?.contains(language.rawValue) == true
    }) else { return nil }
    return models.first {
        $0.isTinyASR && $0.id == entry.id
            && $0.files.map { Optional($0.blobSha256) } == (entry.files ?? []).map(\.sha256)
    }
}

/// The TinyASR pack that dictation uses, or `nil` when another engine must do it.
func tinyASRInUse(
    models: [InstalledModel],
    catalog: [ModelEntry],
    settings: AppSettings,
    language: SpokenLanguage,
    task: SpeechTask
) -> InstalledModel? {
    guard task == .transcribe, tinyASRSelected(models: models, settings: settings) else { return nil }
    return tinyASRModel(for: language, models: models, catalog: catalog)
}

/// Parakeet can cover English without locking the language picker in TinyASR mode.
func englishParakeet(models: [InstalledModel], settings: AppSettings, language: SpokenLanguage, task: SpeechTask) -> InstalledModel? {
    if language == .en && task == .transcribe && tinyASRSelected(models: models, settings: settings) {
        return models.first { $0.isParakeet }
    }
    return parakeetInUse(models: models, settings: settings)
}

func tinyPackHint(_ language: SpokenLanguage, mode: OutputMode, catalog: [ModelEntry]) -> String? {
    guard mode != .translateToEnglish, catalog.contains(where: {
        $0.runtime == tinyASRRuntime && $0.languages?.contains(language.rawValue) == true
    }) else { return nil }
    return "Download or update the TinyASR pack for \(language.displayName) in Local models."
}

enum SpeechEngine: Equatable, Sendable {
    case tinyASR
    case parakeet
    case whisper
}

struct SpeechModelStatus: Equatable, Sendable {
    var engine: SpeechEngine?
    var parakeet: InstalledModel?
    var small: InstalledModel?
    var large: InstalledModel?
    var importedWhisper: InstalledModel?
    var activeWhisperId: String?
    /// The pack in use, when `engine` is `.tinyASR`.
    var tinyASR: InstalledModel?
    /// The language or output that TinyASR writes now.
    var tinyASRLanguage: String?
    /// The user chose TinyASR, also when it cannot write the current language or output.
    var tinyASRSelected = false
    var missingPackHint: String? = nil

    var hasWhisper: Bool { small != nil || large != nil || importedWhisper != nil }

    var summary: String {
        if tinyASRSelected, let hint = missingPackHint {
            return (engine == .whisper ? "Dictating with **Whisper**. " : "") + hint
        }
        if tinyASRSelected && engine == .parakeet {
            return "Dictating with **Parakeet** for English. TinyASR stays on for installed languages."
        }
        if tinyASRSelected && engine == .whisper {
            return "Dictating with **Whisper**. TinyASR does not support this language or output."
        }
        switch engine {
        case nil:
            return tinyASRSelected
                ? "TinyASR does not support this language or output. Choose another language or download Whisper."
                : "Download a speech model to start dictating."
        case .tinyASR:
            return "Dictating with **TinyASR**" + (tinyASRLanguage.map { ", in \($0)." } ?? ".")
        case .parakeet:
            return "Dictating with **Parakeet**, in English only."
        case .whisper:
            if small != nil && large != nil {
                return "Dictating with **Whisper**. It picks Small or Large to suit your language."
            }
            if small != nil {
                return "Dictating with **Whisper Small**, in most languages."
            }
            if large != nil && importedWhisper == nil {
                return "Dictating with **Whisper Large**, in every language."
            }
            if let imported = importedWhisper {
                if large != nil {
                    return "Dictating with **Whisper**. It picks \(imported.displayName) or Large to suit your language."
                }
                return "Dictating with **\(imported.displayName)**."
            }
            return "Download a speech model to start dictating."
        }
    }
}

/// Mirror `dictation_model` and `select_speech_model` in models.rs so the UI shows the model that answers first.
func speechModelStatus(
    models: [InstalledModel],
    catalog: [ModelEntry] = [],
    settings: AppSettings,
    preferences: GlobalPreferences
) -> SpeechModelStatus {
    let speech = models.filter { $0.kind == "speech" }
    let parakeet = speech.first { $0.isParakeet }
    let small = speech.first { $0.id == defaultSpeechModelId && $0.isWhisper }
    let large = speech.first { $0.id == largeSpeechModelId && $0.isWhisper }
    let importedWhisper = speech.first {
        $0.isWhisper && $0.id != defaultSpeechModelId && $0.id != largeSpeechModelId
    }

    let mode = effectiveOutputMode(for: preferences)
    let task: SpeechTask = mode == .translateToEnglish ? .translateToEnglish : .transcribe
    let tinyASR = tinyASRInUse(
        models: models, catalog: catalog, settings: settings, language: preferences.spokenLanguage, task: task
    )

    let engine: SpeechEngine?
    let activeWhisperId: String?
    if tinyASR != nil {
        engine = .tinyASR
        activeWhisperId = nil
    } else if englishParakeet(models: models, settings: settings, language: preferences.spokenLanguage, task: task) != nil {
        engine = .parakeet
        activeWhisperId = nil
    } else if let activeWhisper = whisperModel(in: models) {
        engine = .whisper
        let supportsTranslation = activeWhisper.id == defaultSpeechModelId || activeWhisper.id == largeSpeechModelId
        let cannotTranslate = task == .translateToEnglish && !supportsTranslation
        if let large, preferences.spokenLanguage.prefersLargeSpeechModel || cannotTranslate {
            activeWhisperId = large.id
        } else {
            activeWhisperId = activeWhisper.id
        }
    } else {
        engine = nil
        activeWhisperId = nil
    }

    return SpeechModelStatus(
        engine: engine,
        parakeet: parakeet,
        small: small,
        large: large,
        importedWhisper: importedWhisper,
        activeWhisperId: activeWhisperId,
        tinyASR: tinyASR,
        tinyASRLanguage: tinyASR == nil ? nil : (mode == .hinglish ? mode.displayName : preferences.spokenLanguage.displayName),
        tinyASRSelected: tinyASRSelected(models: models, settings: settings),
        missingPackHint: tinyASR == nil ? tinyPackHint(preferences.spokenLanguage, mode: mode, catalog: catalog) : nil
    )
}

/// Keeps dictation on the engine it was using before a download or import, unless the user asked to switch.
/// Returns the new `useParakeet` value to save, or `nil` when `settings.useParakeet` can stay as is.
func useParakeetAfterInstall(
    before: [InstalledModel],
    after: [InstalledModel],
    settings: AppSettings,
    thenUseParakeet: Bool = false
) -> Bool? {
    if thenUseParakeet {
        guard after.contains(where: { $0.isParakeet }), !settings.useParakeet else { return nil }
        return true
    }
    let parakeetBefore = parakeetInUse(models: before, settings: settings) != nil
    let parakeetAfter = parakeetInUse(models: after, settings: settings) != nil
    if parakeetBefore && !parakeetAfter {
        return true
    }
    let whisperBefore = !parakeetBefore && whisperModel(in: before) != nil
    if whisperBefore && parakeetAfter {
        return false
    }
    return nil
}

/// The settings to save after a download or import. Only a request may change the engine in use,
/// so a new pack does not bring back an old choice of TinyASR.
func speechSettingsAfterInstall(
    before: [InstalledModel],
    after: [InstalledModel],
    settings: AppSettings,
    thenUseParakeet: Bool = false
) -> AppSettings {
    var next = settings
    if let useParakeet = useParakeetAfterInstall(
        before: before, after: after, settings: settings, thenUseParakeet: thenUseParakeet
    ) {
        next.useParakeet = useParakeet
    }
    let replacesOtherEngine = before.contains { $0.kind == "speech" }
        && !tinyASRSelected(models: before, settings: settings)
        && tinyASRSelected(models: after, settings: next)
    if next.useParakeet || replacesOtherEngine { next.useTinyAsr = false }
    return next
}

struct BootstrapPayload: Codable, Sendable {
    var version: String
    var dataDir: String
    var tmpDir: String
    var preferences: GlobalPreferences
    var overrides: [String: AppOverride]
    var appSettings: AppSettings
    var appSettingsMigration: AppSettingsMigration? = nil
    var glossary: Glossary
    var history: [HistoryEntry]
    var catalog: CatalogPayload
    var installedModels: [InstalledModel]
    var workerStatus: WorkerStatus
}

struct RenderWarning: Codable, Equatable, Sendable {
    var code: String
    var message: String
}

struct RenderErrorInfo: Codable, Equatable, Sendable {
    var code: String
    var message: String
}

struct RenderResult: Codable, Equatable, Sendable {
    var status: String
    var original: String
    var rendered: String
    var warnings: [RenderWarning]
    var errors: [RenderErrorInfo]
    var automaticInsertAllowed: Bool?
    var fallbackAvailable: Bool?

    var originalText: String { original }
    var renderedText: String { rendered }
    var detectedLanguage: String? { nil }
}

struct TranscriptionTimings: Codable, Equatable, Sendable {
    var worker: String
    var coldStart: Bool
    var queueMs: UInt64?
    var launchMs: UInt64?
    var modelLoadMs: UInt64?
    var inferenceMs: UInt64?
    var encodeMs: UInt64?
    var decodeMs: UInt64?
    var workerMs: UInt64?
    var fallbackFromHelper: Bool?
}

struct TranscriptionResponse: Codable, Sendable {
    var text: String
    var detectedLanguage: String?
    var elapsedMs: UInt64
    var modelId: String
    /// What `text` really is. A translation that failed comes back as a transcription.
    var task: SpeechTask? = nil
    var timings: TranscriptionTimings? = nil
    /// The transcript behind a translation made by the local translation model.
    var sourceText: String? = nil
    var translationError: String? = nil
    /// Why the user must read `text` first, for example because some words are missing.
    var reviewReason: String? = nil
}

struct HelperPrepareResponse: Codable, Sendable {
    var prepared: Bool
    var worker: String
    var warm: Bool?
    var queueMs: UInt64?
    var launchMs: UInt64?
    var modelLoadMs: UInt64?
    var reason: String?
}

struct HunkFlag: Codable, Equatable, Sendable {
    var kind: String
    var category: String?
    var detail: String
}

struct DiffHunk: Codable, Equatable, Identifiable, Sendable {
    var id: Int
    var renderedStart: Int
    var renderedEnd: Int
    var rewriteStart: Int
    var rewriteEnd: Int
    var renderedText: String
    var rewriteText: String
    var flags: [HunkFlag]?
    var sensitive: Bool?

    var original: String { renderedText }
    var proposed: String { rewriteText }
}

struct ProtectedChange: Codable, Equatable, Sendable {
    var category: String
    var kind: String
    var renderedValue: String?
    var rewriteValue: String?
}

struct ScriptViolation: Codable, Equatable, Sendable {
    var script: String?
    var message: String?
}

struct RewriteReview: Codable, Equatable, Sendable {
    var rendered: String
    var rewrite: String
    var hunks: [DiffHunk]
    var protectedChanges: [ProtectedChange]?
    var scriptViolations: [ScriptViolation]?
    var requiresExplicitCommit: Bool?

    var renderedText: String { rendered }
    var rewriteText: String { rewrite }
}

struct DownloadProgressEvent: Codable, Equatable, Sendable {
    var jobId: String?
    var modelId: String
    var fileName: String?
    var fileIndex: Int?
    var fileCount: Int?
    var bytesDone: UInt64?
    var bytesTotal: UInt64?
    var overallDone: UInt64?
    var overallTotal: UInt64?
    var state: String
    var message: String?

    var bytesDownloaded: UInt64? { overallDone ?? bytesDone }
    var totalBytes: UInt64? { overallTotal ?? bytesTotal }
}

enum SessionStage: String, Equatable, Sendable {
    case idle
    case recording
    case transcribing
    case rendering
    case inserting
    case review
    case ready
    case error
    case cancelled
}

enum DeliveryOutcome: String, Equatable, Sendable {
    case inserted
    case pasted
    case copied
    case unconfirmed
    case manualOnly
}

struct DeliveryReceipt: Equatable, Sendable {
    var outcome: DeliveryOutcome
    var pasted: Bool
    var copiedToClipboard: Bool
    var manualPasteRequired: Bool
    var targetAppName: String?
    var headline: String
    var detail: String
    /// String-backed mirrors of A6's `InsertionStatus`, `InsertionMethod`, and
    /// `ClipboardWriteStatus` so `Models.swift` stays standalone for existing portable test
    /// targets before `run-tests.sh` adds `DirectDelivery.swift`.
    var insertionStatusRaw: String = "notAttempted"
    var insertionMethodRaw: String = "none"
    var clipboardStatusRaw: String = "notRequested"
    var draftMayBePartial: Bool = false
    var recoverableDraftAvailable: Bool = true

    /// True only when insertion into the target field was confirmed by readback.
    var insertionSucceeded: Bool {
        insertionStatusRaw == "confirmed" || pasted || outcome == .inserted || outcome == .pasted
    }

    var clipboardWriteFailed: Bool {
        clipboardStatusRaw == "failed"
    }

    var clipboardPreservedExternalCopy: Bool {
        clipboardStatusRaw == "overwrittenByUser"
    }
}

struct ActiveSession: Equatable, Sendable {
    var id: String
    var stage: SessionStage
    var triggerMode: String
    var sourceAppId: String?
    var sourceAppName: String?
    var preferences: ResolvedPreferences
    var rawTranscript: String
    var detectedLanguage: String?
    var elapsedMs: UInt64?
    var renderResult: RenderResult?
    var rewriteReview: RewriteReview?
    var acceptedHunkIds: Set<Int>
    var rewriteRunning: Bool
    var rewriteError: String?
    var receipt: DeliveryReceipt?
    /// Exact text approved for delivery or explicit copy (may differ from `renderResult.renderedText`
    /// after Review edits or accepted rewrites). Retained so manual Copy works even on failed or
    /// unconfirmed deliveries when History is off.
    var finalText: String? = nil
    var errorMessage: String?
    var task: SpeechTask? = nil
    /// Speech model that wrote the transcript.
    var modelId: String? = nil

    /// Keep the original available for inspection without treating it as a fallback draft.
    mutating func finishIfOnlyHesitations() -> Bool {
        guard triggerMode != "typed", preferences.removeHesitations,
              preferences.spokenLanguage == .en, (preferences.outputMode ?? .plain) == .plain,
              (task ?? .transcribe) == .transcribe,
              let result = renderResult, result.status != "failed", result.errors.isEmpty,
              !result.warnings.contains(where: { $0.code == "incompleteTranscript" || $0.code == "translationFailed" }),
              result.renderedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        stage = .idle
        receipt = nil
        finalText = nil
        errorMessage = nil
        rewriteReview = nil
        rewriteRunning = false
        rewriteError = nil
        acceptedHunkIds = []
        return true
    }
}

// MARK: - Output mode resolution

extension SpokenLanguage {
    var availableOutputModes: [OutputMode] {
        var modes: [OutputMode] = [.plain]
        if supportsTranslationToEnglish { modes.append(.translateToEnglish) }
        if self == .hi || self == .auto { modes.append(.hinglish) }
        return modes
    }
}

extension GlobalPreferences {
    /// Apply a language change and repair older saved combinations in one write.
    func selectingLanguage(_ language: SpokenLanguage) -> Self {
        var next = self
        next.spokenLanguage = language
        let mode = effectiveOutputMode(for: next)
        guard !language.availableOutputModes.contains(mode) else { return next }
        return applyingOutputModeToggle(next, toggle: mode == .hinglish ? .hinglish : .translate, isOn: false)
    }

    /// TinyASR only writes down speech, so translation goes off. Hinglish stays on for Hindi.
    func selectingTinyASR(_ language: SpokenLanguage) -> Self {
        applyingOutputModeToggle(selectingLanguage(language), toggle: .translate, isOn: false)
    }
}


/// Explicit outputMode wins; legacy records with Romanized Hindi map to Hinglish, else Plain.
func effectiveOutputMode(for prefs: ResolvedPreferences) -> OutputMode {
    if let explicit = prefs.outputMode { return explicit }
    return prefs.hiScript == .romanized ? .hinglish : .plain
}

func effectiveOutputMode(for prefs: GlobalPreferences) -> OutputMode {
    if let explicit = prefs.outputMode { return explicit }
    return prefs.hiScript == .romanized ? .hinglish : .plain
}

/// Preview an app override's effective output mode against the current global preferences.
func effectiveOutputMode(global: GlobalPreferences, override: AppOverride?) -> OutputMode {
    if let explicit = override?.outputMode { return explicit }
    if let globalMode = global.outputMode { return globalMode }
    let hi = override?.hiScript ?? global.hiScript
    return hi == .romanized ? .hinglish : .plain
}

func speechTask(for prefs: ResolvedPreferences) -> SpeechTask {
    effectiveOutputMode(for: prefs) == .translateToEnglish ? .translateToEnglish : .transcribe
}

enum OutputModeToggle {
    case translate
    case hinglish
}

/// Mutually exclusive Translate / Hinglish toggle transition. Turning one on turns the other
/// off in the same save; turning the active toggle off resets to Plain; an off event for an
/// already inactive toggle is a strict no-op. Spoken language is always preserved.
func applyingOutputModeToggle(_ prefs: GlobalPreferences, toggle: OutputModeToggle, isOn: Bool) -> GlobalPreferences {
    var next = prefs
    let current = effectiveOutputMode(for: prefs)
    if isOn {
        switch toggle {
        case .translate:
            guard current != .translateToEnglish else { return next }
            next.outputMode = .translateToEnglish
        case .hinglish:
            guard current != .hinglish else { return next }
            next.outputMode = .hinglish
        }
    } else {
        switch toggle {
        case .translate:
            guard current == .translateToEnglish else { return next }
        case .hinglish:
            guard current == .hinglish else { return next }
        }
        next.outputMode = .plain
    }
    switch effectiveOutputMode(for: next) {
    case .translateToEnglish, .plain:
        next.hiScript = .native
        next.knScript = .native
    case .hinglish:
        next.hiScript = .romanized
        next.knScript = .native
    }
    return next
}

func outputStatusSummary(spoken: SpokenLanguage, mode: OutputMode) -> String {
    "\(spoken.displayName) · \(mode.displayName)"
}

func overrideOutputModeSummary(global: GlobalPreferences, override: AppOverride) -> String {
    let active = effectiveOutputMode(global: global, override: override)
    if override.outputMode != nil {
        return active.displayName
    }
    return "Inherit (\(active.displayName))"
}

struct PermissionStatus: Equatable, Sendable {
    var microphone: PermissionState
    var accessibility: Bool
    var inputMonitoring: Bool

    enum PermissionState: String, Equatable, Sendable {
        case granted
        case denied
        case notDetermined
    }
}

struct ToastMessage: Equatable, Identifiable {
    var id = UUID()
    var headline: String
    var detail: String?
    var tone: Tone

    enum Tone { case info, ok, warn, error }
}

func formatBytes(_ bytes: UInt64) -> String {
    let formatter = ByteCountFormatter()
    formatter.allowedUnits = [.useMB, .useGB, .useKB]
    formatter.countStyle = .file
    return formatter.string(fromByteCount: Int64(bytes))
}

enum StudioTheme: String, CaseIterable, Codable, Sendable {
    case seaGlass, graphite, iris, ember, tide

    static let storageKey = "afterquill.studioTheme"
    static let overrideStorageKey = "afterquill.useAccentOverride"
    static let legacyDefaultTheme: Self = .seaGlass
    static let defaultTheme: Self = .iris

    static func resolve(_ raw: String) -> Self { Self(rawValue: raw) ?? defaultTheme }

    static func resolvedAccentOverride(
        storedTheme: String,
        useOverride: Bool,
        accent: AccentPreference
    ) -> AccentPreference? {
        if useOverride { return accent }
        if storedTheme.isEmpty && accent != .graphite { return accent }
        return nil
    }
}

/// One-time migration moving untouched or explicitly persisted legacy defaults (`seaGlass` / `mint`)
/// to `iris` / `lagoon`. Once `markerKey` is set, subsequent launches never rewrite theme or finish
/// choices so users remain free to re-select Sea Glass and/or Mint.
enum AppearanceDefaultsMigration {
    static let markerKey = "afterquill.appearanceDefaultsMigrationV1"
    static let logoFinishKey = "afterquill.logoFinish" // Matches LogoFinish.key
    static let legacyDefaultLogoFinish = "mint"
    static let defaultLogoFinish = "lagoon"

    struct Plan: Equatable, Sendable {
        var newThemeRaw: String?
        var newLogoFinishRaw: String?
        var enableAccentOverride: Bool
    }

    static func plan(
        storedTheme: String?,
        storedLogoFinish: String?,
        storedUseAccentOverride: Bool?,
        legacyAccent: AccentPreference,
        settingsReadFailed: Bool
    ) -> Plan {
        let trimmedTheme = storedTheme?.trimmingCharacters(in: .whitespacesAndNewlines)
        let themeAbsent = trimmedTheme?.isEmpty ?? true
        let isLegacyDefaultTheme = trimmedTheme == StudioTheme.legacyDefaultTheme.rawValue
        let isLegacyOrAbsentTheme = themeAbsent || isLegacyDefaultTheme

        let trimmedFinish = storedLogoFinish?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLegacyDefaultFinish = trimmedFinish == legacyDefaultLogoFinish

        // Migrate explicitly persisted "seaGlass" -> "iris". Absent resolves to .iris naturally;
        // alternate and unknown themes are preserved verbatim.
        let newThemeRaw: String? = isLegacyDefaultTheme ? StudioTheme.defaultTheme.rawValue : nil

        // Migrate explicitly persisted "mint" -> "lagoon" only when the user was not on an
        // explicit alternate (or unknown non-empty) theme. Explicit "mint" paired with Graphite,
        // Iris, Ember, or Tide is preserved as a customized pairing. Non-default finishes
        // ("original", "lagoon", "foam") and absent values are left untouched.
        let newLogoFinishRaw: String? = (isLegacyDefaultFinish && isLegacyOrAbsentTheme)
            ? defaultLogoFinish
            : nil

        // Legacy pre-theme profiles stored a non-default accent (.petrol / .purple) without
        // writing studioTheme or useAccentOverride. Persist useAccentOverride = true so those
        // users keep their custom accent under the new Iris default.
        let enableAccentOverride = themeAbsent
            && storedUseAccentOverride == nil
            && !settingsReadFailed
            && legacyAccent != .graphite

        return Plan(
            newThemeRaw: newThemeRaw,
            newLogoFinishRaw: newLogoFinishRaw,
            enableAccentOverride: enableAccentOverride
        )
    }

    @discardableResult
    static func migrateIfNeeded(
        in defaults: UserDefaults = .standard,
        legacyAccent: AccentPreference = .graphite,
        settingsReadFailed: Bool = false
    ) -> Plan? {
        guard !defaults.bool(forKey: markerKey) else { return nil }
        let result = plan(
            storedTheme: defaults.string(forKey: StudioTheme.storageKey),
            storedLogoFinish: defaults.string(forKey: logoFinishKey),
            storedUseAccentOverride: defaults.object(forKey: StudioTheme.overrideStorageKey) as? Bool,
            legacyAccent: legacyAccent,
            settingsReadFailed: settingsReadFailed
        )
        if let newThemeRaw = result.newThemeRaw {
            defaults.set(newThemeRaw, forKey: StudioTheme.storageKey)
        }
        if let newLogoFinishRaw = result.newLogoFinishRaw {
            defaults.set(newLogoFinishRaw, forKey: logoFinishKey)
        }
        if result.enableAccentOverride {
            defaults.set(true, forKey: StudioTheme.overrideStorageKey)
        }
        defaults.set(true, forKey: markerKey)
        return result
    }
}
