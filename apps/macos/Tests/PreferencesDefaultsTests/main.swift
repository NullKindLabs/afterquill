import Foundation

var passed = 0
var failed = 0

@MainActor
func expect(_ condition: @autoclosure () -> Bool, _ label: String, _ detail: String = "") {
    if condition() {
        passed += 1
    } else {
        failed += 1
        let suffix = detail.isEmpty ? "" : " (\(detail))"
        print("FAIL: \(label)\(suffix)")
    }
}

let decoder = JSONDecoder()
let encoder = JSONEncoder()

do {
    let legacy = try decoder.decode(AppSettings.self, from: Data("{}".utf8))
    expect(legacy.removeParakeetHesitations && !legacy.removeHesitations && legacy.hesitationWords.isEmpty, "legacy profiles default to cleanup for Parakeet only")
    var settings = AppSettings.default
    expect(settings.removeParakeetHesitations && !settings.removeHesitations && settings.hesitationWords.isEmpty, "fresh profiles default to cleanup for Parakeet only")
    settings.removeParakeetHesitations = false
    settings.removeHesitations = true
    settings.hesitationWords = ["ah", "like"]
    let encoded = try encoder.encode(settings)
    let json = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
    expect(json["removeHesitations"] as? Bool == true && json["hesitationWords"] as? [String] == ["ah", "like"],
           "settings use Rust JSON names")
    let decoded = try decoder.decode(AppSettings.self, from: encoded)
    expect(decoded == settings, "hesitation settings round trip")
    expect(HesitationWords.addition("  OoH ", to: []) == "ooh", "trim and lowercase ASCII words")
    for bad in ["a", "two words", "u.h", "um", "ERM", "ooh", "öoh", "a1", String(repeating: "x", count: 33)] {
        expect(HesitationWords.addition(bad, to: ["ooh"]) == nil, "reject invalid or redundant word: \(bad)")
    }
    let longest = String(repeating: "a", count: 32)
    expect(HesitationWords.addition(longest, to: []) == longest, "32 letters allowed")
    let full = HesitationWords.suggestions + Array(repeating: "extra", count: HesitationWords.limit - HesitationWords.suggestions.count)
    expect(HesitationWords.addition("like", to: full) == nil, "optional sounds count toward the 50 word limit")
}

// MARK: - 1. Make your prompts ambitious (afterquill.promptButton)

do {
    expect(PromptButtonPreference.enabledKey == "afterquill.promptButton", "prompt button key matches alpha15")
    expect(PromptButtonPreference.defaultEnabled == false, "prompt button defaults off")
    expect(PromptButtonPreference.isEnabled(storedValue: nil) == false, "missing promptButton key evaluates false")
    expect(PromptButtonPreference.isEnabled(storedValue: false) == false, "explicit false promptButton evaluates false")
    expect(PromptButtonPreference.isEnabled(storedValue: true) == true, "explicit true promptButton evaluates true")
    expect(PromptButtonPreference.isEnabled(storedValue: "true") == false, "non-bool promptButton fails closed to false")

    let suiteName = "dev.nullkind.hewn.tests.prompt.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    expect(PromptButtonPreference.isEnabled(in: defaults) == false, "clean UserDefaults keeps promptButton off")
    defaults.set(true, forKey: PromptButtonPreference.enabledKey)
    expect(PromptButtonPreference.isEnabled(in: defaults) == true, "persisted true enables promptButton")
    defaults.set(false, forKey: PromptButtonPreference.enabledKey)
    expect(PromptButtonPreference.isEnabled(in: defaults) == false, "persisted false disables promptButton")

    // Toggling promptButton leaves AppSettings choices untouched.
    let settings = AppSettings.default
    defaults.set(true, forKey: PromptButtonPreference.enabledKey)
    expect(settings.saveHistory == false, "prompt toggle does not alter saveHistory")
    expect(settings.historyRetention == .sevenDays, "prompt toggle does not alter historyRetention")
    expect(settings.copyDictationToClipboard == false, "prompt toggle does not alter copyDictationToClipboard")
}

// MARK: - 2. Save local dictation history + migration provenance

do {
    let fresh = AppSettings.default
    expect(fresh.saveHistory == false, "fresh macOS AppSettings defaults saveHistory to false")
    expect(fresh.historyRetention == .sevenDays, "fresh macOS AppSettings defaults historyRetention to sevenDays")
    expect(fresh.effectiveHistoryRetention == .sevenDays, "fresh macOS effective retention is sevenDays")

    let missingSaveRaw = Data(#"{"schemaVersion":1,"theme":"dark","onboardingComplete":true,"rewriteEnabled":false,"shortcut":"Option"}"#.utf8)
    let missingSave = try decoder.decode(AppSettings.self, from: missingSaveRaw)
    expect(missingSave.saveHistory == false, "legacy file missing saveHistory decodes false")
    expect(missingSave.historyRetention == nil, "legacy file missing historyRetention decodes nil")
    expect(missingSave.effectiveHistoryRetention == .sevenDays, "opted-out legacy profile shows sevenDays for future opt-in")
    expect(missingSave.copyDictationToClipboard == false, "legacy file missing copyDictationToClipboard decodes false")

    let emptyDecoded = try decoder.decode(AppSettings.self, from: Data("{}".utf8))
    expect(emptyDecoded.saveHistory == false, "empty JSON object decodes saveHistory false")
    expect(emptyDecoded.historyRetention == nil, "empty JSON object decodes historyRetention nil")
    expect(emptyDecoded.copyDictationToClipboard == false, "empty JSON object decodes copyDictationToClipboard false")

    let explicitFalseRaw = Data(#"{"schemaVersion":1,"theme":"dark","onboardingComplete":true,"rewriteEnabled":false,"saveHistory":false,"shortcut":"Option"}"#.utf8)
    let explicitFalse = try decoder.decode(AppSettings.self, from: explicitFalseRaw)
    expect(explicitFalse.saveHistory == false, "explicit saveHistory false stays false")

    let legacyTrueRaw = Data(#"{"schemaVersion":1,"theme":"dark","onboardingComplete":true,"rewriteEnabled":false,"saveHistory":true,"shortcut":"Option"}"#.utf8)
    let legacyTrue = try decoder.decode(AppSettings.self, from: legacyTrueRaw)
    expect(legacyTrue.saveHistory == true, "explicit saveHistory true stays true")
    expect(legacyTrue.historyRetention == nil, "legacy saveHistory true omits historyRetention")
    expect(legacyTrue.effectiveHistoryRetention == .keepAll, "legacy saveHistory true keeps KeepAll retention")

    let explicitKeepRaw = Data(#"{"schemaVersion":1,"theme":"dark","onboardingComplete":true,"rewriteEnabled":false,"saveHistory":true,"historyRetention":"keepAll","shortcut":"Option","copyDictationToClipboard":false}"#.utf8)
    let explicitKeep = try decoder.decode(AppSettings.self, from: explicitKeepRaw)
    expect(explicitKeep.historyRetention == .keepAll, "explicit keepAll decodes")
    expect(explicitKeep.effectiveHistoryRetention == .keepAll, "explicit keepAll is effective")

    // Bootstrap migration payload decodes all Rust states, and null/missing fails closed to settingsReadFailed.
    let baseBootstrap: (String) -> Data = { migrationJSON in
        Data("""
        {
          "version":"0.1.0-alpha.15",
          "dataDir":"/tmp/test",
          "tmpDir":"/tmp/test/tmp",
          "preferences":{"schemaVersion":1,"spokenLanguage":"en","hiScript":"native","knScript":"native"},
          "overrides":{},
          "appSettings":{"schemaVersion":1,"theme":"dark","onboardingComplete":true,"rewriteEnabled":false,"saveHistory":false,"shortcut":"Option"},
          "glossary":{"schemaVersion":1,"entries":[]},
          "history":[],
          "catalog":{"keyId":"k","sequence":1,"models":[],"languagePacks":[],"compatibility":{}},
          "installedModels":[],
          "workerStatus":{"whisperAvailable":false,"whisperSource":"none","llamaAvailable":false,"llamaSource":"none"}
          \(migrationJSON)
        }
        """.utf8)
    }

    let missingPayload = try decoder.decode(
        BootstrapPayload.self,
        from: baseBootstrap(#","appSettingsMigration":{"source":"legacyMissingSaveHistory","saveHistoryNeedsChoice":true,"legacyKeepAllRetention":false,"missingCopyDictationToClipboard":true}"#)
    )
    expect(missingPayload.appSettingsMigration?.source == .legacyMissingSaveHistory, "legacyMissingSaveHistory decodes")
    expect(missingPayload.appSettingsMigration?.saveHistoryNeedsChoice == true, "saveHistoryNeedsChoice decodes true")
    expect(missingPayload.appSettingsMigration?.missingCopyDictationToClipboard == true, "missingCopyDictationToClipboard decodes true")
    expect(AppSettingsPersistenceGuard.isReadFailure(missingPayload.appSettingsMigration) == false, "legacyMissingSaveHistory is readable")
    expect(AppSettingsPersistenceGuard.canSave(settingsReadFailed: false) == true, "readable settings permit saves")

    let nullMigrationPayload = try decoder.decode(
        BootstrapPayload.self,
        from: baseBootstrap(#","appSettingsMigration":null"#)
    )
    expect(nullMigrationPayload.appSettingsMigration == nil, "null appSettingsMigration decodes nil")
    expect(AppSettingsPersistenceGuard.isReadFailure(nullMigrationPayload.appSettingsMigration) == true, "null appSettingsMigration flags unreadable/newer settings")
    expect(AppSettingsPersistenceGuard.canSave(settingsReadFailed: true) == false, "unreadable/newer settings refuse saves")
    expect(AppSettingsPersistenceGuard.sanitizeAfterReadFailure(
        AppSettings(schemaVersion: 1, theme: .dark, onboardingComplete: true, rewriteEnabled: false, saveHistory: true, shortcut: "Option", historyRetention: .sevenDays, copyDictationToClipboard: true)
    ).saveHistory == false, "read failure forces saveHistory off in memory")
    expect(AppSettingsPersistenceGuard.sanitizeAfterReadFailure(
        AppSettings(schemaVersion: 1, theme: .dark, onboardingComplete: true, rewriteEnabled: false, saveHistory: true, shortcut: "Option", historyRetention: .sevenDays, copyDictationToClipboard: true)
    ).historyRetention == nil, "read failure clears historyRetention in memory")

    // Unrelated updates preserve saveHistory, historyRetention, and copyDictationToClipboard.
    let updatedMigration = AppSettingsPersistenceGuard.migrationAfterSave(
        current: missingPayload.appSettingsMigration,
        previous: missingPayload.appSettings,
        saved: AppSettings(
            schemaVersion: 1,
            theme: .dark,
            onboardingComplete: true,
            rewriteEnabled: false,
            saveHistory: false,
            shortcut: "Option",
            accent: .petrol,
            historyRetention: nil,
            copyDictationToClipboard: true
        ),
        historyChoiceExplicitlyResolved: false
    )
    expect(updatedMigration?.saveHistoryNeedsChoice == true, "unrelated save keeps legacy disclosure visible until user chooses")

    let resolvedMigration = AppSettingsPersistenceGuard.migrationAfterSave(
        current: missingPayload.appSettingsMigration,
        previous: missingPayload.appSettings,
        saved: AppSettings(
            schemaVersion: 1,
            theme: .dark,
            onboardingComplete: true,
            rewriteEnabled: false,
            saveHistory: true,
            shortcut: "Option",
            accent: .petrol,
            historyRetention: .sevenDays,
            copyDictationToClipboard: false
        ),
        historyChoiceExplicitlyResolved: true
    )
    expect(resolvedMigration?.saveHistoryNeedsChoice == false, "explicit history choice clears saveHistoryNeedsChoice")
    expect(resolvedMigration?.source == .existingExplicit, "explicit history choice marks source existingExplicit")
} catch {
    expect(false, "history/migration tests did not throw", "\(error)")
}

// MARK: - 3. Copy dictation to clipboard (persisted Boolean, default false)

do {
    let defaults = AppSettings.default
    expect(defaults.copyDictationToClipboard == false, "fresh AppSettings defaults copyDictationToClipboard to false")

    let legacyNoCopy = try decoder.decode(
        AppSettings.self,
        from: Data(#"{"schemaVersion":1,"theme":"dark","onboardingComplete":true,"rewriteEnabled":false,"saveHistory":true,"historyRetention":"sevenDays","shortcut":"Option"}"#.utf8)
    )
    expect(legacyNoCopy.copyDictationToClipboard == false, "missing copyDictationToClipboard defaults false")

    // All 4 combinations of saveHistory x copyDictationToClipboard persist and remain independent.
    for saveHistory in [false, true] {
        for copyFlag in [false, true] {
            var s = AppSettings.default
            s.saveHistory = saveHistory
            s.historyRetention = saveHistory ? .sevenDays : nil
            s.copyDictationToClipboard = copyFlag
            let data = try encoder.encode(s)
            let json = String(data: data, encoding: .utf8) ?? ""
            expect(json.contains("\"copyDictationToClipboard\":\(copyFlag)"), "encoded JSON includes copyDictationToClipboard=\(copyFlag)", json)
            expect(json.contains("\"saveHistory\":\(saveHistory)"), "encoded JSON includes saveHistory=\(saveHistory)", json)
            let decoded = try decoder.decode(AppSettings.self, from: data)
            expect(decoded.saveHistory == saveHistory, "roundtrip preserves saveHistory=\(saveHistory)")
            expect(decoded.copyDictationToClipboard == copyFlag, "roundtrip preserves copyDictationToClipboard=\(copyFlag)")
            expect(decoded.historyRetention == (saveHistory ? .sevenDays : nil), "roundtrip preserves historyRetention")

            // Changing an unrelated setting preserves all three choices.
            var unrelated = decoded
            unrelated.accent = .purple
            unrelated.onboardingComplete = true
            unrelated.rewriteEnabled = true
            unrelated.warmSpeechHelper = false
            unrelated.latencyDiagnostics = true
            let unrelatedDecoded = try decoder.decode(AppSettings.self, from: try encoder.encode(unrelated))
            expect(unrelatedDecoded.saveHistory == saveHistory, "unrelated save preserves saveHistory")
            expect(unrelatedDecoded.historyRetention == (saveHistory ? .sevenDays : nil), "unrelated save preserves historyRetention")
            expect(unrelatedDecoded.copyDictationToClipboard == copyFlag, "unrelated save preserves copyDictationToClipboard")
        }
    }

    // Disabling history never flips copyDictationToClipboard on.
    var onWithCopyOff = AppSettings.default
    onWithCopyOff.saveHistory = true
    onWithCopyOff.copyDictationToClipboard = false
    let turnedOff = AppSettingsPersistenceGuard.applyingSaveHistory(false, to: onWithCopyOff)
    expect(turnedOff.saveHistory == false, "turning history off sets saveHistory false")
    expect(turnedOff.copyDictationToClipboard == false, "turning history off never enables copyDictationToClipboard")

    // Enabling history from nil retention sets sevenDays while preserving copyDictationToClipboard.
    var legacyOffWithCopyOn = AppSettings.default
    legacyOffWithCopyOn.saveHistory = false
    legacyOffWithCopyOn.historyRetention = nil
    legacyOffWithCopyOn.copyDictationToClipboard = true
    let turnedOn = AppSettingsPersistenceGuard.applyingSaveHistory(true, to: legacyOffWithCopyOn)
    expect(turnedOn.saveHistory == true, "turning history on sets saveHistory true")
    expect(turnedOn.historyRetention == .sevenDays, "turning history on from nil retention sets sevenDays")
    expect(turnedOn.copyDictationToClipboard == true, "turning history on preserves copyDictationToClipboard")

    // Existing KeepAll retention is preserved if explicitly set before enabling.
    var explicitKeepAll = AppSettings.default
    explicitKeepAll.saveHistory = false
    explicitKeepAll.historyRetention = .keepAll
    let reenabled = AppSettingsPersistenceGuard.applyingSaveHistory(true, to: explicitKeepAll)
    expect(reenabled.historyRetention == .keepAll, "turning history on preserves explicit keepAll retention")

    // Toggling copyDictationToClipboard leaves saveHistory and historyRetention untouched.
    var legacyKeep = AppSettings.default
    legacyKeep.saveHistory = true
    legacyKeep.historyRetention = nil
    legacyKeep.copyDictationToClipboard = false
    let copyToggled = AppSettingsPersistenceGuard.applyingCopyDictationToClipboard(true, to: legacyKeep)
    expect(copyToggled.saveHistory == true, "copy toggle preserves saveHistory")
    expect(copyToggled.historyRetention == nil, "copy toggle preserves legacy nil/KeepAll retention")
    expect(copyToggled.copyDictationToClipboard == true, "copy toggle updates copyDictationToClipboard")

    // Explicit null boolean fails closed (throws DecodingError) instead of coercing.
    let nullCopy = Data(#"{"copyDictationToClipboard":null}"#.utf8)
    let nullSave = Data(#"{"saveHistory":null}"#.utf8)
    expect((try? decoder.decode(AppSettings.self, from: nullCopy)) == nil, "null copyDictationToClipboard fails decoding")
    expect((try? decoder.decode(AppSettings.self, from: nullSave)) == nil, "null saveHistory fails decoding")
} catch {
    expect(false, "clipboard settings tests did not throw", "\(error)")
}

// MARK: - 4. Skip a Bluetooth system default microphone (persisted Boolean, default true)

do {
    expect(AppSettings.default.avoidBluetoothMicrophone, "fresh AppSettings skips Bluetooth microphones")
    let old = try decoder.decode(
        AppSettings.self,
        from: Data(#"{"schemaVersion":1,"theme":"dark","onboardingComplete":true,"rewriteEnabled":false,"saveHistory":true,"shortcut":"Option","useParakeet":true}"#.utf8)
    )
    expect(old.avoidBluetoothMicrophone, "settings without the key skip Bluetooth microphones")
    expect(old.saveHistory && old.useParakeet, "settings without the key keep their other values")
    var off = old
    off.avoidBluetoothMicrophone = false
    let data = try encoder.encode(off)
    expect(String(decoding: data, as: UTF8.self).contains("\"avoidBluetoothMicrophone\":false"), "choice is written with the key that the Rust core reads")
    let restored = try decoder.decode(AppSettings.self, from: data)
    expect(restored == off, "turning it off roundtrips")
} catch {
    expect(false, "Bluetooth microphone settings tests did not throw", "\(error)")
}

// MARK: - 5. Default theme Iris, icon finish Lagoon, and one-time legacy migration

do {
    expect(StudioTheme.defaultTheme == .iris, "default StudioTheme is iris")
    expect(StudioTheme.legacyDefaultTheme == .seaGlass, "legacy default StudioTheme is seaGlass")
    expect(StudioTheme.resolve("") == .iris, "empty theme resolves to iris")
    expect(StudioTheme.resolve("unknown") == .iris, "unknown theme resolves to iris")
    expect(StudioTheme.resolve("seaGlass") == .seaGlass, "explicit seaGlass remains selectable")
    expect(StudioTheme.resolve("iris") == .iris, "explicit iris resolves to iris")
    expect(AppearanceDefaultsMigration.legacyDefaultLogoFinish == "mint", "legacy default finish is mint")
    expect(AppearanceDefaultsMigration.defaultLogoFinish == "lagoon", "new default finish is lagoon")

    // Accent override helper consistency.
    expect(
        StudioTheme.resolvedAccentOverride(storedTheme: "", useOverride: false, accent: .graphite) == nil,
        "untouched theme with default graphite accent matches theme (iris)"
    )
    expect(
        StudioTheme.resolvedAccentOverride(storedTheme: "", useOverride: false, accent: .petrol) == .petrol,
        "untouched theme with legacy custom petrol accent preserves petrol"
    )
    expect(
        StudioTheme.resolvedAccentOverride(storedTheme: "iris", useOverride: false, accent: .purple) == nil,
        "explicit theme with override off matches theme"
    )
    expect(
        StudioTheme.resolvedAccentOverride(storedTheme: "iris", useOverride: true, accent: .graphite) == .graphite,
        "explicit graphite override is honored"
    )

    let makeDefaults: () -> (String, UserDefaults) = {
        let suite = "dev.nullkind.hewn.tests.appearance.\(UUID().uuidString)"
        return (suite, UserDefaults(suiteName: suite)!)
    }

    // Case 1: Fresh/untouched install (all keys absent) -> leave keys absent (resolve to iris/lagoon).
    do {
        let (suite, defaults) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let plan = AppearanceDefaultsMigration.migrateIfNeeded(in: defaults, legacyAccent: .graphite, settingsReadFailed: false)
        expect(plan == .init(newThemeRaw: nil, newLogoFinishRaw: nil, enableAccentOverride: false), "untouched install stays absent")
        expect(defaults.string(forKey: StudioTheme.storageKey) == nil, "untouched theme remains absent")
        expect(defaults.string(forKey: AppearanceDefaultsMigration.logoFinishKey) == nil, "untouched finish remains absent")
        expect(defaults.bool(forKey: AppearanceDefaultsMigration.markerKey), "migration marker is recorded")
    }

    // Case 2: Explicitly persisted legacy defaults seaGlass + mint -> migrate to iris + lagoon.
    do {
        let (suite, defaults) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("seaGlass", forKey: StudioTheme.storageKey)
        defaults.set("mint", forKey: AppearanceDefaultsMigration.logoFinishKey)
        let plan = AppearanceDefaultsMigration.migrateIfNeeded(in: defaults, legacyAccent: .graphite, settingsReadFailed: false)
        expect(plan == .init(newThemeRaw: "iris", newLogoFinishRaw: "lagoon", enableAccentOverride: false), "explicit seaGlass/mint migrates to iris/lagoon")
        expect(defaults.string(forKey: StudioTheme.storageKey) == "iris", "seaGlass migrated to iris")
        expect(defaults.string(forKey: AppearanceDefaultsMigration.logoFinishKey) == "lagoon", "mint migrated to lagoon")

        // User can freely re-select seaGlass and mint after migration; next launch never rewrites them.
        defaults.set("seaGlass", forKey: StudioTheme.storageKey)
        defaults.set("mint", forKey: AppearanceDefaultsMigration.logoFinishKey)
        let second = AppearanceDefaultsMigration.migrateIfNeeded(in: defaults, legacyAccent: .graphite, settingsReadFailed: false)
        expect(second == nil, "migration runs strictly once")
        expect(defaults.string(forKey: StudioTheme.storageKey) == "seaGlass", "user-selected seaGlass sticks after migration")
        expect(defaults.string(forKey: AppearanceDefaultsMigration.logoFinishKey) == "mint", "user-selected mint sticks after migration")
    }

    // Case 3: Absent theme + explicit mint -> migrate finish to lagoon.
    do {
        let (suite, defaults) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("mint", forKey: AppearanceDefaultsMigration.logoFinishKey)
        let plan = AppearanceDefaultsMigration.migrateIfNeeded(in: defaults, legacyAccent: .graphite, settingsReadFailed: false)
        expect(plan == .init(newThemeRaw: nil, newLogoFinishRaw: "lagoon", enableAccentOverride: false), "absent theme with explicit mint migrates finish to lagoon")
        expect(defaults.string(forKey: AppearanceDefaultsMigration.logoFinishKey) == "lagoon", "explicit mint with absent theme updated to lagoon")
    }

    // Case 4: Explicit seaGlass + non-default finish (original / foam / lagoon) -> migrate theme, preserve finish.
    for finish in ["original", "foam", "lagoon"] {
        let (suite, defaults) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("seaGlass", forKey: StudioTheme.storageKey)
        defaults.set(finish, forKey: AppearanceDefaultsMigration.logoFinishKey)
        _ = AppearanceDefaultsMigration.migrateIfNeeded(in: defaults, legacyAccent: .graphite, settingsReadFailed: false)
        expect(defaults.string(forKey: StudioTheme.storageKey) == "iris", "seaGlass migrated with \(finish) finish")
        expect(defaults.string(forKey: AppearanceDefaultsMigration.logoFinishKey) == finish, "\(finish) finish preserved")
    }

    // Case 5: Alternate theme (including explicit iris) + explicit saved mint -> preserve both!
    for theme in ["graphite", "iris", "ember", "tide"] {
        let (suite, defaults) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(theme, forKey: StudioTheme.storageKey)
        defaults.set("mint", forKey: AppearanceDefaultsMigration.logoFinishKey)
        let plan = AppearanceDefaultsMigration.migrateIfNeeded(in: defaults, legacyAccent: .graphite, settingsReadFailed: false)
        expect(plan == .init(newThemeRaw: nil, newLogoFinishRaw: nil, enableAccentOverride: false), "\(theme) + explicit mint is preserved")
        expect(defaults.string(forKey: StudioTheme.storageKey) == theme, "\(theme) preserved")
        expect(defaults.string(forKey: AppearanceDefaultsMigration.logoFinishKey) == "mint", "explicit mint preserved with \(theme)")
    }

    // Case 6: Alternate theme + absent finish -> preserve theme, leave finish absent (resolves to lagoon).
    do {
        let (suite, defaults) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("ember", forKey: StudioTheme.storageKey)
        _ = AppearanceDefaultsMigration.migrateIfNeeded(in: defaults, legacyAccent: .graphite, settingsReadFailed: false)
        expect(defaults.string(forKey: StudioTheme.storageKey) == "ember", "ember preserved")
        expect(defaults.string(forKey: AppearanceDefaultsMigration.logoFinishKey) == nil, "absent finish stays absent")
    }

    // Case 7: Pre-theme custom accent (.petrol / .purple) with absent studioTheme -> preserve override.
    for accent in [AccentPreference.petrol, .purple] {
        let (suite, defaults) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let plan = AppearanceDefaultsMigration.migrateIfNeeded(in: defaults, legacyAccent: accent, settingsReadFailed: false)
        expect(plan?.enableAccentOverride == true, "legacy custom \(accent.rawValue) accent enables override")
        expect(defaults.object(forKey: StudioTheme.overrideStorageKey) as? Bool == true, "override persisted for \(accent.rawValue)")
    }

    // Case 8: Explicit seaGlass + useAccentOverride == true -> migrate theme, preserve custom accent override.
    do {
        let (suite, defaults) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("seaGlass", forKey: StudioTheme.storageKey)
        defaults.set(true, forKey: StudioTheme.overrideStorageKey)
        _ = AppearanceDefaultsMigration.migrateIfNeeded(in: defaults, legacyAccent: .purple, settingsReadFailed: false)
        expect(defaults.string(forKey: StudioTheme.storageKey) == "iris", "seaGlass migrated while override active")
        expect(defaults.bool(forKey: StudioTheme.overrideStorageKey), "custom accent override preserved")
    }

    // Case 9: Explicit seaGlass + no override + legacy purple -> stays theme-matched (does not flip override on).
    do {
        let (suite, defaults) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("seaGlass", forKey: StudioTheme.storageKey)
        let plan = AppearanceDefaultsMigration.migrateIfNeeded(in: defaults, legacyAccent: .purple, settingsReadFailed: false)
        expect(plan?.enableAccentOverride == false, "explicit theme without override keeps matching theme")
        expect(defaults.object(forKey: StudioTheme.overrideStorageKey) == nil, "override remains unset")
    }

    // Case 10: settingsReadFailed prevents spurious override migration from fallback settings.
    do {
        let (suite, defaults) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let plan = AppearanceDefaultsMigration.migrateIfNeeded(in: defaults, legacyAccent: .petrol, settingsReadFailed: true)
        expect(plan?.enableAccentOverride == false, "read failure does not persist accent override")
        expect(defaults.object(forKey: StudioTheme.overrideStorageKey) == nil, "override not written on read failure")
    }

    // Case 11: Unknown non-empty theme + explicit mint -> preserves both untouched.
    do {
        let (suite, defaults) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("futureTheme", forKey: StudioTheme.storageKey)
        defaults.set("mint", forKey: AppearanceDefaultsMigration.logoFinishKey)
        let plan = AppearanceDefaultsMigration.migrateIfNeeded(in: defaults, legacyAccent: .graphite, settingsReadFailed: false)
        expect(plan == .init(newThemeRaw: nil, newLogoFinishRaw: nil, enableAccentOverride: false), "unknown theme + mint left untouched")
        expect(defaults.string(forKey: StudioTheme.storageKey) == "futureTheme", "unknown theme preserved")
        expect(defaults.string(forKey: AppearanceDefaultsMigration.logoFinishKey) == "mint", "mint preserved with unknown theme")
    }
}

print("PreferencesDefaultsTests: \(passed) passed, \(failed) failed")
if failed > 0 { exit(1) }
