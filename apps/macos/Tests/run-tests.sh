#!/usr/bin/env bash
set -euo pipefail

# Runs non-interactive Swift tests for Afterquill for Mac.
#   ./run-tests.sh             Full suite on macOS (all portable + Darwin-only targets).
#   ./run-tests.sh --portable  Pure Foundation/Dispatch suites (runs on Linux and macOS).
#   ./run-tests.sh --help      Show this message.
#
# No UI, Accessibility prompts, hardware, or clipboard access is required.

MODE="full"
case "${1:-}" in
  "")
    ;;
  --portable)
    MODE="portable"
    ;;
  -h|--help)
    cat <<'EOF'
Usage: apps/macos/Tests/run-tests.sh [--portable | --help]

  (no args)   Run all portable and Darwin-only test suites (requires macOS / Apple SDK).
  --portable  Run only pure Foundation/Dispatch suites (Linux and macOS).
  --help      Show this help message.
EOF
    exit 0
    ;;
  *)
    echo "Unknown argument: $1" >&2
    echo "Usage: $0 [--portable | --help]" >&2
    exit 2
    ;;
esac

if [[ $# -gt 1 ]]; then
  echo "Unexpected extra arguments: ${*:2}" >&2
  echo "Usage: $0 [--portable | --help]" >&2
  exit 2
fi

OS_NAME="$(uname -s)"
if [[ "$MODE" == "full" && "$OS_NAME" != "Darwin" ]]; then
  echo "Non-Darwin host ($OS_NAME) lacks Apple SDKs for Darwin-only suites." >&2
  echo "Re-run with --portable to execute the portable Foundation/Dispatch suites." >&2
  exit 2
fi

APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="$APP_DIR/.build/policy-tests"
mkdir -p "$OUT_DIR"

# Optional shared-source helpers keep cross-target dependencies in one place.
run_swift_test() {
  local name="$1"
  shift
  echo "==> $name"
  swiftc "$@" -o "$OUT_DIR/$name"
  "$OUT_DIR/$name"
}

# --- Portable Foundation/Dispatch suites (Linux and macOS) ---

run_swift_test HotkeyGestureTests -O -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/DictationGesture.swift" \
  "$APP_DIR/Sources/HewnApp/HotkeyState.swift" \
  "$APP_DIR/Tests/HotkeyGestureTests/main.swift"

run_swift_test AudioRecorderSessionTests -O -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/AudioRecorderSession.swift" \
  "$APP_DIR/Sources/HewnApp/RecordingSegments.swift" \
  "$APP_DIR/Tests/AudioRecorderSessionTests/main.swift"

run_swift_test RecordingCueAuditTests -O -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/RecordingCue.swift" \
  "$APP_DIR/Sources/HewnApp/RecordingCueWave.swift" \
  "$APP_DIR/Sources/HewnApp/DictationGesture.swift" \
  "$APP_DIR/Tests/RecordingCueAuditTests/main.swift"

run_swift_test MainWindowLifecycleTests -O -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/MainWindowLifecycle.swift" \
  "$APP_DIR/Tests/MainWindowLifecycleTests/main.swift"

run_swift_test ClipboardLeaseTests -O -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/ClipboardLease.swift" \
  "$APP_DIR/Tests/ClipboardLeaseTests/main.swift"

run_swift_test DirectDeliveryTests -O -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/ClipboardLease.swift" \
  "$APP_DIR/Sources/HewnApp/DirectDelivery.swift" \
  "$APP_DIR/Tests/DirectDeliveryTests/main.swift"

run_swift_test PreferencesDefaultsTests -O -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/Models.swift" \
  "$APP_DIR/Tests/PreferencesDefaultsTests/main.swift"

run_swift_test PermissionRefreshTests -O -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/Models.swift" \
  "$APP_DIR/Sources/HewnApp/PermissionRefresh.swift" \
  "$APP_DIR/Tests/PermissionRefreshTests/main.swift"

run_swift_test AppIntegrationWiringTests -O -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/DictationGesture.swift" \
  "$APP_DIR/Sources/HewnApp/HotkeyState.swift" \
  "$APP_DIR/Sources/HewnApp/AudioRecorderSession.swift" \
  "$APP_DIR/Sources/HewnApp/RecordingSegments.swift" \
  "$APP_DIR/Sources/HewnApp/ClipboardLease.swift" \
  "$APP_DIR/Sources/HewnApp/DirectDelivery.swift" \
  "$APP_DIR/Sources/HewnApp/Models.swift" \
  "$APP_DIR/Sources/HewnApp/LatencyDiagnostics.swift" \
  "$APP_DIR/Sources/HewnApp/AppSessionWiring.swift" \
  "$APP_DIR/Tests/AppIntegrationWiringTests/main.swift"

run_swift_test NavigationTests -O -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/AppNavigation.swift" \
  "$APP_DIR/Tests/NavigationTests/main.swift"

run_swift_test DictationSettingsPresentationTests -O -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/DictationSettingsPresentation.swift" \
  "$APP_DIR/Tests/DictationSettingsPresentationTests/main.swift"

run_swift_test UpdatePolicyTests -O -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/UpdateCore.swift" \
  "$APP_DIR/Tests/UpdatePolicyTests/main.swift"

if [[ "$MODE" == "portable" ]]; then
  echo "Portable suites complete (12 suites)."
  exit 0
fi

# --- Darwin-only suites (macOS CI / Apple SDK required) ---

# DeliveryPolicy.swift imports AppKit; PromptEngine.swift imports Darwin.
run_swift_test DeliveryPolicyTests -O \
  "$APP_DIR/Sources/HewnApp/TranscriptPrefix.swift" \
  "$APP_DIR/Sources/HewnApp/Models.swift" \
  "$APP_DIR/Sources/HewnApp/DeliveryPolicy.swift" \
  "$APP_DIR/Sources/HewnApp/DictationGesture.swift" \
  "$APP_DIR/Sources/HewnApp/RecordingCueWave.swift" \
  "$APP_DIR/Sources/HewnApp/PromptEngine.swift" \
  "$APP_DIR/Sources/HewnApp/IndicatorModel.swift" \
  "$APP_DIR/Sources/HewnApp/HistoryModel.swift" \
  "$APP_DIR/Sources/HewnApp/HotkeyState.swift" \
  "$APP_DIR/Sources/HewnApp/LatencyDiagnostics.swift" \
  "$APP_DIR/Tests/DeliveryPolicyTests/main.swift"

# AudioRecorder.swift requires AudioToolbox/AVFoundation/CoreAudio/HewnAudioShim and AudioRecorderSession.swift.
clang -O2 -fobjc-arc -fmodules -c \
  "$APP_DIR/Sources/HewnAudioShim/HewnAudioShim.m" \
  -I"$APP_DIR/Sources/HewnAudioShim/include" \
  -o "$OUT_DIR/HewnAudioShim.o"

run_swift_test InputOnlyCaptureTests -O -swift-version 6 \
  -import-objc-header "$APP_DIR/Sources/HewnAudioShim/include/HewnAudioShim.h" \
  "$APP_DIR/Sources/HewnApp/AudioRecorderSession.swift" \
  "$APP_DIR/Sources/HewnApp/RecordingSegments.swift" \
  "$APP_DIR/Sources/HewnApp/PauseTracker.swift" \
  "$APP_DIR/Sources/HewnApp/AudioRecorder.swift" \
  "$APP_DIR/Sources/HewnApp/InputOnlyCapture.swift" \
  "$APP_DIR/Tests/InputOnlyCaptureTests/main.swift" \
  "$OUT_DIR/HewnAudioShim.o"

run_swift_test RecordingSegmentsTests -O -swift-version 6 \
  -import-objc-header "$APP_DIR/Sources/HewnAudioShim/include/HewnAudioShim.h" \
  "$APP_DIR/Sources/HewnApp/AudioRecorderSession.swift" \
  "$APP_DIR/Sources/HewnApp/RecordingSegments.swift" \
  "$APP_DIR/Sources/HewnApp/PauseTracker.swift" \
  "$APP_DIR/Sources/HewnApp/AudioRecorder.swift" \
  "$APP_DIR/Sources/HewnApp/InputOnlyCapture.swift" \
  "$APP_DIR/Tests/RecordingSegmentsTests/main.swift" \
  "$OUT_DIR/HewnAudioShim.o"

run_swift_test LiveTranscriptionTests -O -swift-version 6 \
  -import-objc-header "$APP_DIR/Sources/HewnAudioShim/include/HewnAudioShim.h" \
  "$APP_DIR/Sources/HewnApp/AudioRecorderSession.swift" \
  "$APP_DIR/Sources/HewnApp/RecordingSegments.swift" \
  "$APP_DIR/Sources/HewnApp/PauseTracker.swift" \
  "$APP_DIR/Sources/HewnApp/AudioRecorder.swift" \
  "$APP_DIR/Sources/HewnApp/InputOnlyCapture.swift" \
  "$APP_DIR/Sources/HewnApp/Models.swift" \
  "$APP_DIR/Sources/HewnApp/TranscriptPrefix.swift" \
  "$APP_DIR/Sources/HewnApp/LiveTranscription.swift" \
  "$APP_DIR/Tests/LiveTranscriptionTests/main.swift" \
  "$OUT_DIR/HewnAudioShim.o"

# DraftField.swift imports AppKit/ApplicationServices/CoreGraphics.
run_swift_test DraftFieldTests -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/DraftField.swift" \
  "$APP_DIR/Tests/DraftFieldTests/main.swift"

run_swift_test WindowVisibilityTests -O -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/WindowVisibility.swift" \
  "$APP_DIR/Tests/WindowVisibilityTests/main.swift"

run_swift_test HistoryTranscriptTests -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/HistoryTranscript.swift" \
  "$APP_DIR/Tests/HistoryTranscriptTests/main.swift"

run_swift_test SettingsWaterTests -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/SettingsWater.swift" \
  "$APP_DIR/Tests/SettingsWaterTests/main.swift"

run_swift_test DockIconTests -swift-version 6 \
  "$APP_DIR/Sources/HewnApp/AfterquillMark.swift" \
  "$APP_DIR/Sources/HewnApp/AppIcon.swift" \
  "$APP_DIR/Sources/HewnApp/DockIcon.swift" \
  "$APP_DIR/Sources/HewnApp/Models.swift" \
  "$APP_DIR/Tests/DockIconTests/main.swift"

echo "Full macOS suites complete (19 suites)."
