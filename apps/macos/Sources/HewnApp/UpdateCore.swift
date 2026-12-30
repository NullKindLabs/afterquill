import Foundation

// MARK: - Update contract constants

enum UpdateConstants {
    static let workerBaseURL = URL(string: "https://nullkindlabs.nullkindlabs-team.workers.dev/api/afterquill/")!
    static let officialReleasesPageURL = URL(string: "https://github.com/NullKindLabs/afterquill/releases")!
    static let githubReleasesAPIURL = URL(string: "https://api.github.com/repos/NullKindLabs/afterquill/releases?per_page=30")!

    static let repositoryOwner = "NullKindLabs"
    static let repositoryName = "afterquill"
    static let githubHost = "github.com"
    static let githubAPIHost = "api.github.com"

    /// Worker cache is 300 seconds; scheduled background checks are also every five minutes.
    static let backgroundCheckInterval: TimeInterval = 300
    /// GitHub API fallback is intentionally conservative and revalidates at most every 15 minutes.
    static let githubFallbackInterval: TimeInterval = 900
    /// Cap retry backoff after network or HTTP failures at one hour.
    static let maximumBackoffInterval: TimeInterval = 3_600
}

struct UpdateEndpoints: Equatable, Sendable {
    let workerBaseURL: URL
    let officialReleasesPageURL: URL
    let githubReleasesAPIURL: URL

    static let standard = UpdateEndpoints(
        workerBaseURL: UpdateConstants.workerBaseURL,
        officialReleasesPageURL: UpdateConstants.officialReleasesPageURL,
        githubReleasesAPIURL: UpdateConstants.githubReleasesAPIURL
    )

    var workerReleaseURL: URL {
        workerBaseURL.appendingPathComponent("release.json")
    }

    var workerAppcastURL: URL {
        workerBaseURL.appendingPathComponent("appcast.xml")
    }

    var workerLatestURL: URL {
        workerBaseURL.appendingPathComponent("latest.json")
    }
}

// MARK: - Version parsing and ordering

/// SemVer 2.0.0 parsing and precedence, including numeric prerelease identifiers.
/// Sparkle's built-in standard comparator stops parsing at `-`, which makes
/// `0.1.0-alpha.3` and `0.1.0-alpha.15` compare equal. The updater uses this
/// comparator both for its own metadata planning and for Sparkle's update selection.
struct SemanticVersion: Equatable, Hashable, Comparable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: [String]
    let buildMetadata: [String]

    var description: String {
        var value = "\(major).\(minor).\(patch)"
        if !prerelease.isEmpty {
            value += "-" + prerelease.joined(separator: ".")
        }
        if !buildMetadata.isEmpty {
            value += "+" + buildMetadata.joined(separator: ".")
        }
        return value
    }

    var hasPrerelease: Bool { !prerelease.isEmpty }

    init?(_ raw: String) {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("v") || value.hasPrefix("V") {
            value.removeFirst()
        }
        guard !value.isEmpty else { return nil }

        var buildParts: [String] = []
        if let plus = value.firstIndex(of: "+") {
            let build = String(value[value.index(after: plus)...])
            value = String(value[..<plus])
            guard !build.isEmpty else { return nil }
            buildParts = build.components(separatedBy: ".")
            guard buildParts.allSatisfy({ Self.isValidIdentifier($0) }) else { return nil }
        }

        var prereleaseParts: [String] = []
        if let dash = value.firstIndex(of: "-") {
            let pre = String(value[value.index(after: dash)...])
            value = String(value[..<dash])
            guard !pre.isEmpty else { return nil }
            prereleaseParts = pre.components(separatedBy: ".")
            guard prereleaseParts.allSatisfy({ part in
                guard Self.isValidIdentifier(part) else { return false }
                if Self.isNumericIdentifier(part), part.count > 1, part.hasPrefix("0") {
                    return false
                }
                return true
            }) else { return nil }
        }

        let core = value.components(separatedBy: ".")
        guard core.count == 3 else { return nil }
        guard let major = Self.parseCoreComponent(core[0]),
              let minor = Self.parseCoreComponent(core[1]),
              let patch = Self.parseCoreComponent(core[2]) else {
            return nil
        }

        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prereleaseParts
        self.buildMetadata = buildParts
    }

    /// macOS versions in appcasts use two or three components (for example `13.0`).
    static func parseSystemVersion(_ raw: String) -> SemanticVersion? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.components(separatedBy: ".")
        if parts.count == 2 {
            return SemanticVersion(trimmed + ".0")
        }
        return SemanticVersion(trimmed)
    }

    private static func parseCoreComponent(_ value: String) -> Int? {
        guard !value.isEmpty,
              value.allSatisfy({ $0.isASCII && $0.isNumber }),
              value == "0" || !value.hasPrefix("0"),
              let number = Int(value) else {
            return nil
        }
        return number
    }

    private static func isValidIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45
        }
    }

    private static func isNumericIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { (48...57).contains($0) }
    }

    func compare(_ other: SemanticVersion) -> ComparisonResult {
        if major != other.major {
            return major < other.major ? .orderedAscending : .orderedDescending
        }
        if minor != other.minor {
            return minor < other.minor ? .orderedAscending : .orderedDescending
        }
        if patch != other.patch {
            return patch < other.patch ? .orderedAscending : .orderedDescending
        }
        if prerelease.isEmpty && other.prerelease.isEmpty { return .orderedSame }
        if prerelease.isEmpty { return .orderedDescending }
        if other.prerelease.isEmpty { return .orderedAscending }

        let count = min(prerelease.count, other.prerelease.count)
        for index in 0..<count {
            let lhs = prerelease[index]
            let rhs = other.prerelease[index]
            let lhsNumeric = Self.isNumericIdentifier(lhs)
            let rhsNumeric = Self.isNumericIdentifier(rhs)
            if lhsNumeric && rhsNumeric {
                let result = Self.compareNumericStrings(lhs, rhs)
                if result != .orderedSame { return result }
            } else if lhsNumeric {
                return .orderedAscending
            } else if rhsNumeric {
                return .orderedDescending
            } else if lhs != rhs {
                return lhs < rhs ? .orderedAscending : .orderedDescending
            }
        }
        if prerelease.count == other.prerelease.count { return .orderedSame }
        return prerelease.count < other.prerelease.count ? .orderedAscending : .orderedDescending
    }

    private static func compareNumericStrings(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = lhs.drop(while: { $0 == "0" })
        let right = rhs.drop(while: { $0 == "0" })
        let leftValue = left.isEmpty ? "0" : String(left)
        let rightValue = right.isEmpty ? "0" : String(right)
        if leftValue.count != rightValue.count {
            return leftValue.count < rightValue.count ? .orderedAscending : .orderedDescending
        }
        if leftValue == rightValue { return .orderedSame }
        return leftValue < rightValue ? .orderedAscending : .orderedDescending
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        lhs.compare(rhs) == .orderedAscending
    }

    static func == (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        lhs.major == rhs.major
            && lhs.minor == rhs.minor
            && lhs.patch == rhs.patch
            && lhs.prerelease == rhs.prerelease
            && lhs.buildMetadata == rhs.buildMetadata
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(major)
        hasher.combine(minor)
        hasher.combine(patch)
        hasher.combine(prerelease)
        hasher.combine(buildMetadata)
    }
}

/// C bridge used by the Objective-C Sparkle adapter so both SwiftUI planning and
/// Sparkle's `SUVersionComparison` share one SemVer implementation.
/// Returns -1 when lhs < rhs, 0 when equal precedence, 1 when lhs > rhs.
@_cdecl("hewn_compare_versions")
public func hewnCompareVersions(_ lhs: UnsafePointer<CChar>?, _ rhs: UnsafePointer<CChar>?) -> Int32 {
    let left = lhs.map { String(cString: $0) } ?? ""
    let right = rhs.map { String(cString: $0) } ?? ""
    guard let leftVersion = SemanticVersion(left),
          let rightVersion = SemanticVersion(right) else {
        if left == right { return 0 }
        return left < right ? -1 : 1
    }
    switch leftVersion.compare(rightVersion) {
    case .orderedAscending: return -1
    case .orderedDescending: return 1
    case .orderedSame: return 0
    }
}

struct PackagedVersion: Equatable, Sendable {
    let fullVersion: String
    let shortVersion: String?

    var semanticVersion: SemanticVersion? { SemanticVersion(fullVersion) }
    var displayVersion: String { fullVersion }

    static func resolve(
        shortVersion: String?,
        buildVersion: String?,
        fallback: String = "0.1.0"
    ) -> PackagedVersion {
        let short = normalized(shortVersion)
        let build = normalized(buildVersion)
        let fallbackValue = normalized(fallback) ?? "0.1.0"

        let chosen: String
        if let build, let parsed = SemanticVersion(build), parsed.hasPrerelease {
            chosen = build
        } else if let short, let parsed = SemanticVersion(short), parsed.hasPrerelease {
            chosen = short
        } else if let build, SemanticVersion(build) != nil {
            chosen = build
        } else if let short, SemanticVersion(short) != nil {
            chosen = short
        } else if let build {
            chosen = build
        } else if let short {
            chosen = short
        } else {
            chosen = fallbackValue
        }

        return PackagedVersion(fullVersion: chosen, shortVersion: short)
    }

    static func resolve(infoDictionary: [String: Any]) -> PackagedVersion {
        resolve(
            shortVersion: infoDictionary["CFBundleShortVersionString"] as? String,
            buildVersion: infoDictionary["CFBundleVersion"] as? String
        )
    }

    private static func normalized(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if value.hasPrefix("v") || value.hasPrefix("V") {
            value.removeFirst()
        }
        return value.isEmpty ? nil : value
    }
}

// MARK: - Trusted GitHub sources

enum TrustedUpdateSource {
    static let officialReleasesPageURL = UpdateConstants.officialReleasesPageURL

    static func releasePageURL(tag: String) -> URL? {
        guard isValidTagComponent(tag) else { return nil }
        return URL(string: "https://\(UpdateConstants.githubHost)/\(UpdateConstants.repositoryOwner)/\(UpdateConstants.repositoryName)/releases/tag/\(tag)")
    }

    static func expectedMacZipName(version: String) -> String {
        "Afterquill_\(version)_aarch64.app.zip"
    }

    static func expectedMacDMGName(version: String) -> String {
        "Afterquill_\(version)_aarch64.dmg"
    }

    static func expectedTauriWindowsName(version: String) -> String {
        "Afterquill_\(version)_x64-setup.exe"
    }

    static func expectedTauriLinuxName(version: String) -> String {
        "Afterquill_\(version)_amd64.AppImage"
    }

    static func expectedDMGName(version: String) -> String {
        expectedMacDMGName(version: version)
    }

    static func trustedAssetURL(tag: String, assetName: String) -> URL? {
        guard isValidTagComponent(tag), isValidAssetName(assetName) else { return nil }
        return URL(string: "https://\(UpdateConstants.githubHost)/\(UpdateConstants.repositoryOwner)/\(UpdateConstants.repositoryName)/releases/download/\(tag)/\(assetName)")
    }

    static func isOfficialReleasesPage(_ url: URL) -> Bool {
        guard let components = secureComponents(url) else { return false }
        return components.path == "/\(UpdateConstants.repositoryOwner)/\(UpdateConstants.repositoryName)/releases"
    }

    static func isTrustedReleasePage(_ url: URL, tag: String? = nil) -> Bool {
        guard let components = secureComponents(url) else { return false }
        let expectedPrefix = "/\(UpdateConstants.repositoryOwner)/\(UpdateConstants.repositoryName)/releases/tag/"
        guard components.path.hasPrefix(expectedPrefix) else { return false }
        let foundTag = String(components.path.dropFirst(expectedPrefix.count))
        guard isValidTagComponent(foundTag) else { return false }
        if let tag { return foundTag == tag }
        return true
    }

    static func isTrustedAssetURL(_ url: URL, tag: String, assetName: String) -> Bool {
        guard let components = secureComponents(url),
              isValidTagComponent(tag),
              isValidAssetName(assetName) else {
            return false
        }
        let expected = "/\(UpdateConstants.repositoryOwner)/\(UpdateConstants.repositoryName)/releases/download/\(tag)/\(assetName)"
        return components.path == expected
    }

    static func isTrustedMacUpdateURL(_ url: URL, tag: String, version: String) -> Bool {
        let assetName = expectedMacZipName(version: version)
        return isTrustedAssetURL(url, tag: tag, assetName: assetName)
    }

    private static func secureComponents(_ url: URL) -> URLComponents? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        guard components.scheme?.lowercased() == "https",
              components.host?.lowercased() == UpdateConstants.githubHost,
              components.user == nil,
              components.password == nil,
              components.port == nil || components.port == 443,
              components.query == nil,
              components.fragment == nil,
              !components.path.contains("..") else {
            return nil
        }
        return components
    }

    private static func isValidTagComponent(_ tag: String) -> Bool {
        guard !tag.isEmpty,
              tag.utf8.allSatisfy({ byte in
                  (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 46
              }) else {
            return false
        }
        return true
    }

    private static func isValidAssetName(_ name: String) -> Bool {
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains("\\"),
              name != ".",
              name != "..",
              name.utf8.allSatisfy({ byte in
                  byte >= 33 && byte <= 126 && byte != 47 && byte != 92
              }) else {
            return false
        }
        return true
    }
}

// MARK: - Failure and update values

enum UpdateFailure: Error, Equatable, Sendable {
    case network
    case offline
    case timedOut
    case httpStatus(Int)
    case rateLimited
    case invalidResponse
    case untrustedSource
    case invalidAppcast

    var isNetworkError: Bool {
        switch self {
        case .network, .offline, .timedOut, .rateLimited:
            return true
        case .httpStatus, .invalidResponse, .untrustedSource, .invalidAppcast:
            return false
        }
    }

    var message: String {
        switch self {
        case .network:
            return "Could not reach the update service."
        case .offline:
            return "You appear to be offline. Afterquill will try again when the network is available."
        case .timedOut:
            return "The update service timed out. Try again in a moment."
        case .httpStatus(let code):
            return "The update service returned an error (\(code)). Try again in a moment."
        case .rateLimited:
            return "The update service is busy right now. Try again later."
        case .invalidResponse:
            return "The update service returned an unexpected response."
        case .untrustedSource:
            return "The update source could not be verified. Open the official release page instead."
        case .invalidAppcast:
            return "The signed update manifest could not be read. Open the official release page instead."
        }
    }
}

enum UpdateKeyValidation {
    static func isValidSparklePublicKey(_ key: String?) -> Bool {
        guard let key else { return false }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = Data(base64Encoded: trimmed, options: []) else {
            return false
        }
        return data.count == 32
    }

    static func isValidEdSignature(_ signature: String?) -> Bool {
        guard let signature else { return false }
        let trimmed = signature.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = Data(base64Encoded: trimmed, options: []) else {
            return false
        }
        return data.count == 64
    }
}

struct AvailableUpdate: Equatable, Sendable {
    let version: String
    let tag: String
    let notes: String
    let releasePageURL: URL
    let assetName: String
    let dmgURL: URL?
    let enclosureURL: URL?
    let appcastFeedURL: URL?
    let edSignaturePresent: Bool

    init(
        version: String,
        tag: String,
        notes: String,
        releasePageURL: URL,
        assetName: String,
        dmgURL: URL? = nil,
        enclosureURL: URL?,
        appcastFeedURL: URL?,
        edSignaturePresent: Bool
    ) {
        self.version = version
        self.tag = tag
        self.notes = notes
        self.releasePageURL = releasePageURL
        self.assetName = assetName
        self.dmgURL = dmgURL
        self.enclosureURL = enclosureURL
        self.appcastFeedURL = appcastFeedURL
        self.edSignaturePresent = edSignaturePresent
    }

    var isInstallable: Bool {
        enclosureURL != nil && appcastFeedURL != nil && edSignaturePresent
    }

    var validatedDMGURL: URL? {
        guard let dmgURL else { return nil }
        let expectedName = TrustedUpdateSource.expectedMacDMGName(version: version)
        return TrustedUpdateSource.isTrustedAssetURL(dmgURL, tag: tag, assetName: expectedName)
            ? dmgURL
            : nil
    }

    var hasValidatedDMG: Bool {
        validatedDMGURL != nil
    }

    func canInstallWithSparkle(updaterAvailable: Bool) -> Bool {
        updaterAvailable && isInstallable
    }
}

enum UpdateAvailableAction: Equatable, Sendable {
    case sparkleUpdateAndRestart
    case downloadDMG(URL)
    case openReleasePage(URL)
}

enum UpdateActionPolicy {
    static func primaryAction(
        for update: AvailableUpdate,
        updaterAvailable: Bool
    ) -> UpdateAvailableAction {
        if update.canInstallWithSparkle(updaterAvailable: updaterAvailable) {
            return .sparkleUpdateAndRestart
        }
        if let dmgURL = update.validatedDMGURL {
            return .downloadDMG(dmgURL)
        }
        return .openReleasePage(update.releasePageURL)
    }

    static func showsUpdateAndRestartAffordance(
        phase: UpdatePhase,
        update: AvailableUpdate?,
        updaterAvailable: Bool
    ) -> Bool {
        switch phase {
        case .available:
            guard let update else { return false }
            return update.canInstallWithSparkle(updaterAvailable: updaterAvailable)
        case .readyToRestart:
            return updaterAvailable && update != nil
        case .idle, .checking, .upToDate, .downloading, .extracting, .installing, .error:
            return false
        }
    }
}

enum UpdateReadyDecision: Equatable, Sendable {
    case installNow
    case deferUntilIdle
    case waitForUserRestart
}

struct InstallAttemptIdentity: Equatable, Sendable {
    let attemptID: UInt64
    let version: String
    let tag: String
    let enclosureURL: URL
}

enum UpdateSparkleStartDecision: Equatable, Sendable {
    case startNow
    case retryLater
    case failBusy
}

enum UpdateSparkleStartPolicy {
    static let maxBusyRetries = 5

    static func decision(
        canCheckForUpdates: Bool,
        isUpdateSessionActive: Bool,
        busyRetries: Int,
        maxBusyRetries: Int = maxBusyRetries
    ) -> UpdateSparkleStartDecision {
        guard !isUpdateSessionActive else {
            return .retryLater
        }
        if canCheckForUpdates {
            return .startNow
        }
        return busyRetries < maxBusyRetries ? .retryLater : .failBusy
    }
}

enum UpdateOneClickPolicy {
    static func decisionOnPrepared(
        autoRestartRequested: Bool,
        terminationPending: Bool,
        isSafeToRestart: Bool
    ) -> UpdateReadyDecision {
        guard autoRestartRequested, !terminationPending else {
            return .waitForUserRestart
        }
        return isSafeToRestart ? .installNow : .deferUntilIdle
    }

    static func shouldResumeDeferred(
        deferredWaitingForIdle: Bool,
        terminationPending: Bool,
        isSafeToRestart: Bool
    ) -> Bool {
        deferredWaitingForIdle && !terminationPending && isSafeToRestart
    }

    static func shouldExecuteAutoRestart(
        expected: InstallAttemptIdentity,
        current: InstallAttemptIdentity?,
        autoRestartRequested: Bool,
        terminationPending: Bool,
        isSafeToRestart: Bool
    ) -> Bool {
        guard autoRestartRequested,
              !terminationPending,
              isSafeToRestart,
              let current else {
            return false
        }
        return expected == current
            && TrustedUpdateSource.isTrustedAssetURL(
                current.enclosureURL,
                tag: current.tag,
                assetName: TrustedUpdateSource.expectedMacZipName(version: current.version)
            )
    }
}

enum UpdateCheckOutcome: Equatable, Sendable {
    case upToDate
    case available(AvailableUpdate)
}

struct UpdateConfiguration: Equatable, Sendable {
    let endpoints: UpdateEndpoints
    let currentVersion: PackagedVersion
    let sparklePublicKey: String?

    init(
        endpoints: UpdateEndpoints = .standard,
        currentVersion: PackagedVersion,
        sparklePublicKey: String?
    ) {
        self.endpoints = endpoints
        self.currentVersion = currentVersion
        self.sparklePublicKey = sparklePublicKey
    }

    var isSparkleConfigured: Bool {
        UpdateKeyValidation.isValidSparklePublicKey(sparklePublicKey)
    }

    var currentMacOSVersion: SemanticVersion? {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return SemanticVersion.parseSystemVersion("\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
    }
}

// MARK: - GitHub release decoding and validation

struct GitHubReleaseAsset: Codable, Equatable, Sendable {
    let name: String
    let browserDownloadURL: String

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
    }
}

struct GitHubRelease: Codable, Equatable, Sendable {
    let tagName: String
    let htmlURL: String
    let body: String?
    let assets: [GitHubReleaseAsset]?
    let draft: Bool?
    let prerelease: Bool?
    let publishedAt: String?

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case body
        case assets
        case draft
        case prerelease
        case publishedAt = "published_at"
    }

    func trustedAsset(named name: String, tag: String) -> GitHubReleaseAsset? {
        assets?.first { asset in
            guard asset.name == name,
                  let url = URL(string: asset.browserDownloadURL) else {
                return false
            }
            return TrustedUpdateSource.isTrustedAssetURL(url, tag: tag, assetName: name)
        }
    }
}

struct ValidatedRelease: Equatable, Sendable {
    let release: GitHubRelease
    let tag: String
    let version: SemanticVersion
    let versionString: String
    let releasePageURL: URL

    func trustedAsset(named name: String) -> GitHubReleaseAsset? {
        release.trustedAsset(named: name, tag: tag)
    }

    func hasTrustedAsset(named name: String) -> Bool {
        trustedAsset(named: name) != nil
    }

    func trustedAssetURL(named name: String) -> URL? {
        guard let asset = trustedAsset(named: name) else { return nil }
        return URL(string: asset.browserDownloadURL)
    }
}

enum UpdateReleaseValidator {
    static func validate(_ release: GitHubRelease) throws -> ValidatedRelease {
        if release.draft == true {
            throw UpdateFailure.invalidResponse
        }
        guard release.tagName.hasPrefix("v") else {
            throw UpdateFailure.untrustedSource
        }
        let tag = release.tagName
        let versionText = String(tag.dropFirst())
        guard let version = SemanticVersion(versionText),
              version.description == versionText else {
            throw UpdateFailure.untrustedSource
        }
        guard let pageURL = URL(string: release.htmlURL),
              TrustedUpdateSource.isTrustedReleasePage(pageURL, tag: tag) else {
            throw UpdateFailure.untrustedSource
        }
        if let assets = release.assets {
            for asset in assets {
                guard let url = URL(string: asset.browserDownloadURL),
                      TrustedUpdateSource.isTrustedAssetURL(url, tag: tag, assetName: asset.name) else {
                    // An untrusted URL in the release payload must never be followed.
                    throw UpdateFailure.untrustedSource
                }
            }
        }
        return ValidatedRelease(
            release: release,
            tag: tag,
            version: version,
            versionString: versionText,
            releasePageURL: pageURL
        )
    }

    static func latest(in releases: [GitHubRelease]) throws -> ValidatedRelease? {
        let published = releases.filter { $0.draft != true }.compactMap { release -> (GitHubRelease, SemanticVersion, String)? in
            guard release.tagName.hasPrefix("v") else { return nil }
            let versionText = String(release.tagName.dropFirst())
            guard let version = SemanticVersion(versionText),
                  version.description == versionText else {
                return nil
            }
            return (release, version, release.publishedAt ?? "")
        }
        guard let newest = published.max(by: { lhs, rhs in
            let comparison = lhs.1.compare(rhs.1)
            if comparison == .orderedSame {
                return lhs.2 < rhs.2
            }
            return comparison == .orderedAscending
        }) else {
            return nil
        }
        return try validate(newest.0)
    }
}

// MARK: - Sparkle appcast parsing and validation

struct AppcastItem: Equatable, Sendable {
    var version: String = ""
    var shortVersionString: String?
    var enclosureURLString: String?
    var edSignature: String?
    var minimumSystemVersion: String?
    var itemDescription: String?
}

struct AppcastDocument: Equatable, Sendable {
    let items: [AppcastItem]
}

/// Small dependency-free XML reader for the simple Sparkle RSS shape.
/// Avoiding FoundationXML on Linux keeps portable update tests linkable with
/// only Foundation, while Sparkle performs the real signed-feed verification.
private struct AppcastXMLScanner {
    private let characters: [Character]
    private var index = 0

    init(text: String) {
        self.characters = Array(text)
    }

    mutating func parseItems() throws -> [AppcastItem] {
        var items: [AppcastItem] = []
        var currentItem: AppcastItem?
        var currentElement: String?
        var textBuffer = ""

        while index < characters.count {
            let character = characters[index]
            if character != "<" {
                if currentElement != nil {
                    textBuffer.append(character)
                }
                index += 1
                continue
            }

            if matches("<!--") {
                try skip(until: "-->")
                continue
            }
            if matches("<?") {
                try skip(until: "?>")
                continue
            }
            if matches("<![CDATA[") {
                index += 9
                let start = index
                while index < characters.count, !matches("]]>") {
                    index += 1
                }
                guard index < characters.count else { throw UpdateFailure.invalidAppcast }
                if currentElement != nil {
                    textBuffer.append(contentsOf: characters[start..<index])
                }
                index += 3
                continue
            }
            if matches("</") {
                index += 2
                let name = try readName()
                skipWhitespace()
                guard consume(">") else { throw UpdateFailure.invalidAppcast }
                let local = Self.localName(name)
                if local == "item" {
                    guard var item = currentItem else { throw UpdateFailure.invalidAppcast }
                    item.version = item.version.trimmingCharacters(in: .whitespacesAndNewlines)
                    item.shortVersionString = item.shortVersionString?.trimmingCharacters(in: .whitespacesAndNewlines)
                    item.edSignature = item.edSignature?.trimmingCharacters(in: .whitespacesAndNewlines)
                    item.minimumSystemVersion = item.minimumSystemVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
                    item.itemDescription = item.itemDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
                    items.append(item)
                    currentItem = nil
                    currentElement = nil
                    textBuffer = ""
                } else if currentElement == local, var item = currentItem {
                    let value = Self.decodeEntities(textBuffer)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    switch local {
                    case "version":
                        if !value.isEmpty { item.version = value }
                    case "shortversionstring":
                        if !value.isEmpty { item.shortVersionString = value }
                    case "minimumsystemversion":
                        if !value.isEmpty { item.minimumSystemVersion = value }
                    case "description":
                        if !value.isEmpty { item.itemDescription = value }
                    default:
                        break
                    }
                    currentItem = item
                    currentElement = nil
                    textBuffer = ""
                }
                continue
            }

            index += 1
            let name = try readName()
            var attributes: [String: String] = [:]
            var selfClosing = false
            while true {
                skipWhitespace()
                guard index < characters.count else { throw UpdateFailure.invalidAppcast }
                if consume(">") {
                    break
                }
                if consume("/>") {
                    selfClosing = true
                    break
                }
                let attributeName = try readAttributeName()
                skipWhitespace()
                guard consume("=") else { throw UpdateFailure.invalidAppcast }
                skipWhitespace()
                guard index < characters.count,
                      characters[index] == "\"" || characters[index] == "'" else {
                    throw UpdateFailure.invalidAppcast
                }
                let quote = characters[index]
                index += 1
                let start = index
                while index < characters.count, characters[index] != quote {
                    index += 1
                }
                guard index < characters.count else { throw UpdateFailure.invalidAppcast }
                let rawValue = String(characters[start..<index])
                index += 1
                attributes[Self.localName(attributeName)] = Self.decodeEntities(rawValue)
            }

            let local = Self.localName(name)
            if local == "item" {
                if currentItem != nil { throw UpdateFailure.invalidAppcast }
                currentItem = AppcastItem()
            } else if var item = currentItem {
                if local == "enclosure" {
                    if let value = attributes["url"] { item.enclosureURLString = value }
                    if let value = attributes["edsignature"] { item.edSignature = value }
                    if let value = attributes["version"], !value.isEmpty { item.version = value }
                    if let value = attributes["shortversionstring"], !value.isEmpty {
                        item.shortVersionString = value
                    }
                    if let value = attributes["minimumsystemversion"], !value.isEmpty {
                        item.minimumSystemVersion = value
                    }
                    currentItem = item
                } else if ["version", "shortversionstring", "minimumsystemversion", "description"].contains(local),
                          !selfClosing {
                    currentElement = local
                    textBuffer = ""
                }
            }
        }

        guard currentItem == nil else { throw UpdateFailure.invalidAppcast }
        return items
    }

    private static func localName(_ name: String) -> String {
        guard let colon = name.lastIndex(of: ":") else { return name.lowercased() }
        return String(name[name.index(after: colon)...]).lowercased()
    }

    private mutating func skipWhitespace() {
        while index < characters.count, characters[index].isWhitespace {
            index += 1
        }
    }

    private func matches(_ prefix: String) -> Bool {
        let prefixCharacters = Array(prefix)
        guard index + prefixCharacters.count <= characters.count else { return false }
        for offset in 0..<prefixCharacters.count where characters[index + offset] != prefixCharacters[offset] {
            return false
        }
        return true
    }

    private mutating func consume(_ token: String) -> Bool {
        guard matches(token) else { return false }
        index += token.count
        return true
    }

    private mutating func skip(until terminator: String) throws {
        while index < characters.count {
            if matches(terminator) {
                index += terminator.count
                return
            }
            index += 1
        }
        throw UpdateFailure.invalidAppcast
    }

    private mutating func readName() throws -> String {
        let start = index
        while index < characters.count {
            let character = characters[index]
            if character.isWhitespace || character == ">" || character == "/" || character == "<" {
                break
            }
            index += 1
        }
        guard index > start else { throw UpdateFailure.invalidAppcast }
        return String(characters[start..<index])
    }

    private mutating func readAttributeName() throws -> String {
        let start = index
        while index < characters.count {
            let character = characters[index]
            if character.isWhitespace || character == "=" || character == ">" || character == "/" {
                break
            }
            index += 1
        }
        guard index > start else { throw UpdateFailure.invalidAppcast }
        return String(characters[start..<index])
    }

    private static func decodeEntities(_ value: String) -> String {
        guard value.contains("&") else { return value }
        var result = ""
        var index = value.startIndex
        while index < value.endIndex {
            if value[index] == "&", let semicolon = value[index...].firstIndex(of: ";") {
                let entity = String(value[value.index(after: index)..<semicolon])
                if let replacement = decodeEntity(entity) {
                    result += replacement
                    index = value.index(after: semicolon)
                    continue
                }
            }
            result.append(value[index])
            index = value.index(after: index)
        }
        return result
    }

    private static func decodeEntity(_ entity: String) -> String? {
        switch entity {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        default:
            if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                return UInt32(entity.dropFirst(2), radix: 16).flatMap(UnicodeScalar.init).map(String.init)
            }
            if entity.hasPrefix("#") {
                return UInt32(entity.dropFirst(), radix: 10).flatMap(UnicodeScalar.init).map(String.init)
            }
            return nil
        }
    }
}

struct AppcastFeedSignature: Equatable, Sendable {
    let edSignature: String
    let contentLength: Int
}

enum AppcastParser {
    /// Sparkle 2.11's signed-feed block is structurally validated here; the
    /// Ed25519 verification is done again by Sparkle before using the feed.
    static func validateSignedFeed(data: Data) throws -> AppcastFeedSignature {
        let prefix = Data("<!-- sparkle-signatures:\n".utf8)
        let suffix = Data("-->".utf8)
        guard let prefixRange = data.range(of: prefix, options: .backwards) else {
            throw UpdateFailure.invalidAppcast
        }
        let content = data.subdata(in: 0..<prefixRange.lowerBound)
        guard let suffixRange = data.range(of: suffix, options: [], in: prefixRange.upperBound..<data.count) else {
            throw UpdateFailure.invalidAppcast
        }
        let blockData = data.subdata(in: prefixRange.upperBound..<suffixRange.lowerBound)
        guard let block = String(data: blockData, encoding: .utf8) else {
            throw UpdateFailure.invalidAppcast
        }
        var signature: String?
        var length: Int?
        for line in block.components(separatedBy: .newlines) {
            if line.hasPrefix("edSignature:") {
                signature = String(line.dropFirst("edSignature:".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else if line.hasPrefix("length:") {
                let value = String(line.dropFirst("length:".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                length = Int(value)
            }
        }
        guard let signature,
              UpdateKeyValidation.isValidEdSignature(signature),
              let length,
              length == content.count else {
            throw UpdateFailure.invalidAppcast
        }
        return AppcastFeedSignature(edSignature: signature, contentLength: length)
    }

    static func parse(data: Data) throws -> AppcastDocument {
        _ = try validateSignedFeed(data: data)
        guard let text = String(data: data, encoding: .utf8),
              text.range(of: "<rss", options: .caseInsensitive) != nil,
              text.range(of: "</rss>", options: .caseInsensitive) != nil else {
            throw UpdateFailure.invalidAppcast
        }
        var scanner = AppcastXMLScanner(text: text)
        let items = try scanner.parseItems()
        return AppcastDocument(items: items)
    }
}

struct SelectedAppcastItem: Equatable, Sendable {
    let item: AppcastItem
    let version: SemanticVersion
    let enclosureURL: URL
    let edSignature: String
}

enum AppcastValidator {
    static func selectInstallableItem(
        from document: AppcastDocument,
        release: ValidatedRelease,
        currentMacOSVersion: SemanticVersion? = nil
    ) -> SelectedAppcastItem? {
        let expectedAssetName = TrustedUpdateSource.expectedMacZipName(version: release.versionString)
        guard let releaseAsset = release.trustedAsset(named: expectedAssetName),
              let releaseAssetURL = URL(string: releaseAsset.browserDownloadURL),
              TrustedUpdateSource.isTrustedAssetURL(releaseAssetURL, tag: release.tag, assetName: expectedAssetName) else {
            return nil
        }

        for item in document.items {
            guard let version = SemanticVersion(item.version),
                  version.compare(release.version) == .orderedSame,
                  let enclosureString = item.enclosureURLString,
                  let enclosureURL = URL(string: enclosureString),
                  TrustedUpdateSource.isTrustedAssetURL(enclosureURL, tag: release.tag, assetName: expectedAssetName),
                  enclosureURL.absoluteString == releaseAssetURL.absoluteString,
                  UpdateKeyValidation.isValidEdSignature(item.edSignature) else {
                continue
            }
            if let minimum = item.minimumSystemVersion,
               let minimumVersion = SemanticVersion.parseSystemVersion(minimum),
               let current = currentMacOSVersion,
               current < minimumVersion {
                continue
            }
            guard let signature = item.edSignature?.trimmingCharacters(in: .whitespacesAndNewlines) else { continue }
            return SelectedAppcastItem(item: item, version: version, enclosureURL: enclosureURL, edSignature: signature)
        }
        return nil
    }
}

// MARK: - Release notes and update planning

enum UpdateNotes {
    static func plainNotes(from body: String?) -> String {
        guard let body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "No release notes were provided."
        }
        var text = body.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        // Markdown images and links become readable plain text.
        text = replacingRegex(text, pattern: #"!\[([^\]]*)\]\([^)]+\)"#, with: "")
        text = replacingRegex(text, pattern: #"\[([^\]]+)\]\(([^)]+)\)"#, with: "$1 ($2)")
        text = replacingRegex(text, pattern: #"<[^>]+>"#, with: "")
        text = replacingRegex(text, pattern: #"`{1,3}"#, with: "")
        text = replacingRegex(text, pattern: #"\*\*([^*]+)\*\*"#, with: "$1")
        text = replacingRegex(text, pattern: #"__([^_]+)__"#, with: "$1")

        var lines: [String] = []
        for rawLine in text.components(separatedBy: "\n") {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") {
                let stripped = line.drop(while: { $0 == "#" })
                if stripped.first == " " {
                    line = String(stripped.dropFirst())
                }
            }
            if line.hasPrefix("- ") || line.hasPrefix("* ") {
                line = "• " + String(line.dropFirst(2))
            }
            lines.append(line)
        }
        var output = lines.joined(separator: "\n")
        output = replacingRegex(output, pattern: #"\n{3,}"#, with: "\n\n")
        output = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if output.isEmpty { return "No release notes were provided." }
        if output.count > 6_000 {
            output = String(output.prefix(6_000)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return output
    }

    private static func replacingRegex(_ input: String, pattern: String, with template: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern, options: []) else {
            return input
        }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return expression.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: template)
    }
}

enum UpdatePlanner {
    static func evaluate(
        release: ValidatedRelease,
        appcast: AppcastDocument?,
        appcastFeedURL: URL?,
        currentVersion: SemanticVersion,
        currentMacOSVersion: SemanticVersion? = nil
    ) -> UpdateCheckOutcome {
        guard release.version.compare(currentVersion) == .orderedDescending else {
            return .upToDate
        }
        let assetName = TrustedUpdateSource.expectedMacZipName(version: release.versionString)
        let dmgAssetName = TrustedUpdateSource.expectedMacDMGName(version: release.versionString)
        let dmgURL = release.trustedAssetURL(named: dmgAssetName)
        let available = AvailableUpdate(
            version: release.versionString,
            tag: release.tag,
            notes: UpdateNotes.plainNotes(from: release.release.body),
            releasePageURL: release.releasePageURL,
            assetName: assetName,
            dmgURL: dmgURL,
            enclosureURL: nil,
            appcastFeedURL: nil,
            edSignaturePresent: false
        )
        guard let appcast,
              let feedURL = appcastFeedURL,
              let selected = AppcastValidator.selectInstallableItem(
                  from: appcast,
                  release: release,
                  currentMacOSVersion: currentMacOSVersion
              ) else {
            return .available(available)
        }
        return .available(AvailableUpdate(
            version: release.versionString,
            tag: release.tag,
            notes: available.notes,
            releasePageURL: release.releasePageURL,
            assetName: assetName,
            dmgURL: dmgURL,
            enclosureURL: selected.enclosureURL,
            appcastFeedURL: feedURL,
            edSignaturePresent: true
        ))
    }
}

// MARK: - Background schedule and fallback throttle

enum UpdateCheckSchedulerOutcome: Equatable, Sendable {
    case success
    case failure(isNetworkError: Bool)
}

enum UpdateCheckTrigger: Equatable, Sendable {
    case launch
    case timer
    case wake
    case manual
}

struct BackgroundUpdateScheduler: Equatable, Sendable {
    static let baseInterval: TimeInterval = UpdateConstants.backgroundCheckInterval
    static let maximumBackoff: TimeInterval = UpdateConstants.maximumBackoffInterval

    private(set) var isInFlight = false
    private(set) var lastAttemptAt: TimeInterval?
    private(set) var lastSuccessAt: TimeInterval?
    private(set) var consecutiveFailures = 0
    private(set) var nextDueAt: TimeInterval?

    mutating func beginCheck(
        trigger: UpdateCheckTrigger,
        now: TimeInterval,
        backgroundEnabled: Bool,
        isAwake: Bool = true
    ) -> Bool {
        guard !isInFlight else { return false }
        switch trigger {
        case .manual:
            break
        case .launch:
            guard backgroundEnabled else { return false }
            if let last = lastAttemptAt, now - last < 1 {
                return false
            }
        case .timer:
            guard backgroundEnabled, isAwake else { return false }
            if let due = nextDueAt, now + 0.5 < due {
                return false
            }
        case .wake:
            guard backgroundEnabled, isAwake else { return false }
            // Wake only runs when the schedule is overdue; it never doubles an on-time timer.
            if let due = nextDueAt, now < due {
                return false
            }
        }
        isInFlight = true
        lastAttemptAt = now
        return true
    }

    mutating func complete(outcome: UpdateCheckSchedulerOutcome, now: TimeInterval) {
        isInFlight = false
        lastAttemptAt = now
        switch outcome {
        case .success:
            consecutiveFailures = 0
            lastSuccessAt = now
            nextDueAt = now + Self.baseInterval
        case .failure:
            consecutiveFailures += 1
            var delay = Self.baseInterval
            let doublings = min(consecutiveFailures, 4)
            for _ in 0..<doublings {
                delay *= 2
            }
            nextDueAt = now + min(delay, Self.maximumBackoff)
        }
    }

    mutating func cancelInFlight() {
        isInFlight = false
    }

    func delayUntilNextCheck(now: TimeInterval) -> TimeInterval? {
        guard let due = nextDueAt else { return nil }
        return max(0, due - now)
    }
}

struct GitHubFallbackState: Equatable, Sendable {
    static let minimumInterval: TimeInterval = UpdateConstants.githubFallbackInterval

    private(set) var lastAttemptAt: TimeInterval?
    private(set) var lastSuccessAt: TimeInterval?
    private(set) var etag: String?
    private(set) var lastModified: String?
    private(set) var cachedReleases: [GitHubRelease] = []

    var hasCache: Bool { lastSuccessAt != nil }

    func shouldAttemptNetwork(now: TimeInterval, manual: Bool) -> Bool {
        guard let last = lastAttemptAt else { return true }
        if now - last >= Self.minimumInterval { return true }
        // A user can retry manually when no fallback response has ever been cached.
        if manual && !hasCache { return true }
        return false
    }

    func conditionalHeaders() -> [String: String] {
        var headers: [String: String] = [:]
        if let etag, !etag.isEmpty {
            headers["If-None-Match"] = etag
        }
        if let lastModified, !lastModified.isEmpty {
            headers["If-Modified-Since"] = lastModified
        }
        return headers
    }

    mutating func recordAttempt(now: TimeInterval) {
        lastAttemptAt = now
    }

    mutating func applyNotModified(now: TimeInterval) {
        lastAttemptAt = now
        lastSuccessAt = now
    }

    mutating func applySuccess(
        releases: [GitHubRelease],
        etag: String?,
        lastModified: String?,
        now: TimeInterval
    ) {
        lastAttemptAt = now
        lastSuccessAt = now
        cachedReleases = releases
        self.etag = etag
        self.lastModified = lastModified
    }

    mutating func recordFailure(now: TimeInterval) {
        lastAttemptAt = now
    }
}

// MARK: - Safety, preferences, phases, and presentation

struct UpdateWorkState: Equatable, Sendable {
    var isRecording = false
    var isCaptureStarting = false
    var isTranscribing = false
    var isRendering = false
    var isInserting = false
    var isPipelineBusy = false
    var isRewriteRunning = false
    var isReviewActive = false
    var isInterruptedRecoveryPending = false
    var isModelOperationActive = false
    var isPromptWorkActive = false

    static let idle = UpdateWorkState()
}

enum UpdateSafetyPolicy {
    static func isSafeForUpdate(_ work: UpdateWorkState) -> Bool {
        !work.isRecording
            && !work.isCaptureStarting
            && !work.isTranscribing
            && !work.isRendering
            && !work.isInserting
            && !work.isPipelineBusy
            && !work.isRewriteRunning
            && !work.isReviewActive
            && !work.isInterruptedRecoveryPending
            && !work.isModelOperationActive
            && !work.isPromptWorkActive
    }
}

/// Explicit restart interlock held from the user's Restart action until Sparkle either
/// fails/cancels or the process terminates. It blocks new capture/work paths without
/// touching existing pipeline locks or interrupted-speech recovery data.
struct InstallInterlockState: Equatable, Sendable {
    private(set) var isEngaged = false
    private(set) var generation: UInt64 = 0

    mutating func engage() -> Bool {
        guard !isEngaged else { return false }
        isEngaged = true
        generation &+= 1
        return true
    }

    mutating func release() -> Bool {
        guard isEngaged else { return false }
        isEngaged = false
        return true
    }
}

enum InstallInterlockPolicy {
    static func canEngage(_ interlock: InstallInterlockState, work: UpdateWorkState) -> Bool {
        !interlock.isEngaged && UpdateSafetyPolicy.isSafeForUpdate(work)
    }

    static func allowsNewCapture(
        _ interlock: InstallInterlockState,
        recorderRecording: Bool,
        pipelineBusy: Bool
    ) -> Bool {
        !interlock.isEngaged && !recorderRecording && !pipelineBusy
    }

    static func allowsNewProcessing(_ interlock: InstallInterlockState) -> Bool {
        !interlock.isEngaged
    }
}

enum UpdatePreferences {
    static let backgroundChecksKey = "afterquill.update.backgroundChecks"
    static let defaultBackgroundChecks = true
    static let preferenceChangedNotification = Notification.Name("afterquill.update.preferencesChanged")

    static func isBackgroundEnabled(storedValue: Any?) -> Bool {
        guard let storedValue else { return defaultBackgroundChecks }
        if let value = storedValue as? Bool { return value }
        return defaultBackgroundChecks
    }

    static func isBackgroundEnabled(in defaults: UserDefaults) -> Bool {
        isBackgroundEnabled(storedValue: defaults.object(forKey: backgroundChecksKey))
    }

    static func setBackgroundEnabled(_ enabled: Bool, in defaults: UserDefaults) {
        defaults.set(enabled, forKey: backgroundChecksKey)
    }
}

enum UpdatePhase: Equatable, Sendable {
    case idle
    case checking(manual: Bool)
    case upToDate
    case available
    case downloading
    case extracting
    case readyToRestart
    case installing
    case error
}

struct UpdateProgressState: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case download(received: UInt64, expected: UInt64?)
        case extraction(progress: Double)
    }

    let kind: Kind

    var fraction: Double? {
        switch kind {
        case .download(let received, let expected):
            guard let expected, expected > 0 else { return nil }
            return min(1, max(0, Double(received) / Double(expected)))
        case .extraction(let progress):
            return min(1, max(0, progress))
        }
    }

    var label: String {
        switch kind {
        case .download(let received, let expected):
            if let expected, expected > 0 {
                let percent = Int((min(1, max(0, Double(received) / Double(expected)))) * 100)
                return "\(percent)% — \(Self.byteString(received)) of \(Self.byteString(expected))"
            }
            if received > 0 {
                return Self.byteString(received)
            }
            return "Starting download…"
        case .extraction(let progress):
            return "Preparing… \(Int(min(1, max(0, progress)) * 100))%"
        }
    }

    private static func byteString(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .file)
    }
}

enum UpdateIconStyle: Equatable, Sendable {
    case idleRefresh
    case manualChecking
    case downloadAvailable
    case progress
    case readyToRestart
    case error
    case upToDate
}

struct UpdatePresentation: Equatable, Sendable {
    let icon: UpdateIconStyle
    let animates: Bool
    let usesAccent: Bool
    let tooltip: String
    let accessibilityLabel: String
    let accessibilityValue: String?

    static func make(
        phase: UpdatePhase,
        update: AvailableUpdate?,
        currentVersion: String,
        progress: UpdateProgressState?,
        safe: Bool,
        configured: Bool = true,
        deferred: Bool = false
    ) -> UpdatePresentation {
        let base = "Afterquill \(currentVersion)"
        let manualHint = "Check for updates"
        func accessibility(_ text: String) -> String {
            "\(text). Afterquill version \(currentVersion)."
        }

        switch phase {
        case .idle:
            return UpdatePresentation(
                icon: .idleRefresh,
                animates: false,
                usesAccent: false,
                tooltip: "\(base) — \(manualHint)",
                accessibilityLabel: accessibility(manualHint),
                accessibilityValue: nil
            )
        case .checking(let manual):
            if manual {
                return UpdatePresentation(
                    icon: .manualChecking,
                    animates: true,
                    usesAccent: false,
                    tooltip: "\(base) — Checking for updates…",
                    accessibilityLabel: accessibility("Checking for updates"),
                    accessibilityValue: nil
                )
            }
            return UpdatePresentation(
                icon: .idleRefresh,
                animates: false,
                usesAccent: false,
                tooltip: "\(base) — \(manualHint)",
                accessibilityLabel: accessibility(manualHint),
                accessibilityValue: nil
            )
        case .upToDate:
            return UpdatePresentation(
                icon: .upToDate,
                animates: false,
                usesAccent: false,
                tooltip: "\(base) — Up to date",
                accessibilityLabel: accessibility("Up to date"),
                accessibilityValue: nil
            )
        case .available:
            let version = update?.version ?? "new version"
            if update?.canInstallWithSparkle(updaterAvailable: configured) == true {
                let tooltipText: String
                let labelText: String
                if deferred {
                    tooltipText = "\(base) — Update and Restart to \(version) after current work finishes"
                    labelText = "Update and Restart to Afterquill \(version) deferred until current work finishes"
                } else if !safe {
                    tooltipText = "\(base) — Update and Restart to \(version) after current work finishes"
                    labelText = "Update and Restart to Afterquill \(version) after current work finishes"
                } else {
                    tooltipText = "\(base) — Update and Restart to \(version)"
                    labelText = "Update and Restart to Afterquill \(version)"
                }
                return UpdatePresentation(
                    icon: .readyToRestart,
                    animates: false,
                    usesAccent: true,
                    tooltip: tooltipText,
                    accessibilityLabel: accessibility(labelText),
                    accessibilityValue: nil
                )
            }
            if update?.hasValidatedDMG == true {
                return UpdatePresentation(
                    icon: .downloadAvailable,
                    animates: false,
                    usesAccent: true,
                    tooltip: "\(base) — Afterquill \(version) available (Download DMG)",
                    accessibilityLabel: accessibility("Afterquill \(version) available. Download macOS DMG for manual install"),
                    accessibilityValue: nil
                )
            }
            return UpdatePresentation(
                icon: .downloadAvailable,
                animates: false,
                usesAccent: true,
                tooltip: "\(base) — Update \(version) available on GitHub",
                accessibilityLabel: accessibility("Afterquill \(version) available on GitHub"),
                accessibilityValue: nil
            )
        case .downloading:
            let version = update.map { " \($0.version)" } ?? ""
            let value = progress?.label
            return UpdatePresentation(
                icon: .progress,
                animates: false,
                usesAccent: true,
                tooltip: "\(base) — Downloading update\(version)\(value.map { " — \($0)" } ?? "")",
                accessibilityLabel: accessibility("Downloading update\(version)"),
                accessibilityValue: value
            )
        case .extracting:
            let version = update.map { " \($0.version)" } ?? ""
            let value = progress?.label
            return UpdatePresentation(
                icon: .progress,
                animates: false,
                usesAccent: true,
                tooltip: "\(base) — Preparing update\(version)\(value.map { " — \($0)" } ?? "")",
                accessibilityLabel: accessibility("Preparing update\(version)"),
                accessibilityValue: value
            )
        case .readyToRestart:
            let version = update?.version ?? "the update"
            let ready: String
            if deferred {
                ready = "Update \(version) ready; will restart after current work finishes"
            } else if safe {
                ready = "Update and Restart to \(version)"
            } else {
                ready = "Restart to update to \(version) after current work finishes"
            }
            return UpdatePresentation(
                icon: .readyToRestart,
                animates: false,
                usesAccent: true,
                tooltip: "\(base) — \(ready)",
                accessibilityLabel: accessibility(ready),
                accessibilityValue: nil
            )
        case .installing:
            let version = update.map { " \($0.version)" } ?? ""
            return UpdatePresentation(
                icon: .progress,
                animates: false,
                usesAccent: true,
                tooltip: "\(base) — Installing update\(version)",
                accessibilityLabel: accessibility("Installing update\(version)"),
                accessibilityValue: nil
            )
        case .error:
            return UpdatePresentation(
                icon: .error,
                animates: false,
                usesAccent: false,
                tooltip: "\(base) — Update check failed. Click to retry.",
                accessibilityLabel: accessibility("Update check failed. Retry"),
                accessibilityValue: nil
            )
        }
    }
}
