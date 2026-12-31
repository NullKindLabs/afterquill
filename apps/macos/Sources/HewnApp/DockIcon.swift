import Foundation

/// Icon choice shared by the app, the packaging tool and the Dock tile plug-in. Keep this file free
/// of AppKit and SwiftUI: the plug-in runs inside a macOS helper that other apps share.
enum DockIcon {
    static let themeKey = "afterquill.studioTheme" // Matches StudioTheme.storageKey
    static let finishKey = "afterquill.logoFinish" // Matches LogoFinish.key
    static let themes = ["seaGlass", "graphite", "iris", "ember", "tide"]
    static let finishes = ["original", "mint", "lagoon", "foam"]
    static let defaultTheme = "iris"
    static let defaultFinish = "lagoon"

    static func changedNotification(appID: String) -> Notification.Name {
        Notification.Name("\(appID).dockIconChanged")
    }

    /// Packaged image for a stored choice, or nil when the user never chose and the app icon is right.
    /// Unknown values resolve to the defaults, as they do in the app.
    static func imageName(theme: String?, finish: String?) -> String? {
        guard theme?.isEmpty == false || finish != nil else { return nil }
        let theme = theme.flatMap { themes.contains($0) ? $0 : nil } ?? defaultTheme
        let finish = finish.flatMap { finishes.contains($0) ? $0 : nil } ?? defaultFinish
        // Original is black and white in every theme.
        return finish == "original" ? finish : "\(theme)-\(finish)"
    }

    static var allImageNames: Set<String> {
        Set(themes.flatMap { theme in finishes.compactMap { imageName(theme: theme, finish: $0) } })
    }
}
