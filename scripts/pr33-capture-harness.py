#!/usr/bin/env python3
"""Runner-only preparation and validation for PR #33 macOS UI screenshots.

This script is intended to be committed only on the temporary preview branch
`preview/pr33-mac-captures`. It never changes the app's visuals or settings source; `prepare`
only removes the app's `@main` attribute on the disposable CI checkout and writes a temporary
harness source file. `seed` writes disposable synthetic JSON data under a caller-provided temp
directory. `verify` checks the four captured PNGs.
"""

from __future__ import annotations

import json
import struct
import sys
import time
import hashlib
from pathlib import Path

EXPECTED_SCREENSHOTS = [
    "01-dictation-collapsed.png",
    "02-dictation-settings-expanded.png",
    "03-languages.png",
    "04-privacy.png",
]

HARNESS_SWIFT = r'''import AppKit
import Foundation
import SwiftUI

private final class PR33ScreenshotWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main
struct PR33ScreenshotHarness {
    enum HarnessError: Error, CustomStringConvertible {
        case usage(String)
        case state(String)
        case bitmap(String)

        var description: String {
            switch self {
            case .usage(let message), .state(let message), .bitmap(let message):
                return message
            }
        }
    }

    @MainActor
    static func main() {
        do {
            try run()
        } catch {
            FileHandle.standardError.write(Data("PR33 screenshot harness failed: \(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor
    private static func run() throws {
        guard CommandLine.arguments.count == 2 else {
            throw HarnessError.usage("usage: Afterquill <output-directory>")
        }
        let outputDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let defaults = UserDefaults.standard
        for key in [
            "hewn.preferredMicrophoneUID",
            "afterquill.studioTheme",
            "afterquill.useAccentOverride",
            "afterquill.promptModel.selectedID",
            "afterquill.promptModel.customPaths",
            "afterquill.savedFinderIcon",
        ] {
            defaults.removeObject(forKey: key)
        }
        defaults.set("mint", forKey: "afterquill.logoFinish")
        defaults.set(false, forKey: "hewn.reduceMotion")
        defaults.set(false, forKey: "afterquill.reviewBeforeInsert")
        defaults.set(false, forKey: "afterquill.promptButton")
        defaults.set(true, forKey: "hewn.recordingStartSound")
        defaults.synchronize()

        let app = NSApplication.shared
        _ = app.setActivationPolicy(.accessory)
        app.finishLaunching()

        let state = AppState()
        // Quiesce timers, permission polling, hotkey monitoring, and recording before rendering.
        // This harness never requests or uses microphone/accessibility permissions.
        state.shutdown()
        if let bootstrapError = state.bootstrapError {
            throw HarnessError.state(
                "bootstrapError=\(bootstrapError) dataDir=\(state.dataDir) tmpDir=\(state.tmpDir)"
            )
        }
        guard state.destination == .dictation else {
            throw HarnessError.state("expected Dictation destination, got \(state.destination.rawValue)")
        }
        guard state.appSettings.onboardingComplete else {
            throw HarnessError.state("synthetic app settings did not set onboardingComplete")
        }
        guard state.speechModelInstalled != nil else {
            throw HarnessError.state("synthetic installed speech model was not loaded from HEWN_DATA_DIR")
        }

        // Synthetic in-memory display state only. No system settings or permissions are changed.
        state.permissions = PermissionStatus(
            microphone: .granted,
            accessibility: true,
            inputMonitoring: true
        )
        state.hotkeyActive = true
        state.reduceMotionPref = false
        state.osReduceMotion = false
        state.activeSession = nil
        app.appearance = state.effectiveNSAppearance

        let size = NSSize(width: 1020, height: 700)
        let window = PR33ScreenshotWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.hasShadow = false
        window.isOpaque = true
        window.backgroundColor = .black
        window.appearance = state.effectiveNSAppearance
        window.title = "Afterquill PR 33 capture"

        let host = NSHostingView(rootView: RootView(state: state))
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: 80, y: 80))
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        app.activate(ignoringOtherApps: true)

        pump(seconds: 2.0)
        try capture(
            "01-dictation-collapsed.png",
            window: window,
            host: host,
            outputDir: outputDir
        )

        state.openDictationSettings()
        pump(seconds: 2.0)
        try capture(
            "02-dictation-settings-expanded.png",
            window: window,
            host: host,
            outputDir: outputDir
        )

        state.selectDestination(.languages)
        pump(seconds: 1.0)
        try capture(
            "03-languages.png",
            window: window,
            host: host,
            outputDir: outputDir
        )

        state.selectDestination(.privacy)
        pump(seconds: 1.0)
        try capture(
            "04-privacy.png",
            window: window,
            host: host,
            outputDir: outputDir
        )

        pump(seconds: 0.15)
        window.orderOut(nil)
        window.close()
        print("PR33 screenshot harness completed")
    }

    @MainActor
    private static func pump(seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let slice = min(deadline, Date().addingTimeInterval(0.05))
            _ = RunLoop.main.run(mode: .default, before: slice)
        }
    }

    @MainActor
    private static func capture(
        _ name: String,
        window: NSWindow,
        host: NSView,
        outputDir: URL
    ) throws {
        window.displayIfNeeded()
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        pump(seconds: 0.15)

        let bounds = host.bounds
        guard bounds.width >= 1020, bounds.height >= 700 else {
            throw HarnessError.bitmap("unexpected host bounds \(bounds)")
        }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw HarnessError.bitmap("bitmapImageRepForCachingDisplay returned nil for \(name)")
        }
        host.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw HarnessError.bitmap("PNG encoding failed for \(name)")
        }
        guard png.count > 15_000 else {
            throw HarnessError.bitmap("PNG too small for \(name): \(png.count) bytes")
        }
        let url = outputDir.appendingPathComponent(name)
        try png.write(to: url, options: .atomic)
        print(
            "PR33 screenshot \(name): logical=\(Int(bounds.width))x\(Int(bounds.height)) "
                + "pixels=\(rep.pixelsWide)x\(rep.pixelsHigh) bytes=\(png.count)"
        )
    }
}
'''


def repo_root() -> Path:
    return Path(__file__).resolve().parents[1]


def write_json(path: Path, payload: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")


def cmd_prepare() -> int:
    root = repo_root()
    app_swift = root / "apps/macos/Sources/HewnApp/HewnApp.swift"
    harness_swift = root / "apps/macos/Sources/HewnApp/PR33ScreenshotHarness.swift"
    if not app_swift.is_file():
        print(f"error: missing {app_swift}", file=sys.stderr)
        return 1
    text = app_swift.read_text(encoding="utf-8")
    marker = "@main\nstruct HewnMacApp: App {"
    if text.count(marker) != 1:
        print(
            f"error: expected exactly one '{marker.splitlines()[1]}' marker with @main, "
            f"found {text.count(marker)}",
            file=sys.stderr,
        )
        return 1
    patched = text.replace(marker, "struct HewnMacApp: App {", 1)
    app_swift.write_text(patched, encoding="utf-8")
    harness_swift.write_text(HARNESS_SWIFT, encoding="utf-8")
    print(f"Prepared temporary harness: {harness_swift}")
    print(f"Removed @main from: {app_swift}")
    return 0


def cmd_seed(data_dir_arg: str) -> int:
    root = Path(data_dir_arg).resolve()
    for sub in [
        "settings",
        "models/installed",
        "models/blobs/sha256",
        "models/downloads",
        "models/previous",
        "tmp",
        "logs",
    ]:
        (root / sub).mkdir(parents=True, exist_ok=True)

    write_json(
        root / "settings/app_settings.json",
        {
            "schemaVersion": 1,
            "theme": "dark",
            "accent": "graphite",
            "onboardingComplete": True,
            "rewriteEnabled": False,
            "saveHistory": True,
            "historyRetention": "sevenDays",
            "copyDictationToClipboard": False,
            "shortcut": "Option",
            "warmSpeechHelper": True,
            "warmHelperIdleSecs": 0,
            "latencyDiagnostics": False,
            "useParakeet": False,
        },
    )
    write_json(
        root / "settings/preferences.json",
        {
            "schemaVersion": 1,
            "spokenLanguage": "en",
            "hiScript": "native",
            "knScript": "native",
            "outputMode": "plain",
        },
    )
    now = int(time.time())
    write_json(
        root / "settings/history.json",
        {
            "schemaVersion": 1,
            "entries": [
                {
                    "id": "synthetic-pr33-1",
                    "createdAtUnix": now - 1800,
                    "appName": "TextEdit",
                    "text": "Synthetic transcript for disposable screenshot layout review.",
                },
                {
                    "id": "synthetic-pr33-2",
                    "createdAtUnix": now - 7200,
                    "appName": "Notes",
                    "text": "Another disposable sample entry. No real dictation text is stored.",
                },
            ],
        },
    )
    write_json(
        root / "settings/glossary.json",
        {
            "schemaVersion": 1,
            "entries": [
                {"term": "Afterquill", "note": "Product name"},
                {"term": "NullKind", "note": "Synthetic glossary entry"},
            ],
        },
    )
    write_json(
        root / "models/installed/whisper-small-q5_1.json",
        {
            "id": "whisper-small-q5_1",
            "kind": "speech",
            "displayName": "Whisper Small",
            "modelVersion": "q5_1",
            "source": "curated",
            "runtime": "whisper.cpp",
            "installedAtUnix": now - 86_400,
            "verifiedAtUnix": now - 86_400,
            "manifestSequence": 1,
            "files": [],
            "licenseName": "MIT",
            "contextTokens": 0,
            "downloadSizeBytes": 0,
        },
    )
    print(f"Seeded disposable synthetic data in {root}")
    return 0


def cmd_verify(output_dir_arg: str) -> int:
    output_dir = Path(output_dir_arg).resolve()
    ok = True
    digests: dict[str, str] = {}
    for name in EXPECTED_SCREENSHOTS:
        path = output_dir / name
        if not path.is_file():
            print(f"error: missing screenshot {path}", file=sys.stderr)
            ok = False
            continue
        data = path.read_bytes()
        if len(data) < 15_000:
            print(f"error: screenshot too small ({len(data)} bytes): {path}", file=sys.stderr)
            ok = False
        if data[:8] != b"\x89PNG\r\n\x1a\n":
            print(f"error: not a PNG: {path}", file=sys.stderr)
            ok = False
            continue
        if len(data) < 24 or data[12:16] != b"IHDR":
            print(f"error: missing IHDR in {path}", file=sys.stderr)
            ok = False
            continue
        width, height = struct.unpack(">II", data[16:24])
        if width < 1020 or height < 700:
            print(f"error: unexpected dimensions {width}x{height} in {path}", file=sys.stderr)
            ok = False
        expected_ratio = 1020.0 / 700.0
        if abs((width / height) - expected_ratio) > 0.01:
            print(f"error: unexpected aspect ratio {width}x{height} in {path}", file=sys.stderr)
            ok = False
        digest = hashlib.sha256(data).hexdigest()
        if digest in digests.values():
            print(f"error: duplicate screenshot content for {name}", file=sys.stderr)
            ok = False
        digests[name] = digest
        print(f"verified {name}: {width}x{height}, {len(data)} bytes, sha256={digest[:12]}")
    extra = sorted(
        p.name for p in output_dir.glob("*.png") if p.name not in EXPECTED_SCREENSHOTS
    )
    if extra:
        print(f"error: unexpected extra PNGs: {extra}", file=sys.stderr)
        ok = False
    if not ok:
        return 1
    print(f"Verified all {len(EXPECTED_SCREENSHOTS)} screenshots in {output_dir}")
    return 0


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print("usage: pr33-capture-harness.py {prepare|seed <dir>|verify <dir>}", file=sys.stderr)
        return 2
    command = argv[1]
    if command == "prepare" and len(argv) == 2:
        return cmd_prepare()
    if command == "seed" and len(argv) == 3:
        return cmd_seed(argv[2])
    if command == "verify" and len(argv) == 3:
        return cmd_verify(argv[2])
    print("usage: pr33-capture-harness.py {prepare|seed <dir>|verify <dir>}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
