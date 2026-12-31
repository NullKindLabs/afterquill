import Foundation

func expect(_ condition: Bool, _ message: String) {
    guard condition else {
        print("FAIL: \(message)")
        exit(1)
    }
}

// The plug-in cannot import the app's enums, so its copies must match them.
expect(DockIcon.themeKey == StudioTheme.storageKey, "theme key matches the app")
expect(DockIcon.finishKey == LogoFinish.key, "finish key matches the app")
expect(DockIcon.themes == StudioTheme.allCases.map(\.rawValue), "themes match the app")
expect(DockIcon.finishes == LogoFinish.allCases.map(\.rawValue), "finishes match the app")
expect(DockIcon.defaultTheme == StudioTheme.defaultTheme.rawValue, "default theme matches the app")
expect(DockIcon.defaultFinish == LogoFinish.standard.rawValue, "default finish matches the app")

expect(DockIcon.imageName(theme: nil, finish: nil) == nil, "untouched settings keep the app icon")
expect(DockIcon.imageName(theme: "", finish: nil) == nil, "empty theme counts as untouched")
expect(DockIcon.imageName(theme: "graphite", finish: nil) == "graphite-lagoon", "theme alone uses the default finish")
expect(DockIcon.imageName(theme: nil, finish: "mint") == "iris-mint", "finish alone uses the default theme")
expect(DockIcon.imageName(theme: "tide", finish: "original") == "original", "Original ignores the theme")
expect(DockIcon.imageName(theme: "future", finish: "../x") == "iris-lagoon", "unknown values use the defaults")
expect(DockIcon.allImageNames.count == 16, "five themes by three finishes, plus Original")

print("Dock icon tests passed")
