// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Afterquill",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "Afterquill", targets: ["Afterquill"])
    ],
    dependencies: [
        // Sparkle 2.11.1 matches the signed appcast feed tool pinned by the release job
        // and was verified against its public headers and implementation.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.11.1")
    ],
    targets: [
        .systemLibrary(
            name: "HewnFFI",
            path: "Sources/HewnFFI"
        ),
        .target(
            name: "HewnAudioShim",
            path: "Sources/HewnAudioShim",
            publicHeadersPath: "include"
        ),
        .target(
            name: "AfterquillUpdaterSupport",
            dependencies: [
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources/UpdaterSupport",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-fobjc-arc"])
            ]
        ),
        .executableTarget(
            name: "Afterquill",
            dependencies: ["HewnFFI", "HewnAudioShim", "AfterquillUpdaterSupport"],
            path: "Sources/HewnApp",
            linkerSettings: [
                .unsafeFlags([
                    "-L", "../../target/release",
                    "-lhewn_ffi"
                ]),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedLibrary("iconv")
            ]
        )
    ]
)
