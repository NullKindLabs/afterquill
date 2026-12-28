import Foundation

struct Suite {
    var passed = 0
    var failures = 0

    mutating func expect(_ condition: @autoclosure () -> Bool, _ name: String, _ detail: String = "") {
        if condition() {
            passed += 1
        } else {
            failures += 1
            print("FAIL: \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        }
    }
}

var t = Suite()

// 1. Fresh launch starts collapsed with no scroll command and no focus steal.
do {
    var s = DictationSettingsPresentationState()
    t.expect(!s.isExpanded, "fresh launch starts collapsed")
    t.expect(
        DictationSettingsPresentationState.accessibilityValue(isExpanded: s.isExpanded) == "Collapsed",
        "collapsed accessibility value"
    )
    let appear = s.handleAppear(revealToken: nil)
    t.expect(
        !appear.isExpanded && !appear.shouldFocusDisclosure
            && appear.scrollCommand == nil && appear.consumedRevealToken == nil,
        "ordinary appear stays collapsed without scrolling or stealing focus",
        "\(appear)"
    )
}

// 2. Manual expand reveals first preference with minimum scroll; collapse returns workspace & keeps focus.
do {
    var s = DictationSettingsPresentationState()
    let expand = s.toggle()
    t.expect(expand.isExpanded && s.isExpanded, "toggle expands disclosure")
    t.expect(expand.shouldFocusDisclosure, "expand keeps focus on disclosure")
    t.expect(
        expand.scrollCommand?.targetID == DictationSettingsIDs.firstPreference
            && expand.scrollCommand?.anchor == .minimum,
        "expand scrolls minimally to first preference",
        "\(expand)"
    )
    t.expect(
        DictationSettingsPresentationState.accessibilityValue(isExpanded: s.isExpanded) == "Expanded",
        "expanded accessibility value"
    )

    let collapse = s.toggle()
    t.expect(!collapse.isExpanded && !s.isExpanded, "second toggle collapses disclosure")
    t.expect(collapse.shouldFocusDisclosure, "collapse keeps focus on disclosure")
    t.expect(
        collapse.scrollCommand?.targetID == DictationSettingsIDs.workspaceTop
            && collapse.scrollCommand?.anchor == .top,
        "collapse returns workspace to view",
        "\(collapse)"
    )
    if let staleCmd = expand.scrollCommand {
        t.expect(!s.shouldExecuteScroll(command: staleCmd), "collapse invalidates pending expand scroll")
    }
    if let currentCmd = collapse.scrollCommand {
        t.expect(s.shouldExecuteScroll(command: currentCmd), "latest collapse scroll is valid")
    }
}

// 3. Repeated expand -> collapse cycles remain deterministic.
do {
    var s = DictationSettingsPresentationState()
    for cycle in 1...3 {
        let up = s.toggle()
        t.expect(up.isExpanded, "cycle \(cycle) expands")
        let down = s.toggle()
        t.expect(!down.isExpanded && down.shouldFocusDisclosure, "cycle \(cycle) collapses with focus retained")
    }
}

// 4. Explicit reveal request expands, consumes token, focuses disclosure, and scrolls below overlay.
do {
    var s = DictationSettingsPresentationState()
    let r1 = s.applyRevealRequest(token: 1)
    t.expect(r1.isExpanded && s.isExpanded, "reveal request 1 expands")
    t.expect(r1.shouldFocusDisclosure, "reveal request 1 focuses disclosure")
    t.expect(r1.consumedRevealToken == 1, "reveal request 1 consumes token")
    t.expect(
        r1.scrollCommand?.targetID == DictationSettingsIDs.disclosure
            && r1.scrollCommand?.anchor == .belowTopOverlay,
        "reveal request 1 scrolls disclosure below overlay",
        "\(r1)"
    )

    // Duplicate delivery of the same token is a no-op (still marks consumed, no scroll jitter).
    let dup = s.applyRevealRequest(token: 1)
    t.expect(
        dup.isExpanded && dup.scrollCommand == nil
            && !dup.shouldFocusDisclosure && dup.consumedRevealToken == 1,
        "duplicate token does not toggle closed or re-scroll",
        "\(dup)"
    )

    // Repeated explicit reveal request with a new token stays expanded and re-scrolls.
    let r2 = s.applyRevealRequest(token: 2)
    t.expect(r2.isExpanded && s.isExpanded, "repeated reveal request keeps disclosure open")
    t.expect(r2.shouldFocusDisclosure, "repeated reveal request focuses disclosure")
    t.expect(r2.consumedRevealToken == 2, "repeated reveal request consumes new token")
    t.expect(
        r2.scrollCommand?.targetID == DictationSettingsIDs.disclosure
            && r2.scrollCommand?.anchor == .belowTopOverlay,
        "repeated reveal request scrolls disclosure into view again",
        "\(r2)"
    )
    if let oldCmd = r1.scrollCommand, let newCmd = r2.scrollCommand {
        t.expect(!s.shouldExecuteScroll(command: oldCmd), "second reveal invalidates first reveal's pending scroll")
        t.expect(s.shouldExecuteScroll(command: newCmd), "second reveal scroll is active")
    }
}

// 5. Manual expand followed by reveal request stays open; collapse then new reveal reopens.
do {
    var s = DictationSettingsPresentationState()
    _ = s.toggle()
    t.expect(s.isExpanded, "manual expand before reveal request")
    let revealWhileOpen = s.applyRevealRequest(token: 5)
    t.expect(
        revealWhileOpen.isExpanded && s.isExpanded
            && revealWhileOpen.scrollCommand?.anchor == .belowTopOverlay,
        "reveal request while already expanded keeps it open and scrolls"
    )

    let collapsed = s.toggle()
    t.expect(!collapsed.isExpanded && !s.isExpanded, "manual collapse after reveal closes disclosure")
    let reopened = s.applyRevealRequest(token: 6)
    t.expect(
        reopened.isExpanded && s.isExpanded
            && reopened.consumedRevealToken == 6
            && reopened.scrollCommand?.targetID == DictationSettingsIDs.disclosure,
        "new reveal token reopens collapsed disclosure"
    )
}

// 6. Leaving Dictation and returning via sidebar resets collapsed; returning with reveal token opens.
do {
    var s = DictationSettingsPresentationState()
    let r1 = s.applyRevealRequest(token: 10)
    s.handleDisappear()
    t.expect(!s.isExpanded, "disappear resets expansion")
    if let oldCmd = r1.scrollCommand {
        t.expect(!s.shouldExecuteScroll(command: oldCmd), "disappear invalidates pending async scroll")
    }

    let plainReturn = s.handleAppear(revealToken: nil)
    t.expect(
        !plainReturn.isExpanded && plainReturn.scrollCommand == nil,
        "sidebar return without reveal shows collapsed home"
    )

    // Returning with a reveal token (even matching prior session) opens immediately after disappear.
    s.handleDisappear()
    let revealReturn = s.handleAppear(revealToken: 10)
    t.expect(
        revealReturn.isExpanded && revealReturn.consumedRevealToken == 10
            && revealReturn.scrollCommand?.targetID == DictationSettingsIDs.disclosure,
        "appear with reveal token expands and scrolls immediately"
    )

    // Redraws/recording changes do not mutate presentation state; state remains Equatable value.
    let stable = s
    t.expect(stable == s && s.isExpanded, "presentation state stable across unrelated redraws")
}

// 7. Two-width layout policy: wide panel (316 pt inner) & narrow stack; medium keeps horizontal rows.
do {
    let wide = DictationSettingsLayoutPolicy.resolve(wide: true, contentWidth: 600)
    t.expect(
        wide.stackedControls && wide.showsMicrophoneSummary && wide.leadingInset == 16.0,
        "wide two-column panel stacks rows and keeps microphone summary",
        "\(wide)"
    )

    let narrow = DictationSettingsLayoutPolicy.resolve(wide: false, contentWidth: 420)
    t.expect(
        narrow.stackedControls && narrow.showsMicrophoneSummary && narrow.leadingInset == 16.0,
        "narrow single-column stacks rows and keeps summary",
        "\(narrow)"
    )

    let ultraNarrow = DictationSettingsLayoutPolicy.resolve(wide: false, contentWidth: 220)
    t.expect(
        ultraNarrow.stackedControls && !ultraNarrow.showsMicrophoneSummary,
        "very tight width hides summary so title never truncates",
        "\(ultraNarrow)"
    )

    let medium = DictationSettingsLayoutPolicy.resolve(wide: false, contentWidth: 680)
    t.expect(
        !medium.stackedControls && medium.showsMicrophoneSummary && medium.leadingInset == 20.0,
        "medium single-column uses horizontal preference rows",
        "\(medium)"
    )
}

// 8. Microphone summary, picker fallback, help copy, and accessibility strings.
do {
    let devices = [
        DictationMicrophoneSummaryItem(
            uid: "builtin",
            displayLabel: "MacBook Pro Microphone (Built-in)",
            isBuiltIn: true
        ),
        DictationMicrophoneSummaryItem(uid: "buds", displayLabel: "OnePlus Buds 4"),
    ]
    t.expect(
        DictationSettingsSummary.microphoneLabel(preferredUID: "", devices: devices, devicesLoaded: true)
            == "System default",
        "empty UID summarizes as System default"
    )
    t.expect(
        DictationSettingsSummary.microphoneLabel(preferredUID: "buds", devices: devices, devicesLoaded: true)
            == "OnePlus Buds 4",
        "connected UID shows device display label"
    )
    t.expect(
        DictationSettingsSummary.microphoneLabel(preferredUID: "gone", devices: devices, devicesLoaded: true)
            == "Mic unavailable",
        "missing pinned UID after load shows unavailable distinctly"
    )
    t.expect(
        DictationSettingsSummary.microphoneLabel(preferredUID: "gone", devices: [], devicesLoaded: false)
            == "Checking microphone…",
        "missing pinned UID before initial load shows checking, not unavailable"
    )
    t.expect(
        DictationSettingsSummary.pickerFallbackLabel(devicesLoaded: false) == "Checking selected microphone…",
        "picker loading fallback is distinct from unavailable"
    )
    t.expect(
        DictationSettingsSummary.pickerFallbackLabel(devicesLoaded: true) == "Selected microphone unavailable",
        "picker unavailable fallback keeps pinned value selected"
    )
    t.expect(
        DictationSettingsSummary.pickerFallbackLabel(devicesLoaded: false)
            != DictationSettingsSummary.pickerFallbackLabel(devicesLoaded: true),
        "loading and unavailable picker labels are distinct"
    )

    let loadingHelp = DictationSettingsSummary.helpText(
        preferredUID: "gone", devices: devices, devicesLoaded: false, bluetoothDefaultMic: false
    )
    t.expect(loadingHelp == "Checking the selected microphone…", "pinned mic help shows checking while loading")

    let missingHelp = DictationSettingsSummary.helpText(
        preferredUID: "gone", devices: devices, devicesLoaded: true, bluetoothDefaultMic: false
    )
    t.expect(missingHelp.contains("unavailable"), "unavailable pinned mic help says unavailable")
    t.expect(missingHelp.contains("will not switch automatically"), "unavailable mic help states no automatic fallback")
    t.expect(
        missingHelp.contains("choose System default or another microphone"),
        "unavailable mic help advises explicit selection"
    )
    t.expect(!missingHelp.contains("using System default"), "unavailable help does not pretend system default is used")

    let builtInHelp = DictationSettingsSummary.helpText(
        preferredUID: "builtin", devices: devices, devicesLoaded: true, bluetoothDefaultMic: false
    )
    t.expect(
        builtInHelp == "Using MacBook Pro Microphone (Built-in).",
        "selected built-in device reports its label"
    )
    t.expect(
        !builtInHelp.contains("Bluetooth") && !builtInHelp.contains("delay")
            && !builtInHelp.contains("playback") && !builtInHelp.contains("stereo"),
        "built-in help does not promise hardware behavior"
    )

    let bluetoothHelp = DictationSettingsSummary.helpText(
        preferredUID: "", devices: devices, devicesLoaded: true, bluetoothDefaultMic: true
    )
    t.expect(bluetoothHelp.contains("system microphone"), "Bluetooth default help names the system microphone")
    t.expect(bluetoothHelp.contains("pin"), "Bluetooth default help advises explicit selection")
    t.expect(
        !bluetoothHelp.contains("delay") && !bluetoothHelp.contains("stereo")
            && !bluetoothHelp.contains("playback"),
        "Bluetooth help does not promise hardware behavior"
    )

    t.expect(bluetoothHelp.contains("another microphone when one is available"), "Bluetooth default help says it is skipped")
    let followHelp = DictationSettingsSummary.helpText(
        preferredUID: "", devices: devices, devicesLoaded: true, bluetoothDefaultMic: true,
        avoidsBluetoothMicrophone: false
    )
    t.expect(
        followHelp.contains("system microphone") && !followHelp.contains("when one is available"),
        "Bluetooth default help does not claim a skip when the setting is off"
    )

    for skip in [false, true] {
        let text = DictationSettingsSummary.helpText(
            preferredUID: "", devices: devices, devicesLoaded: true, bluetoothDefaultMic: true,
            defaultLabel: "Headset", replacementLabel: "Mac mic", avoidsBluetoothMicrophone: skip
        )
        t.expect(text.contains("Headset") && text.contains("Mac mic") == skip, "Preview follows the skip setting")
    }
    let skipOn = BluetoothMicrophoneToggle.resolve(isOn: true, preferredUID: "")
    let skipOff = BluetoothMicrophoneToggle.resolve(isOn: false, preferredUID: "")
    let pinned = BluetoothMicrophoneToggle.resolve(isOn: true, preferredUID: "buds")
    t.expect(BluetoothMicrophoneToggle.title == "Skip Bluetooth microphones", "Bluetooth toggle title")
    t.expect(skipOn.isEnabled && skipOn.detail.contains("only one"), "toggle on says a sole Bluetooth mic is still used")
    t.expect(skipOff.isEnabled && skipOff.detail.contains("follows System default"), "toggle off follows the system default")
    t.expect(!pinned.isEnabled && pinned.detail.contains("System default"), "toggle has no effect while a mic is pinned")

    let defaultHelp = DictationSettingsSummary.helpText(
        preferredUID: "", devices: devices, devicesLoaded: true, bluetoothDefaultMic: false
    )
    t.expect(defaultHelp.contains("System default") && defaultHelp.contains("pin"), "default help explains explicit pin")
    t.expect(
        DictationSettingsSummary.helpText(
            preferredUID: "", devices: [], devicesLoaded: false, bluetoothDefaultMic: false
        ) == "Checking available microphones…",
        "default help shows checking while first scan runs"
    )
    t.expect(
        DictationSettingsSummary.helpText(
            preferredUID: "", devices: [], devicesLoaded: true, bluetoothDefaultMic: false
        ) == "No input microphones were found. Connect one to choose it here.",
        "empty loaded scan is distinct from loading"
    )

    t.expect(
        DictationSettingsPresentationState.accessibilityLabel(microphoneSummary: "System default")
            == "Dictation settings, System default",
        "disclosure accessibility label includes microphone summary"
    )
    t.expect(
        DictationSettingsPresentationState.accessibilityHint(isExpanded: false)
            == "Expands inline dictation preferences below this row.",
        "collapsed accessibility hint"
    )
    t.expect(
        DictationSettingsPresentationState.accessibilityHint(isExpanded: true)
            == "Collapses inline dictation preferences and returns to the workspace.",
        "expanded accessibility hint"
    )
}

// 9. Off-main discovery coalescing and stale-result protection.
do {
    var discovery = MicrophoneDiscoveryState()
    t.expect(!discovery.isDiscovering && !discovery.hasResult, "discovery starts idle without a result")
    let first = discovery.requestRefresh()
    t.expect(first != nil && discovery.isDiscovering && !discovery.hasResult, "first request starts discovery")
    t.expect(discovery.requestRefresh() == nil, "concurrent refresh coalesces instead of starting another scan")
    t.expect(discovery.requestRefresh() == nil, "repeated concurrent refresh keeps a single pending follow-up")

    guard let first else {
        t.expect(false, "initial generation issued")
        print("DictationSettingsPresentationTests: \(t.passed) passed, \(t.failures) failed")
        exit(1)
    }

    switch discovery.complete(generation: first) {
    case .stale:
        t.expect(false, "current generation accepted")
    case .accepted(let next):
        t.expect(next != nil, "coalesced refresh starts one follow-up generation")
        t.expect(discovery.hasResult && discovery.isDiscovering, "first result retained while follow-up runs")
        t.expect(discovery.complete(generation: first) == .stale, "duplicate completion is stale")

        if let next {
            switch discovery.complete(generation: next) {
            case .stale:
                t.expect(false, "follow-up generation accepted")
            case .accepted(let after):
                t.expect(after == nil, "only one coalesced follow-up runs")
                t.expect(discovery.hasResult && !discovery.isDiscovering, "follow-up completes discovery")
            }
            let later = discovery.requestRefresh()
            t.expect(later != nil && later! > next, "new request after completion starts a newer generation")
            if let later {
                t.expect(
                    discovery.complete(generation: later) == .accepted(nextGeneration: nil),
                    "later generation completes cleanly"
                )
            }
        } else {
            t.expect(false, "follow-up generation issued")
        }
    }

    var invalidated = MicrophoneDiscoveryState()
    let old = invalidated.requestRefresh()
    _ = invalidated.requestRefresh()
    invalidated.invalidate()
    t.expect(!invalidated.isDiscovering && !invalidated.hasResult, "invalidate drops in-flight and pending work")
    if let old {
        t.expect(invalidated.complete(generation: old) == .stale, "late result after invalidate is stale")
    }
    let fresh = invalidated.requestRefresh()
    t.expect(fresh != nil && fresh! > (old ?? 0), "fresh scan after invalidate gets newer generation")
    if let old, let fresh {
        t.expect(invalidated.complete(generation: old) == .stale, "old generation cannot overwrite newer scan")
        t.expect(
            invalidated.complete(generation: fresh) == .accepted(nextGeneration: nil),
            "fresh generation accepted after stale result"
        )
    }
}

print("DictationSettingsPresentationTests: \(t.passed) passed, \(t.failures) failed")
exit(t.failures == 0 ? 0 : 1)
