import Foundation

@MainActor private enum Tally {
    static var passed = 0
    static var failed = 0
}

@MainActor private func expect(_ condition: Bool, _ message: String, line: Int = #line) {
    if condition {
        Tally.passed += 1
    } else {
        Tally.failed += 1
        print("FAIL [line \(line)]: \(message)")
    }
}

// 1. Target sidebar layout, order, single Dictation row, static SETTINGS heading, footer Setup,
// conditional Review.
do {
    let idleSections = SidebarLayoutModel.mainSections(hasActiveSession: false)
    expect(idleSections.count == 2, "Expected 2 main sections")
    expect(idleSections[0].heading == nil, "Top workspace group has no heading")
    expect(idleSections[0].destinations == [.dictation, .history], "Idle workspace rows are Dictation, History")
    expect(idleSections[1].heading == "SETTINGS", "Second group heading is static SETTINGS")
    expect(
        idleSections[1].destinations == [.languages, .models, .appearance, .privacy],
        "Settings rows match target order"
    )
    expect(SidebarLayoutModel.footerDestination == .setup, "Footer row is Setup")

    let idleAll = SidebarLayoutModel.allVisibleDestinations(hasActiveSession: false)
    expect(
        idleAll == [.dictation, .history, .languages, .models, .appearance, .privacy, .setup],
        "Exact idle sidebar row order"
    )
    expect(idleAll.filter { $0 == .dictation }.count == 1, "Exactly one Dictation row")
    expect(!idleAll.contains(.review), "Review hidden without activeSession")
    expect(Set(idleAll).count == idleAll.count, "No duplicate sidebar destinations")

    let activeAll = SidebarLayoutModel.allVisibleDestinations(hasActiveSession: true)
    expect(
        activeAll == [.dictation, .history, .review, .languages, .models, .appearance, .privacy, .setup],
        "Conditional Review appears in workspace group"
    )
    expect(activeAll.filter { $0 == .dictation }.count == 1, "Still one Dictation row with activeSession")
    expect(SidebarDestination.allCases.count == 8, "No leftover .settings case in SidebarDestination")
    expect(!SidebarDestination.allCases.map(\.rawValue).contains("settings"), "Raw 'settings' case removed")
}

// 2. Titles, icons, and one-way settingsSection derivation.
do {
    expect(SidebarDestination.dictation.title == "Dictation", "Dictation title")
    expect(SidebarDestination.history.title == "History", "History title")
    expect(SidebarDestination.languages.title == "Languages", "Languages title")
    expect(SidebarDestination.models.title == "Local models", "Local models title")
    expect(SidebarDestination.appearance.title == "Appearance", "Appearance title")
    expect(SidebarDestination.privacy.title == "Privacy", "Privacy title")
    expect(SidebarDestination.setup.title == "Setup", "Setup title")
    expect(SidebarDestination.review.title == "Review", "Review title")

    expect(SettingsContentSection.languages.title == "Languages", "Languages section title")
    expect(SettingsContentSection.models.title == "Local models", "Models section title")
    expect(SettingsContentSection.appearance.title == "Appearance", "Appearance section title")
    expect(SettingsContentSection.privacy.title == "Privacy", "Privacy section title")

    expect(SidebarDestination.dictation.settingsSection == nil, "Dictation is not a SettingsView section")
    expect(SidebarDestination.history.settingsSection == nil, "History is not a SettingsView section")
    expect(SidebarDestination.setup.settingsSection == nil, "Setup is not a SettingsView section")
    expect(SidebarDestination.review.settingsSection == nil, "Review is not a SettingsView section")
    expect(SidebarDestination.languages.settingsSection == .languages, "Languages derives .languages")
    expect(SidebarDestination.models.settingsSection == .models, "Models derives .models")
    expect(SidebarDestination.appearance.settingsSection == .appearance, "Appearance derives .appearance")
    expect(SidebarDestination.privacy.settingsSection == .privacy, "Privacy derives .privacy")
    expect(SidebarDestination.allCases.allSatisfy { !$0.systemImage.isEmpty }, "Every row has an SF Symbol icon")
}

// 3. Single selection invariant across every visible destination (clicked twice).
do {
    var nav = NavigationState()
    expect(nav.destination == .dictation, "Fresh launch opens Dictation")
    expect(nav.dictationSettingsRevealRequest == nil, "Fresh launch keeps Dictation settings collapsed")
    expect(nav.settingsSection == nil, "Fresh launch has nil settingsSection")

    let rows = SidebarLayoutModel.allVisibleDestinations(hasActiveSession: true)
    for target in rows {
        for _ in 0..<2 {
            nav.select(target, hasActiveSession: true)
            let selectedRows = rows.filter { nav.isSelected($0) }
            expect(selectedRows == [target], "Exactly one selected row (\(target.rawValue)), got \(selectedRows)")
            expect(
                nav.settingsSection == target.settingsSection,
                "settingsSection derived one-way for \(target.rawValue)"
            )
        }
    }

    nav.selectBrandHome()
    expect(
        nav.destination == .dictation
            && nav.dictationSettingsRevealRequest == nil
            && nav.setupReturnDestination == nil,
        "Brand header returns to collapsed Dictation home"
    )
}

// 4. One-shot Dictation settings reveal request semantics.
do {
    var nav = NavigationState()
    nav.select(.history, hasActiveSession: false)
    let r1 = nav.openDictationSettings()
    expect(nav.destination == .dictation, "openDictationSettings selects Dictation")
    expect(r1 != nil && nav.dictationSettingsRevealRequest == r1, "First reveal request stored")

    if let token = r1?.token {
        expect(nav.consumeDictationSettingsReveal(token: token), "First token consumed once")
        expect(!nav.consumeDictationSettingsReveal(token: token), "Same token cannot be consumed twice")
    }
    expect(nav.dictationSettingsRevealRequest == nil, "Consumed request cleared")

    // Repeat request while already on Dictation produces a strictly newer token.
    let r2 = nav.openDictationSettings()
    expect(nav.destination == .dictation, "Stays on Dictation when repeating Settings request")
    expect(r2 != nil && nav.dictationSettingsRevealRequest == r2, "Second reveal request stored")
    if let t1 = r1?.token, let t2 = r2?.token {
        expect(t2 > t1, "Repeating Settings emits a new reveal token")
    }

    // Leaving via another sidebar row clears any pending reveal request so returning is collapsed.
    let r3 = nav.openDictationSettings()
    if let t2 = r2?.token, let t3 = r3?.token {
        expect(t3 > t2, "Third token advances")
    }
    nav.select(.history, hasActiveSession: false)
    expect(nav.dictationSettingsRevealRequest == nil, "Leaving Dictation clears pending reveal request")
    nav.select(.dictation, hasActiveSession: false)
    expect(
        nav.destination == .dictation && nav.dictationSettingsRevealRequest == nil,
        "Returning via sidebar shows collapsed home"
    )

    nav.openDictationSettings()
    nav.selectBrandHome()
    expect(nav.dictationSettingsRevealRequest == nil, "Brand home clears pending reveal request")
}

// 5. Review is only selectable while a session exists; Setup return cannot go stale.
do {
    var nav = NavigationState()
    nav.select(.review, hasActiveSession: false)
    expect(nav.destination == .dictation, "Hidden Review request without session falls back to Dictation")
    expect(!nav.isSelected(.review), "Hidden Review is never selected without a session")

    nav.select(.review, hasActiveSession: true)
    expect(nav.destination == .review, "Review selectable with active session")
    expect(!nav.ensureValidDestination(hasActiveSession: true), "Valid Review needs no fallback")
    expect(nav.ensureValidDestination(hasActiveSession: false), "ensureValidDestination leaves Review when session ends")
    expect(nav.destination == .dictation, "Returned to Dictation after Review session cleared")

    // Remembered Setup return from Review is cleared when the session ends during Setup.
    nav.select(.review, hasActiveSession: true)
    nav.select(.setup, hasActiveSession: true)
    expect(nav.setupReturnDestination == .review, "Setup opened from Review remembers Review")
    expect(nav.ensureValidDestination(hasActiveSession: false), "ensureValidDestination clears stale Setup return")
    expect(nav.setupReturnDestination == nil, "Stale Review return target cleared")
    expect(nav.dismissSetup(hasActiveSession: false) == .dictation, "Dismissing Setup falls back to Dictation")

    // A still-active Review session is a valid Setup return target.
    nav.select(.review, hasActiveSession: true)
    nav.select(.setup, hasActiveSession: true)
    expect(nav.dismissSetup(hasActiveSession: true) == .review, "Setup dismiss restores active Review")

    // Non-Review destinations are untouched by session-ending validation.
    nav.select(.privacy, hasActiveSession: false)
    nav.select(.setup, hasActiveSession: false)
    expect(!nav.ensureValidDestination(hasActiveSession: false), "Privacy/Setup unaffected by session clearing")
    expect(nav.setupReturnDestination == .privacy, "Privacy return target preserved")
}

// 6. Full-window Setup preserves and restores the previous page on dismissal.
do {
    var onboarding = NavigationState()
    onboarding.select(.setup, hasActiveSession: false)
    expect(
        onboarding.destination == .setup && onboarding.setupReturnDestination == .dictation,
        "Onboarding saves Dictation return page"
    )
    expect(onboarding.dismissSetup(hasActiveSession: false) == .dictation, "Dismissing onboarding opens Dictation")

    var nav = NavigationState()
    nav.select(.privacy, hasActiveSession: false)
    nav.select(.setup, hasActiveSession: false)
    expect(nav.setupReturnDestination == .privacy, "Saved return destination is Privacy")
    nav.select(.setup, hasActiveSession: false)
    expect(nav.setupReturnDestination == .privacy, "Re-selecting Setup keeps Privacy return target")
    expect(nav.dismissSetup(hasActiveSession: false) == .privacy, "Dismissing Setup returns to Privacy")
    expect(nav.setupReturnDestination == nil, "Return target cleared after dismissal")

    nav.select(.languages, hasActiveSession: false)
    nav.select(.setup, hasActiveSession: false)
    nav.select(.models, hasActiveSession: false)
    expect(nav.setupReturnDestination == nil, "Direct route clears Setup return target")
    expect(nav.dismissSetup(hasActiveSession: false) == .dictation, "Dismissing with no saved return falls back to Dictation")
}

// 7. Menu command entry points map onto the single destination and guarded reveal action.
do {
    var nav = NavigationState()
    nav.select(.languages, hasActiveSession: false)
    nav.applyMenuCommand(.openSettings, hasActiveSession: false, requiredOnboarding: false)
    expect(
        nav.destination == .dictation && nav.dictationSettingsRevealRequest != nil,
        "Command-comma / openSettings opens Dictation and expands inline settings"
    )
    if let first = nav.dictationSettingsRevealRequest?.token {
        nav.consumeDictationSettingsReveal(token: first)
        nav.applyMenuCommand(.openSettings, hasActiveSession: false, requiredOnboarding: false)
        if let second = nav.dictationSettingsRevealRequest?.token {
            expect(second > first, "Repeated Settings command advances reveal token on ordinary launch")
        } else {
            expect(false, "Repeated Settings command emits reveal request on ordinary launch")
        }
    } else {
        expect(false, "Initial Settings command emitted reveal request")
    }

    nav.applyMenuCommand(.openHistory, hasActiveSession: false, requiredOnboarding: false)
    expect(nav.destination == .history && nav.dictationSettingsRevealRequest == nil, "openHistory selects History")

    nav.applyMenuCommand(.openReview, hasActiveSession: false, requiredOnboarding: false)
    expect(nav.destination == .dictation, "openReview without a session falls back to Dictation instead of hidden Review")

    nav.applyMenuCommand(.openReview, hasActiveSession: true, requiredOnboarding: false)
    expect(nav.destination == .review, "openReview with active session selects Review")

    // Required onboarding blocks the Settings command and preserves Setup state.
    var onboarding = NavigationState()
    onboarding.select(.setup, hasActiveSession: false)
    onboarding.applyMenuCommand(.openSettings, hasActiveSession: false, requiredOnboarding: true)
    expect(onboarding.destination == .setup, "Settings command does not bypass required onboarding")
    expect(onboarding.dictationSettingsRevealRequest == nil, "Blocked Settings command does not emit reveal")
    expect(onboarding.setupReturnDestination == .dictation, "Blocked Settings command preserves Setup return")

    // Once onboarding is complete, Settings from sidebar-opened Setup reveals inline settings.
    onboarding.applyMenuCommand(.openSettings, hasActiveSession: false, requiredOnboarding: false)
    expect(onboarding.destination == .dictation, "Settings command from completed Setup opens Dictation")
    expect(onboarding.dictationSettingsRevealRequest != nil, "Settings command from Setup emits reveal")
    expect(onboarding.setupReturnDestination == nil, "Leaving Setup for Settings clears Setup return")
}

print("NavigationTests: \(Tally.passed) passed, \(Tally.failed) failed")
if Tally.failed > 0 {
    exit(1)
}
