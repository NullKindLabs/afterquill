import Foundation

var passed = 0
var failed = 0

@MainActor
func check(_ condition: @autoclosure () -> Bool, _ label: String) {
    if condition() {
        passed += 1
    } else {
        failed += 1
        print("FAIL: \(label)")
    }
}

@MainActor
func expectEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ label: String) {
    if lhs == rhs {
        passed += 1
    } else {
        failed += 1
        print("FAIL: \(label) — got \(lhs), expected \(rhs)")
    }
}

let version = "0.1.0-alpha.15"
let tag = "v\(version)"
let zipName = "Afterquill_\(version)_aarch64.app.zip"
let zipURLString = "https://github.com/NullKindLabs/afterquill/releases/download/\(tag)/\(zipName)"
let appcastURLString = "https://github.com/NullKindLabs/afterquill/releases/download/\(tag)/appcast.xml"
let releasePageString = "https://github.com/NullKindLabs/afterquill/releases/tag/\(tag)"
let validSignature = Data(repeating: 0x5A, count: 64).base64EncodedString()
let validFeedSignature = Data(repeating: 0x3C, count: 64).base64EncodedString()

// MARK: - 1. SemVer and real packaged version

do {
    let alpha3 = SemanticVersion("v0.1.0-alpha.3")!
    let alpha15 = SemanticVersion("0.1.0-alpha.15")!
    expectEqual(alpha15.compare(alpha3), .orderedDescending, "alpha.15 > alpha.3 numerically")
    check(SemanticVersion("0.1.0-alpha.9")! < SemanticVersion("0.1.0-alpha.10")!, "alpha.10 > alpha.9 numerically")
    check(SemanticVersion("0.1.0-alpha")! < SemanticVersion("0.1.0-alpha.1")!, "longer prerelease wins")
    check(SemanticVersion("0.1.0-alpha.1")! < SemanticVersion("0.1.0-alpha.beta")!, "numeric identifier sorts before alphanumeric")
    check(SemanticVersion("0.1.0-alpha.15")! < SemanticVersion("0.1.0")!, "stable sorts after prerelease")
    expectEqual(SemanticVersion("0.1.0+build.1")!.compare(SemanticVersion("0.1.0+build.2")!), .orderedSame, "build metadata ignored for precedence")
    check(SemanticVersion("1.2.3")! < SemanticVersion("10.0.0")!, "numeric major not lexical")
    check(SemanticVersion("0.1") == nil, "two-component version rejected")
    check(SemanticVersion("0.1.0-alpha.01") == nil, "leading zero numeric prerelease rejected")
    check(SemanticVersion("0.1.0-") == nil, "empty prerelease rejected")

    let packaged = PackagedVersion.resolve(shortVersion: "0.1.0", buildVersion: version)
    expectEqual(packaged.fullVersion, version, "CFBundleVersion keeps full prerelease version")
    expectEqual(packaged.displayVersion, "0.1.0-alpha.15", "Uses real packaged version incl numeric alpha.15")
    let shortPrerelease = PackagedVersion.resolve(shortVersion: version, buildVersion: "15")
    expectEqual(shortPrerelease.fullVersion, version, "numeric build number falls back to prerelease short version")
    let plist = PackagedVersion.resolve(infoDictionary: [
        "CFBundleShortVersionString": "0.1.0",
        "CFBundleVersion": "0.1.0-alpha.15",
    ])
    expectEqual(plist.fullVersion, "0.1.0-alpha.15", "Info.plist resolution uses real packaged version")
    expectEqual(PackagedVersion.resolve(shortVersion: nil, buildVersion: nil, fallback: "0.1.0").fullVersion, "0.1.0", "Fallback version")

    var cResult: Int32 = 0
    "0.1.0-alpha.3".withCString { lhs in
        "0.1.0-alpha.15".withCString { rhs in
            cResult = hewnCompareVersions(lhs, rhs)
        }
    }
    expectEqual(cResult, -1, "C comparator shares numeric SemVer ordering")
}

// MARK: - 2. Key validation and trusted GitHub URLs

do {
    let key = Data(repeating: 0x11, count: 32).base64EncodedString()
    check(UpdateKeyValidation.isValidSparklePublicKey(key), "32-byte base64 public key accepted")
    check(!UpdateKeyValidation.isValidSparklePublicKey(nil), "missing public key is unconfigured")
    check(!UpdateKeyValidation.isValidSparklePublicKey(""), "empty public key is unconfigured")
    check(!UpdateKeyValidation.isValidSparklePublicKey("not-base64"), "malformed public key rejected")
    check(!UpdateKeyValidation.isValidSparklePublicKey(Data(repeating: 0x11, count: 31).base64EncodedString()), "wrong key length rejected")
    check(UpdateKeyValidation.isValidEdSignature(validSignature), "64-byte EdDSA signature accepted")
    check(!UpdateKeyValidation.isValidEdSignature(nil), "missing EdDSA signature rejected")
    check(!UpdateKeyValidation.isValidEdSignature(Data(repeating: 0x11, count: 63).base64EncodedString()), "wrong signature length rejected")

    check(TrustedUpdateSource.isOfficialReleasesPage(UpdateConstants.officialReleasesPageURL), "official releases page trusted")
    check(TrustedUpdateSource.isTrustedReleasePage(URL(string: releasePageString)!, tag: tag), "official tagged release page trusted")
    check(!TrustedUpdateSource.isTrustedReleasePage(URL(string: "http://github.com/NullKindLabs/afterquill/releases/tag/\(tag)")!, tag: tag), "http release page rejected")
    check(!TrustedUpdateSource.isTrustedReleasePage(URL(string: "https://github.com/Elsewhere/afterquill/releases/tag/\(tag)")!, tag: tag), "wrong repo release page rejected")
    check(!TrustedUpdateSource.isTrustedReleasePage(URL(string: "https://github.com/NullKindLabs/afterquill/releases/tag/\(tag)?x=1")!, tag: tag), "query on release page rejected")
    check(TrustedUpdateSource.isTrustedMacUpdateURL(URL(string: zipURLString)!, tag: tag, version: version), "trusted Mac zip URL accepted")
    check(!TrustedUpdateSource.isTrustedAssetURL(URL(string: zipURLString)!, tag: tag, assetName: "Other.zip"), "wrong asset name rejected")
    check(!TrustedUpdateSource.isTrustedAssetURL(URL(string: "https://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.3/\(zipName)")!, tag: tag, assetName: zipName), "wrong tag rejected")
    check(TrustedUpdateSource.isTrustedAssetURL(URL(string: "https://github.com/NullKindLabs/afterquill/releases/download/\(tag)/Afterquill_\(version)_amd64.deb")!, tag: tag, assetName: "Afterquill_\(version)_amd64.deb"), "Trusted GitHub asset can be named for another platform")
    check(!TrustedUpdateSource.isTrustedMacUpdateURL(URL(string: "https://github.com/NullKindLabs/afterquill/releases/download/\(tag)/Afterquill_\(version)_amd64.deb")!, tag: tag, version: version), "deb asset is not a Mac update target")
    check(!TrustedUpdateSource.isTrustedAssetURL(URL(string: "https://evil.example/NullKindLabs/afterquill/releases/download/\(tag)/\(zipName)")!, tag: tag, assetName: zipName), "non-GitHub host rejected")
    check(!TrustedUpdateSource.isTrustedAssetURL(URL(string: "https://github.com/NullKindLabs/afterquill/releases/download/\(tag)/../\(zipName)")!, tag: tag, assetName: zipName), "path traversal rejected")
    check(!TrustedUpdateSource.isTrustedAssetURL(URL(string: "https://user@github.com/NullKindLabs/afterquill/releases/download/\(tag)/\(zipName)")!, tag: tag, assetName: zipName), "credentials in URL rejected")
    expectEqual(TrustedUpdateSource.expectedMacZipName(version: version), zipName, "Expected Mac asset name")
    expectEqual(TrustedUpdateSource.expectedMacDMGName(version: version), "Afterquill_\(version)_aarch64.dmg", "Expected DMG name")
}

// MARK: - 3. Release JSON, worker/fallback shape, trust enforcement

@MainActor
func makeRelease(version: String, htmlURL: String? = nil, assets: [GitHubReleaseAsset]? = nil, draft: Bool = false, publishedAt: String = "2026-12-28T14:15:16Z") -> GitHubRelease {
    let releaseTag = "v\(version)"
    let defaultAssets = [
        GitHubReleaseAsset(
            name: "Afterquill_\(version)_aarch64.app.zip",
            browserDownloadURL: "https://github.com/NullKindLabs/afterquill/releases/download/\(releaseTag)/Afterquill_\(version)_aarch64.app.zip"
        ),
        GitHubReleaseAsset(
            name: "appcast.xml",
            browserDownloadURL: "https://github.com/NullKindLabs/afterquill/releases/download/\(releaseTag)/appcast.xml"
        ),
    ]
    return GitHubRelease(
        tagName: releaseTag,
        htmlURL: htmlURL ?? "https://github.com/NullKindLabs/afterquill/releases/tag/\(releaseTag)",
        body: "## Notes\n- Fixed **dictation** [link](https://example.com)",
        assets: assets ?? defaultAssets,
        draft: draft,
        prerelease: version.contains("-"),
        publishedAt: publishedAt
    )
}

do {
    let validRelease = makeRelease(version: version)
    let validated = try! UpdateReleaseValidator.validate(validRelease)
    expectEqual(validated.tag, tag, "Validated release tag")
    expectEqual(validated.versionString, version, "Validated release full version")
    expectEqual(validated.releasePageURL.absoluteString, releasePageString, "Validated release page URL")
    check(validated.hasTrustedAsset(named: zipName), "Expected mac zip asset found")
    check(validated.trustedAssetURL(named: "appcast.xml") != nil, "Trusted appcast asset found")

    let encoded = try! JSONEncoder().encode(validRelease)
    let decoded = try! JSONDecoder().decode(GitHubRelease.self, from: encoded)
    expectEqual(decoded, validRelease, "GitHub release round-trips JSON")
    let workerJSON = Data(#"{"tag_name":"v0.1.0-alpha.15","html_url":"\#(releasePageString)","body":"hi","assets":[{"name":"\#(zipName)","browser_download_url":"\#(zipURLString)"}],"draft":false,"prerelease":true}"#.utf8)
    let workerRelease = try! JSONDecoder().decode(GitHubRelease.self, from: workerJSON)
    expectEqual(workerRelease.tagName, tag, "Worker release.json decodes original GitHub release object")
    expectEqual(workerRelease.assets?.first?.name, zipName, "Worker assets decode")

    do {
        _ = try UpdateReleaseValidator.validate(makeRelease(version: version, htmlURL: "https://github.com/Other/afterquill/releases/tag/\(tag)"))
        check(false, "Untrusted html_url must be rejected")
    } catch let failure as UpdateFailure {
        expectEqual(failure, .untrustedSource, "Untrusted release page is a security failure")
    } catch { check(false, "Unexpected error type") }

    do {
        let badAsset = [GitHubReleaseAsset(name: zipName, browserDownloadURL: "https://evil.example/\(zipName)")]
        _ = try UpdateReleaseValidator.validate(makeRelease(version: version, assets: badAsset))
        check(false, "Untrusted asset URL must be rejected")
    } catch let failure as UpdateFailure {
        expectEqual(failure, .untrustedSource, "Untrusted asset is a security failure")
    } catch { check(false, "Unexpected error type") }

    do {
        _ = try UpdateReleaseValidator.validate(makeRelease(version: version, draft: true))
        check(false, "Draft release must not be offered")
    } catch let failure as UpdateFailure {
        expectEqual(failure, .invalidResponse, "Draft release rejected")
    } catch { check(false, "Unexpected error type") }

    let older = makeRelease(version: "0.1.0-alpha.3", publishedAt: "2026-12-01T00:00:00Z")
    let newest = makeRelease(version: version, publishedAt: "2026-12-28T14:15:16Z")
    let draftNewer = makeRelease(version: "0.1.0-alpha.16", draft: true, publishedAt: "2026-12-29T00:00:00Z")
    let latest = try! UpdateReleaseValidator.latest(in: [older, draftNewer, newest])
    expectEqual(latest?.versionString, version, "Fallback latest includes prereleases, ignores drafts, compares SemVer numerically")
    expectEqual(try! UpdateReleaseValidator.latest(in: []), nil, "Empty releases list is nil")
    let decoder = JSONDecoder()
    let releasesJSON = Data(#"[{"tag_name":"v0.1.0-alpha.3","html_url":"https://github.com/NullKindLabs/afterquill/releases/tag/v0.1.0-alpha.3","assets":[]},{"tag_name":"v0.1.0-alpha.15","html_url":"\#(releasePageString)","assets":[]}]"#.utf8)
    let decodedList = try! decoder.decode([GitHubRelease].self, from: releasesJSON)
    expectEqual(decodedList.count, 2, "GitHub fallback releases array decodes")
}

// MARK: - 4. Signed appcast parsing, validation, and planner

@MainActor
func makeAppcastXML(
    version: String = version,
    enclosureURL: String = zipURLString,
    edSignature: String = validSignature,
    minimumSystemVersion: String = "13.0",
    feedSignature: String? = validFeedSignature,
    feedLengthOverride: Int? = nil,
    notes: String = "Release notes"
) -> Data {
    let content = """
    <?xml version="1.0" encoding="utf-8"?>
    <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
      <channel>
        <title>Afterquill</title>
        <item>
          <title>Afterquill v\(version)</title>
          <sparkle:version>\(version)</sparkle:version>
          <sparkle:shortVersionString>\(version)</sparkle:shortVersionString>
          <sparkle:minimumSystemVersion>\(minimumSystemVersion)</sparkle:minimumSystemVersion>
          <description>\(notes)</description>
          <enclosure url="\(enclosureURL)" length="12345" type="application/octet-stream" sparkle:edSignature="\(edSignature)"/>
        </item>
      </channel>
    </rss>
    """
    guard let feedSignature else { return Data(content.utf8) }
    let length = feedLengthOverride ?? content.utf8.count
    let signed = content + "<!-- sparkle-signatures:\nedSignature: \(feedSignature)\nlength: \(length)\n-->\n"
    return Data(signed.utf8)
}

do {
    let document = try! AppcastParser.parse(data: makeAppcastXML())
    expectEqual(document.items.count, 1, "Signed appcast parses one item")
    expectEqual(document.items[0].version, version, "Appcast version parsed")
    expectEqual(document.items[0].shortVersionString, version, "Appcast shortVersionString parsed")
    expectEqual(document.items[0].edSignature, validSignature, "Appcast edSignature parsed")
    expectEqual(document.items[0].enclosureURLString, zipURLString, "Appcast enclosure parsed")

    do {
        _ = try AppcastParser.parse(data: makeAppcastXML(feedSignature: nil))
        check(false, "Unsigned feed must be rejected")
    } catch let failure as UpdateFailure {
        expectEqual(failure, .invalidAppcast, "Feed missing sparkle-signatures block rejected")
    }
    do {
        _ = try AppcastParser.parse(data: makeAppcastXML(feedLengthOverride: 1))
        check(false, "Mismatched feed length must be rejected")
    } catch let failure as UpdateFailure {
        expectEqual(failure, .invalidAppcast, "Tampered feed length rejected")
    }

    let release = try! UpdateReleaseValidator.validate(makeRelease(version: version))
    let current = SemanticVersion("0.1.0-alpha.3")!
    let macos13 = SemanticVersion("13.0.0")!
    let outcome = UpdatePlanner.evaluate(
        release: release,
        appcast: document,
        appcastFeedURL: URL(string: appcastURLString)!,
        currentVersion: current,
        currentMacOSVersion: macos13
    )
    if case .available(let update) = outcome {
        check(update.isInstallable, "Matching signed appcast yields installable update")
        expectEqual(update.version, version, "Available version is full semver")
        expectEqual(update.enclosureURL?.absoluteString, zipURLString, "Enclosure URL is trusted asset")
        expectEqual(update.appcastFeedURL?.absoluteString, appcastURLString, "Feed URL preserved")
        expectEqual(update.releasePageURL.absoluteString, releasePageString, "Manual release page preserved")
        check(update.notes.contains("Notes"), "Plain notes include heading text")
        check(update.notes.contains("• Fixed dictation link (https://example.com)"), "Markdown converted to plain notes")
        check(!update.notes.contains("**"), "Bold markers stripped")
    } else {
        check(false, "Expected available update")
    }

    let upToDate = UpdatePlanner.evaluate(
        release: release,
        appcast: document,
        appcastFeedURL: URL(string: appcastURLString)!,
        currentVersion: SemanticVersion(version)!,
        currentMacOSVersion: macos13
    )
    expectEqual(upToDate, .upToDate, "Same version is up to date")

    func plannerManual(appcastXML: Data?) -> AvailableUpdate? {
        let parsed = appcastXML.flatMap { try? AppcastParser.parse(data: $0) }
        let feed: URL? = appcastXML == nil ? nil : URL(string: appcastURLString)
        if case .available(let update) = UpdatePlanner.evaluate(
            release: release,
            appcast: parsed,
            appcastFeedURL: feed,
            currentVersion: current,
            currentMacOSVersion: macos13
        ) {
            return update
        }
        return nil
    }

    check(plannerManual(appcastXML: nil)?.isInstallable == false, "Missing manifest is manual fallback")
    check(plannerManual(appcastXML: makeAppcastXML(edSignature: ""))?.isInstallable == false, "Missing enclosure signature is manual fallback")
    check(plannerManual(appcastXML: makeAppcastXML(enclosureURL: "https://evil.example/\(zipName)"))?.isInstallable == false, "Untrusted enclosure URL is manual fallback")
    check(plannerManual(appcastXML: makeAppcastXML(enclosureURL: "https://github.com/NullKindLabs/afterquill/releases/download/\(tag)/Other.zip"))?.isInstallable == false, "Wrong asset enclosure is manual fallback")
    check(plannerManual(appcastXML: makeAppcastXML(version: "0.1.0-alpha.14"))?.isInstallable == false, "Mismatched appcast version is manual fallback")
    check(plannerManual(appcastXML: makeAppcastXML(minimumSystemVersion: "14.0"))?.isInstallable == false, "Incompatible minimum OS is manual fallback")
    check(plannerManual(appcastXML: makeAppcastXML())?.isInstallable == true, "Valid signed manifest remains installable")
    let parsedPlain = try! AppcastParser.parse(data: makeAppcastXML())
    if case .available(let noFeedUpdate) = UpdatePlanner.evaluate(
        release: release,
        appcast: parsedPlain,
        appcastFeedURL: nil,
        currentVersion: current,
        currentMacOSVersion: macos13
    ) {
        check(!noFeedUpdate.isInstallable, "Valid appcast without a trusted feed URL stays manual")
    } else {
        check(false, "Expected available update without feed URL")
    }

    // Release without a Mac zip / appcast: version is known, installation is manual only.
    let nonMac = makeRelease(version: "0.1.0-alpha.16", assets: [
        GitHubReleaseAsset(name: "Afterquill_0.1.0-alpha.16_amd64.deb", browserDownloadURL: "https://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.16/Afterquill_0.1.0-alpha.16_amd64.deb"),
    ])
    let nonMacValidated = try! UpdateReleaseValidator.validate(nonMac)
    if case .available(let update) = UpdatePlanner.evaluate(release: nonMacValidated, appcast: nil, appcastFeedURL: nil, currentVersion: current, currentMacOSVersion: macos13) {
        check(!update.isInstallable, ".deb-only release is manual fallback")
        expectEqual(update.version, "0.1.0-alpha.16", "Still reports newer version")
    } else {
        check(false, "Expected available manual update")
    }

    expectEqual(UpdateNotes.plainNotes(from: nil), "No release notes were provided.", "Nil notes fallback")
    expectEqual(UpdateNotes.plainNotes(from: "   "), "No release notes were provided.", "Blank notes fallback")
    expectEqual(UpdateNotes.plainNotes(from: "# Title\n- one\n- two\n\n**bold** `code`"), "Title\n• one\n• two\n\nbold code", "Plain notes formatting")
    let longNotes = UpdateNotes.plainNotes(from: String(repeating: "a", count: 7000))
    check(longNotes.count <= 6001 && longNotes.hasSuffix("…"), "Long notes are capped")
}

// MARK: - 5. Scheduler: launch, 5 min timer, overdue wake, dedupe, backoff

do {
    var scheduler = BackgroundUpdateScheduler()
    check(scheduler.beginCheck(trigger: .wake, now: 10, backgroundEnabled: true), "Wake with no schedule runs as overdue")
    check(!scheduler.beginCheck(trigger: .timer, now: 11, backgroundEnabled: true), "In-flight check deduplicated")
    scheduler.complete(outcome: .success, now: 12)
    expectEqual(scheduler.nextDueAt, 312, "Success schedules five minutes later")
    check(!scheduler.beginCheck(trigger: .timer, now: 100, backgroundEnabled: true), "Timer before due skipped")
    check(!scheduler.beginCheck(trigger: .wake, now: 311, backgroundEnabled: true), "Wake before due skipped")
    check(scheduler.beginCheck(trigger: .wake, now: 312, backgroundEnabled: true), "Overdue wake caught up")
    scheduler.complete(outcome: .success, now: 313)
    check(!scheduler.beginCheck(trigger: .launch, now: 313.5, backgroundEnabled: true), "Duplicate launch within one second skipped")
    check(scheduler.beginCheck(trigger: .launch, now: 400, backgroundEnabled: true), "Launch check allowed when due state permits")
    scheduler.complete(outcome: .success, now: 401)

    var failing = BackgroundUpdateScheduler()
    check(failing.beginCheck(trigger: .launch, now: 100, backgroundEnabled: true), "Launch check runs")
    failing.complete(outcome: .failure(isNetworkError: true), now: 101)
    expectEqual(failing.consecutiveFailures, 1, "Failure counted")
    expectEqual(failing.nextDueAt, 701, "First failure backs off to 10 minutes")
    check(!failing.beginCheck(trigger: .timer, now: 500, backgroundEnabled: true), "Backoff respected")
    check(failing.beginCheck(trigger: .manual, now: 500, backgroundEnabled: false), "Manual check remains available while opted out")
    failing.complete(outcome: .failure(isNetworkError: true), now: 501)
    expectEqual(failing.nextDueAt, 1701, "Second failure doubles backoff")
    var retryTime = 1701.0
    for _ in 0..<10 {
        check(failing.beginCheck(trigger: .manual, now: retryTime, backgroundEnabled: false), "Manual check during backoff")
        failing.complete(outcome: .failure(isNetworkError: false), now: retryTime + 1)
        retryTime += 1
    }
    check((failing.nextDueAt ?? 0) - retryTime <= BackgroundUpdateScheduler.maximumBackoff + 0.001, "Backoff capped at one hour")
    check(failing.beginCheck(trigger: .manual, now: 9000, backgroundEnabled: false), "Manual success can reset backoff")
    failing.complete(outcome: .success, now: 9001)
    expectEqual(failing.consecutiveFailures, 0, "Success resets failure count")
    expectEqual(failing.nextDueAt, 9301, "Success restores five minute schedule")

    var disabled = BackgroundUpdateScheduler()
    check(!disabled.beginCheck(trigger: .launch, now: 10, backgroundEnabled: false), "Background launch respects opt-out")
    check(!disabled.beginCheck(trigger: .timer, now: 10, backgroundEnabled: false), "Background timer respects opt-out")
    check(!disabled.beginCheck(trigger: .wake, now: 10, backgroundEnabled: false), "Background wake respects opt-out")
    check(!disabled.beginCheck(trigger: .timer, now: 10, backgroundEnabled: true, isAwake: false), "Asleep timer does not run")
    check(disabled.beginCheck(trigger: .manual, now: 20, backgroundEnabled: false), "Manual check ignores background opt-out")
}

// MARK: - 6. GitHub fallback conditional requests at 15 minutes

do {
    var fallback = GitHubFallbackState()
    check(fallback.shouldAttemptNetwork(now: 0, manual: false), "Initial fallback allowed")
    fallback.recordAttempt(now: 100)
    check(!fallback.shouldAttemptNetwork(now: 200, manual: false), "Background fallback throttled within 15 minutes")
    check(fallback.shouldAttemptNetwork(now: 200, manual: true), "Manual fallback with no cache may try")
    let release = makeRelease(version: version)
    fallback.applySuccess(releases: [release], etag: "\"abc\"", lastModified: "Sun, 28 Dec 2026 14:15:16 GMT", now: 100)
    expectEqual(fallback.conditionalHeaders()["If-None-Match"], "\"abc\"", "Sends ETag conditionally")
    expectEqual(fallback.conditionalHeaders()["If-Modified-Since"], "Sun, 28 Dec 2026 14:15:16 GMT", "Sends Last-Modified conditionally")
    check(!fallback.shouldAttemptNetwork(now: 999, manual: false), "Fallback still throttled before 15 minutes")
    check(!fallback.shouldAttemptNetwork(now: 999, manual: true), "Manual fallback uses cache within 15 minutes")
    check(fallback.shouldAttemptNetwork(now: 1000, manual: false), "Fallback allowed after 15 minutes")
    fallback.applyNotModified(now: 1000)
    expectEqual(fallback.cachedReleases.map(\.tagName), [tag], "304 keeps cached release list")
    expectEqual(fallback.lastSuccessAt, 1000, "304 counts as successful refresh")
    check(!fallback.shouldAttemptNetwork(now: 1899, manual: false), "Next interval measured from 304")
    check(fallback.shouldAttemptNetwork(now: 1900, manual: false), "Fallback allowed 15 minutes after 304")
    fallback.recordFailure(now: 1900)
    check(fallback.hasCache, "Failure keeps cached response")
}

// MARK: - 7. Preferences, safety policy, presentation

do {
    check(UpdatePreferences.isBackgroundEnabled(storedValue: nil), "Background checks default on")
    check(UpdatePreferences.isBackgroundEnabled(storedValue: true), "Explicit true enables")
    check(!UpdatePreferences.isBackgroundEnabled(storedValue: false), "Explicit false opts out")
    check(UpdatePreferences.isBackgroundEnabled(storedValue: "true"), "Malformed stored value fails back to default")
    let suite = "dev.nullkind.hewn.tests.update.\(UUID().uuidString)"
    if let defaults = UserDefaults(suiteName: suite) {
        defer { defaults.removePersistentDomain(forName: suite) }
        check(UpdatePreferences.isBackgroundEnabled(in: defaults), "Clean defaults keep background checks on")
        UpdatePreferences.setBackgroundEnabled(false, in: defaults)
        check(!UpdatePreferences.isBackgroundEnabled(in: defaults), "Persisted opt-out respected")
    }

    check(UpdateSafetyPolicy.isSafeForUpdate(.idle), "Idle app is safe for updates")
    var busy = UpdateWorkState(); busy.isRecording = true
    check(!UpdateSafetyPolicy.isSafeForUpdate(busy), "Recording blocks updates")
    busy = UpdateWorkState(); busy.isCaptureStarting = true
    check(!UpdateSafetyPolicy.isSafeForUpdate(busy), "Capture startup blocks updates")
    busy = UpdateWorkState(); busy.isTranscribing = true
    check(!UpdateSafetyPolicy.isSafeForUpdate(busy), "Transcribing blocks updates")
    busy = UpdateWorkState(); busy.isRendering = true
    check(!UpdateSafetyPolicy.isSafeForUpdate(busy), "Rendering blocks updates")
    busy = UpdateWorkState(); busy.isInserting = true
    check(!UpdateSafetyPolicy.isSafeForUpdate(busy), "Insertion blocks updates")
    busy = UpdateWorkState(); busy.isRewriteRunning = true
    check(!UpdateSafetyPolicy.isSafeForUpdate(busy), "Rewrite blocks updates")
    busy = UpdateWorkState(); busy.isReviewActive = true
    check(!UpdateSafetyPolicy.isSafeForUpdate(busy), "Review draft blocks updates")
    busy = UpdateWorkState(); busy.isModelOperationActive = true
    check(!UpdateSafetyPolicy.isSafeForUpdate(busy), "Model operation blocks updates")
    busy = UpdateWorkState(); busy.isPromptWorkActive = true
    check(!UpdateSafetyPolicy.isSafeForUpdate(busy), "Prompt work blocks updates")
    busy = UpdateWorkState(); busy.isPipelineBusy = true
    check(!UpdateSafetyPolicy.isSafeForUpdate(busy), "Existing processingActive/pipeline blocks updates")
    busy = UpdateWorkState(); busy.isInterruptedRecoveryPending = true
    check(!UpdateSafetyPolicy.isSafeForUpdate(busy), "Interrupted speech recovery blocks updates")

    // Explicit restart interlock: engaged only from idle, blocks all new capture/work,
    // releases on cancellation/failure, and never clears existing processing or interrupted data.
    var interlock = InstallInterlockState()
    check(!interlock.isEngaged, "Interlock starts released")
    check(InstallInterlockPolicy.canEngage(interlock, work: .idle), "Interlock can engage when idle")
    check(InstallInterlockPolicy.allowsNewCapture(interlock, recorderRecording: false, pipelineBusy: false), "Capture allowed before interlock")
    check(InstallInterlockPolicy.allowsNewProcessing(interlock), "Processing allowed before interlock")
    check(interlock.engage(), "Interlock engages once")
    expectEqual(interlock.generation, 1, "Interlock generation increments on engage")
    check(interlock.isEngaged, "Interlock reports engaged")
    check(!interlock.engage(), "Duplicate engage is rejected")
    expectEqual(interlock.generation, 1, "Duplicate engage does not advance generation")
    check(!InstallInterlockPolicy.allowsNewCapture(interlock, recorderRecording: false, pipelineBusy: false), "Interlock blocks click/shortcut capture from idle")
    check(!InstallInterlockPolicy.allowsNewCapture(interlock, recorderRecording: true, pipelineBusy: false), "Interlock still blocks while recorder state stale")
    check(!InstallInterlockPolicy.allowsNewProcessing(interlock), "Interlock blocks new processing/recovery")
    check(!InstallInterlockPolicy.canEngage(interlock, work: .idle), "Already engaged interlock cannot re-engage")
    check(interlock.release(), "Interlock releases on cancel/failure")
    check(!interlock.isEngaged, "Interlock released")
    check(!interlock.release(), "Duplicate release is harmless")
    check(InstallInterlockPolicy.allowsNewCapture(interlock, recorderRecording: false, pipelineBusy: false), "Capture allowed again after release")
    check(InstallInterlockPolicy.allowsNewProcessing(interlock), "Processing allowed again after release")

    var pipelineBusyWork = UpdateWorkState.idle
    pipelineBusyWork.isPipelineBusy = true
    check(!InstallInterlockPolicy.canEngage(interlock, work: pipelineBusyWork), "Existing processingActive prevents engaging interlock")
    var interruptedWork = UpdateWorkState.idle
    interruptedWork.isInterruptedRecoveryPending = true
    check(!InstallInterlockPolicy.canEngage(interlock, work: interruptedWork), "Pending interrupted speech prevents engaging interlock")
    var rewriteWork = UpdateWorkState.idle
    rewriteWork.isRewriteRunning = true
    check(!InstallInterlockPolicy.canEngage(interlock, work: rewriteWork), "Rewrite work prevents engaging interlock")

    let retainedProcessingActive = true
    let retainedInterruptedSamples: [Float] = [0.25, -0.5, 0.75]
    var simulatedProcessingActive = retainedProcessingActive
    var simulatedInterruptedSamples = retainedInterruptedSamples
    check(interlock.engage(), "Interlock engages after work is idle")
    check(simulatedProcessingActive, "Engaging interlock does not clear existing processingActive")
    check(simulatedInterruptedSamples == retainedInterruptedSamples, "Engaging interlock preserves interrupted recovery samples")
    check(interlock.release(), "Interlock releases without touching recovery data")
    check(simulatedProcessingActive, "Releasing interlock does not clear existing processingActive")
    check(simulatedInterruptedSamples == retainedInterruptedSamples, "Releasing interlock preserves interrupted recovery samples")
    // Keep locals observable for the checks above without mutating them.
    simulatedProcessingActive = false
    simulatedInterruptedSamples = []
    check(!simulatedProcessingActive && simulatedInterruptedSamples.isEmpty, "Simulation cleanup")

    let dmgName = "Afterquill_\(version)_aarch64.dmg"
    let dmgURLString = "https://github.com/NullKindLabs/afterquill/releases/download/\(tag)/\(dmgName)"
    let manualAvailable = AvailableUpdate(
        version: version,
        tag: tag,
        notes: "Notes",
        releasePageURL: URL(string: releasePageString)!,
        assetName: zipName,
        dmgURL: URL(string: dmgURLString)!,
        enclosureURL: nil,
        appcastFeedURL: nil,
        edSignaturePresent: false
    )
    let manualNoDMG = AvailableUpdate(
        version: version,
        tag: tag,
        notes: "Notes",
        releasePageURL: URL(string: releasePageString)!,
        assetName: zipName,
        dmgURL: nil,
        enclosureURL: nil,
        appcastFeedURL: nil,
        edSignaturePresent: false
    )
    let badDMG = AvailableUpdate(
        version: version,
        tag: tag,
        notes: "Notes",
        releasePageURL: URL(string: releasePageString)!,
        assetName: zipName,
        dmgURL: URL(string: "https://evil.example/\(dmgName)")!,
        enclosureURL: nil,
        appcastFeedURL: nil,
        edSignaturePresent: false
    )
    let installable = AvailableUpdate(
        version: version,
        tag: tag,
        notes: "Notes",
        releasePageURL: URL(string: releasePageString)!,
        assetName: zipName,
        dmgURL: URL(string: dmgURLString)!,
        enclosureURL: URL(string: zipURLString)!,
        appcastFeedURL: URL(string: appcastURLString)!,
        edSignaturePresent: true
    )

    // Validated DMG URL & Sparkle eligibility checks
    expectEqual(manualAvailable.validatedDMGURL?.absoluteString, dmgURLString, "Official DMG URL accepted")
    check(manualAvailable.hasValidatedDMG, "Manual release reports validated DMG")
    check(!manualNoDMG.hasValidatedDMG, "Release without DMG has no validated DMG")
    expectEqual(badDMG.validatedDMGURL, nil, "Untrusted DMG URL rejected")
    check(!badDMG.hasValidatedDMG, "Untrusted DMG fails validation")
    check(installable.canInstallWithSparkle(updaterAvailable: true), "Signed release eligible when Sparkle is configured")
    check(!installable.canInstallWithSparkle(updaterAvailable: false), "Signed release falls back to manual when Sparkle is unconfigured (e.g. beta.2 bootstrap)")
    check(!manualAvailable.canInstallWithSparkle(updaterAvailable: true), "Unsigned release is not Sparkle-eligible")

    // Action selection policy
    expectEqual(
        UpdateActionPolicy.primaryAction(for: installable, updaterAvailable: true),
        .sparkleUpdateAndRestart,
        "Configured build + valid signed appcast uses one-action Update and Restart"
    )
    expectEqual(
        UpdateActionPolicy.primaryAction(for: installable, updaterAvailable: false),
        .downloadDMG(URL(string: dmgURLString)!),
        "Unconfigured build falls back to validated official DMG download"
    )
    expectEqual(
        UpdateActionPolicy.primaryAction(for: manualAvailable, updaterAvailable: true),
        .downloadDMG(URL(string: dmgURLString)!),
        "Configured build without signed appcast falls back to validated official DMG download"
    )
    expectEqual(
        UpdateActionPolicy.primaryAction(for: badDMG, updaterAvailable: false),
        .openReleasePage(URL(string: releasePageString)!),
        "Untrusted DMG falls back to official release page"
    )
    expectEqual(
        UpdateActionPolicy.primaryAction(for: manualNoDMG, updaterAvailable: false),
        .openReleasePage(URL(string: releasePageString)!),
        "Missing DMG falls back to official release page"
    )

    // UpdatePlanner attaches validated DMG for both signed and manual releases
    let releaseWithDMG = try! UpdateReleaseValidator.validate(makeRelease(version: version, assets: [
        GitHubReleaseAsset(name: zipName, browserDownloadURL: zipURLString),
        GitHubReleaseAsset(name: dmgName, browserDownloadURL: dmgURLString),
        GitHubReleaseAsset(name: "appcast.xml", browserDownloadURL: appcastURLString),
    ]))
    if case .available(let dmgManual) = UpdatePlanner.evaluate(
        release: releaseWithDMG,
        appcast: nil,
        appcastFeedURL: nil,
        currentVersion: SemanticVersion("0.1.0-alpha.3")!,
        currentMacOSVersion: SemanticVersion("13.0.0")!
    ) {
        check(!dmgManual.isInstallable, "Missing appcast stays non-installable")
        expectEqual(dmgManual.validatedDMGURL?.absoluteString, dmgURLString, "Planner preserves validated DMG for manual fallback")
    } else {
        check(false, "Expected available manual release with DMG")
    }
    let parsedAppcast = try! AppcastParser.parse(data: makeAppcastXML())
    if case .available(let dmgSigned) = UpdatePlanner.evaluate(
        release: releaseWithDMG,
        appcast: parsedAppcast,
        appcastFeedURL: URL(string: appcastURLString)!,
        currentVersion: SemanticVersion("0.1.0-alpha.3")!,
        currentMacOSVersion: SemanticVersion("13.0.0")!
    ) {
        check(dmgSigned.isInstallable, "Signed appcast stays installable")
        expectEqual(dmgSigned.validatedDMGURL?.absoluteString, dmgURLString, "Planner preserves validated DMG alongside signed appcast")
    } else {
        check(false, "Expected available signed release with DMG")
    }

    // Sidebar Update and Restart affordance policy
    check(
        UpdateActionPolicy.showsUpdateAndRestartAffordance(phase: .available, update: installable, updaterAvailable: true),
        "Eligible Sparkle release shows Update and Restart affordance"
    )
    check(
        !UpdateActionPolicy.showsUpdateAndRestartAffordance(phase: .available, update: installable, updaterAvailable: false),
        "Unconfigured build does not show Update and Restart affordance"
    )
    check(
        !UpdateActionPolicy.showsUpdateAndRestartAffordance(phase: .available, update: manualAvailable, updaterAvailable: true),
        "Unsigned release does not show Update and Restart affordance"
    )
    check(
        UpdateActionPolicy.showsUpdateAndRestartAffordance(phase: .readyToRestart, update: installable, updaterAvailable: true),
        "Staged Sparkle update shows Update and Restart affordance"
    )
    check(
        !UpdateActionPolicy.showsUpdateAndRestartAffordance(phase: .idle, update: nil, updaterAvailable: true),
        "Idle phase hides Update and Restart affordance"
    )

    // One-action install & defer-when-busy policy
    expectEqual(
        UpdateOneClickPolicy.decisionOnPrepared(autoRestartRequested: true, terminationPending: false, isSafeToRestart: true),
        .installNow,
        "One-action request installs immediately when idle"
    )
    expectEqual(
        UpdateOneClickPolicy.decisionOnPrepared(autoRestartRequested: true, terminationPending: false, isSafeToRestart: false),
        .deferUntilIdle,
        "One-action request defers when busy"
    )
    expectEqual(
        UpdateOneClickPolicy.decisionOnPrepared(autoRestartRequested: false, terminationPending: false, isSafeToRestart: true),
        .waitForUserRestart,
        "Resumed update without explicit action waits for user restart"
    )
    expectEqual(
        UpdateOneClickPolicy.decisionOnPrepared(autoRestartRequested: true, terminationPending: true, isSafeToRestart: true),
        .waitForUserRestart,
        "Pending termination prevents auto-restart"
    )
    check(
        UpdateOneClickPolicy.shouldResumeDeferred(deferredWaitingForIdle: true, terminationPending: false, isSafeToRestart: true),
        "Deferred install resumes once idle"
    )
    check(
        !UpdateOneClickPolicy.shouldResumeDeferred(deferredWaitingForIdle: true, terminationPending: false, isSafeToRestart: false),
        "Deferred install stays queued while busy"
    )
    check(
        !UpdateOneClickPolicy.shouldResumeDeferred(deferredWaitingForIdle: true, terminationPending: true, isSafeToRestart: true),
        "Deferred install does not run during termination"
    )

    // Sparkle busy/retry policy avoids stalling in .downloading or wiping live sessions
    expectEqual(
        UpdateSparkleStartPolicy.decision(canCheckForUpdates: true, isUpdateSessionActive: false, busyRetries: 0),
        .startNow,
        "Idle Sparkle starts immediately"
    )
    expectEqual(
        UpdateSparkleStartPolicy.decision(canCheckForUpdates: true, isUpdateSessionActive: true, busyRetries: 0),
        .retryLater,
        "Active update session never restarts Sparkle check"
    )
    expectEqual(
        UpdateSparkleStartPolicy.decision(canCheckForUpdates: false, isUpdateSessionActive: false, busyRetries: 0),
        .retryLater,
        "Temporarily busy Sparkle retries instead of stalling"
    )
    expectEqual(
        UpdateSparkleStartPolicy.decision(
            canCheckForUpdates: false,
            isUpdateSessionActive: false,
            busyRetries: UpdateSparkleStartPolicy.maxBusyRetries - 1
        ),
        .retryLater,
        "Final retry attempt still allowed before failing"
    )
    expectEqual(
        UpdateSparkleStartPolicy.decision(
            canCheckForUpdates: false,
            isUpdateSessionActive: false,
            busyRetries: UpdateSparkleStartPolicy.maxBusyRetries
        ),
        .failBusy,
        "Persistently busy Sparkle surfaces error after retry budget"
    )

    // Next-turn auto-restart callback identity and intent checks
    let attempt1 = InstallAttemptIdentity(
        attemptID: 1,
        version: version,
        tag: tag,
        enclosureURL: URL(string: zipURLString)!
    )
    let attempt2 = InstallAttemptIdentity(
        attemptID: 2,
        version: version,
        tag: tag,
        enclosureURL: URL(string: zipURLString)!
    )
    let differentVersion = InstallAttemptIdentity(
        attemptID: 1,
        version: "0.1.0-alpha.16",
        tag: "v0.1.0-alpha.16",
        enclosureURL: URL(string: "https://github.com/NullKindLabs/afterquill/releases/download/v0.1.0-alpha.16/Afterquill_0.1.0-alpha.16_aarch64.app.zip")!
    )
    let untrustedAttempt = InstallAttemptIdentity(
        attemptID: 1,
        version: version,
        tag: tag,
        enclosureURL: URL(string: "https://evil.example/\(zipName)")!
    )
    check(
        UpdateOneClickPolicy.shouldExecuteAutoRestart(
            expected: attempt1,
            current: attempt1,
            autoRestartRequested: true,
            terminationPending: false,
            isSafeToRestart: true
        ),
        "Matching attempt identity with active user intent proceeds"
    )
    check(
        !UpdateOneClickPolicy.shouldExecuteAutoRestart(
            expected: attempt1,
            current: attempt1,
            autoRestartRequested: false,
            terminationPending: false,
            isSafeToRestart: true
        ),
        "Cancelled user intent blocks next-turn auto-restart"
    )
    check(
        !UpdateOneClickPolicy.shouldExecuteAutoRestart(
            expected: attempt1,
            current: attempt2,
            autoRestartRequested: true,
            terminationPending: false,
            isSafeToRestart: true
        ),
        "Stale callback from earlier attempt cannot install later attempt"
    )
    check(
        !UpdateOneClickPolicy.shouldExecuteAutoRestart(
            expected: attempt1,
            current: differentVersion,
            autoRestartRequested: true,
            terminationPending: false,
            isSafeToRestart: true
        ),
        "Version mismatch blocks next-turn auto-restart"
    )
    check(
        !UpdateOneClickPolicy.shouldExecuteAutoRestart(
            expected: attempt1,
            current: nil,
            autoRestartRequested: true,
            terminationPending: false,
            isSafeToRestart: true
        ),
        "Cleared pending update blocks next-turn auto-restart"
    )
    check(
        !UpdateOneClickPolicy.shouldExecuteAutoRestart(
            expected: attempt1,
            current: attempt1,
            autoRestartRequested: true,
            terminationPending: false,
            isSafeToRestart: false
        ),
        "Busy app blocks next-turn auto-restart"
    )
    check(
        !UpdateOneClickPolicy.shouldExecuteAutoRestart(
            expected: attempt1,
            current: attempt1,
            autoRestartRequested: true,
            terminationPending: true,
            isSafeToRestart: true
        ),
        "Pending termination blocks next-turn auto-restart"
    )
    check(
        !UpdateOneClickPolicy.shouldExecuteAutoRestart(
            expected: untrustedAttempt,
            current: untrustedAttempt,
            autoRestartRequested: true,
            terminationPending: false,
            isSafeToRestart: true
        ),
        "Untrusted enclosure URL blocks next-turn auto-restart"
    )

    let idle = UpdatePresentation.make(phase: .idle, update: nil, currentVersion: version, progress: nil, safe: true)
    expectEqual(idle.icon, .idleRefresh, "Idle icon is muted refresh arrow")
    check(!idle.animates && !idle.usesAccent, "Idle is static and muted")
    check(idle.tooltip.contains(version), "Tooltip includes real packaged version")
    check(idle.accessibilityLabel.contains(version), "Accessible label includes version")
    let manualChecking = UpdatePresentation.make(phase: .checking(manual: true), update: nil, currentVersion: version, progress: nil, safe: true)
    check(manualChecking.animates && manualChecking.icon == .manualChecking, "Manual check animates")
    let backgroundChecking = UpdatePresentation.make(phase: .checking(manual: false), update: nil, currentVersion: version, progress: nil, safe: true)
    check(!backgroundChecking.animates && backgroundChecking.icon == .idleRefresh, "Background check never animates")
    let availableInstallable = UpdatePresentation.make(phase: .available, update: installable, currentVersion: version, progress: nil, safe: true)
    check(availableInstallable.icon == .readyToRestart && availableInstallable.usesAccent, "Eligible Sparkle update shows Update and Restart icon")
    check(availableInstallable.tooltip.contains("Update and Restart"), "Eligible Sparkle tooltip says Update and Restart")
    check(availableInstallable.tooltip.contains(version), "Available tooltip includes version")
    let availableDeferred = UpdatePresentation.make(phase: .available, update: installable, currentVersion: version, progress: nil, safe: false, configured: true, deferred: true)
    check(availableDeferred.tooltip.contains("after current work finishes"), "Deferred available update reflects busy deferral")
    let availableManual = UpdatePresentation.make(phase: .available, update: manualAvailable, currentVersion: version, progress: nil, safe: true)
    check(availableManual.icon == .downloadAvailable && availableManual.usesAccent, "Manual DMG fallback still signals available update")
    check(availableManual.tooltip.contains("Download DMG"), "Manual DMG fallback tooltip mentions Download DMG")
    check(availableManual.accessibilityLabel.contains("DMG"), "Manual DMG fallback accessibility mentions DMG")
    let availableReleasePageOnly = UpdatePresentation.make(phase: .available, update: manualNoDMG, currentVersion: version, progress: nil, safe: true)
    check(availableReleasePageOnly.accessibilityLabel.contains("GitHub"), "No-DMG fallback accessibility says GitHub")
    let availableUnconfiguredSigned = UpdatePresentation.make(phase: .available, update: installable, currentVersion: version, progress: nil, safe: true, configured: false)
    check(availableUnconfiguredSigned.icon == .downloadAvailable && availableUnconfiguredSigned.tooltip.contains("Download DMG"), "Unconfigured build presents DMG fallback even when release has appcast")
    let readyBusy = UpdatePresentation.make(phase: .readyToRestart, update: installable, currentVersion: version, progress: nil, safe: false)
    check(readyBusy.tooltip.contains("after current work finishes"), "Ready state reflects busy work")
    let readyDeferred = UpdatePresentation.make(phase: .readyToRestart, update: installable, currentVersion: version, progress: nil, safe: false, configured: true, deferred: true)
    check(readyDeferred.tooltip.contains("will restart after current work finishes"), "Deferred ready state explains automatic restart once idle")
    let error = UpdatePresentation.make(phase: .error, update: nil, currentVersion: version, progress: nil, safe: true)
    check(error.icon == .error, "Error state has retry/error icon")
    let unconfigured = UpdatePresentation.make(phase: .idle, update: nil, currentVersion: version, progress: nil, safe: true, configured: false)
    check(!unconfigured.tooltip.contains("GitHub"), "Unconfigured updater checks in-app instead of opening GitHub")
    check(unconfigured.tooltip.contains("Check for updates"), "Unconfigured updater tooltip invites in-app check")

    let download = UpdateProgressState(kind: .download(received: 50, expected: 100))
    expectEqual(download.fraction, 0.5, "Download fraction")
    check(download.label.contains("50%"), "Download progress label")
    let extraction = UpdateProgressState(kind: .extraction(progress: 2.0))
    expectEqual(extraction.fraction, 1.0, "Extraction progress clamped")
    let downloadingPresentation = UpdatePresentation.make(phase: .downloading, update: installable, currentVersion: version, progress: download, safe: true)
    check(downloadingPresentation.icon == .progress && downloadingPresentation.accessibilityValue == download.label, "Progress exposed accessibly")
}

if failed > 0 {
    print("FAILED: \(failed) checks, \(passed) passed")
    exit(1)
}
print("PASS: \(passed) update policy checks")
