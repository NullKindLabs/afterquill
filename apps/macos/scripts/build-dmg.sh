#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
MACOS_DIR="$ROOT/apps/macos"
BUILD_DIR="$MACOS_DIR/dist"
APP_BUNDLE="$BUILD_DIR/Afterquill.app"
DMG_STAGING="$BUILD_DIR/dmg-staging"
VERSION="${HEWN_VERSION:-0.1.0-alpha.15}"
DMG_NAME="Afterquill-${VERSION}-macos-arm64-unsigned.dmg"
ZIP_NAME="Afterquill-${VERSION}-macos-arm64-unsigned.zip"
DMG_PATH="$BUILD_DIR/$DMG_NAME"
ZIP_PATH="$BUILD_DIR/$ZIP_NAME"
WORKER_SRC="$ROOT/apps/desktop/src-tauri/resources/worker"
SPARKLE_PUBLIC_KEY="${AFTERQUILL_SPARKLE_PUBLIC_KEY:-}"


echo "==> Building hewn-ffi static library (release, macOS 13.0+)..."
if [[ -f "$HOME/.cargo/env" ]]; then
  source "$HOME/.cargo/env"
fi
MACOSX_DEPLOYMENT_TARGET=13.0 cargo build --manifest-path "$ROOT/Cargo.toml" -p hewn-ffi --release

echo "==> Building native SwiftUI Afterquill (release, arm64)..."
cd "$MACOS_DIR"
swift build -c release --arch arm64 --product Afterquill
BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"
BIN_PATH="$BIN_DIR/Afterquill"

echo "==> Assembling Afterquill.app..."
rm -rf "$APP_BUNDLE" "$DMG_STAGING" "$DMG_PATH" "$ZIP_PATH" "$DMG_PATH.sha256" "$ZIP_PATH.sha256" "$BUILD_DIR/SHA256SUMS"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources/worker"
mkdir -p "$APP_BUNDLE/Contents/Resources/ambitious-prompt"
cp "$ROOT/skills/ambitious-prompt/SKILL.md" "$APP_BUNDLE/Contents/Resources/ambitious-prompt/"
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/Afterquill"
chmod +x "$APP_BUNDLE/Contents/MacOS/Afterquill"
cp "$MACOS_DIR/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

# Always stamp the real packaged version (including prerelease suffixes such as alpha.15).
SHORT_VERSION="${VERSION%%-*}"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $SHORT_VERSION" "$APP_BUNDLE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$APP_BUNDLE/Contents/Info.plist"

# Embed the Sparkle EdDSA public key from the repository variable injected at build time.
# The key is public; private keys never enter this build job. Without a key the app builds
# normally and keeps the user-driven GitHub release fallback.
if [[ -n "$SPARKLE_PUBLIC_KEY" ]]; then
  KEY_TRIMMED="$(printf '%s' "$SPARKLE_PUBLIC_KEY" | tr -d '[:space:]')"
  while (( ${#KEY_TRIMMED} % 4 != 0 )); do
    KEY_TRIMMED="${KEY_TRIMMED}="
  done
  # A 32-byte Ed25519 key is always 43 base64 characters plus one '=' pad.
  if [[ ${#KEY_TRIMMED} -ne 44 || ! "$KEY_TRIMMED" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
    echo "ERROR: AFTERQUILL_SPARKLE_PUBLIC_KEY must be base64 for a 32-byte Ed25519 public key." >&2
    exit 1
  fi
  /usr/libexec/PlistBuddy -c "Delete :SUPublicEDKey" "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || true
  /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $KEY_TRIMMED" "$APP_BUNDLE/Contents/Info.plist"
  echo "==> Embedded Sparkle EdDSA public key."
else
  /usr/libexec/PlistBuddy -c "Delete :SUPublicEDKey" "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || true
  echo "WARNING: AFTERQUILL_SPARKLE_PUBLIC_KEY is not set; building manual-update fallback only." >&2
fi

echo "==> Embedding Sparkle.framework..."
SPARKLE_FRAMEWORK=""
for candidate in \
  "$BIN_DIR/Sparkle.framework" \
  "$MACOS_DIR/.build/arm64-apple-macosx/release/Sparkle.framework" \
  "$MACOS_DIR/.build/release/Sparkle.framework" \
  "$MACOS_DIR/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"; do
  if [[ -d "$candidate/Versions/B" ]]; then
    SPARKLE_FRAMEWORK="$candidate"
    break
  fi
done
if [[ -z "$SPARKLE_FRAMEWORK" ]]; then
  SPARKLE_FRAMEWORK="$(find "$MACOS_DIR/.build/artifacts" "$MACOS_DIR/.build/arm64-apple-macosx" \
    -maxdepth 10 -type d -name 'Sparkle.framework' 2>/dev/null | head -n 1 || true)"
fi
if [[ -z "$SPARKLE_FRAMEWORK" || ! -d "$SPARKLE_FRAMEWORK/Versions/B" ]]; then
  echo "ERROR: Sparkle.framework was not produced by Swift Package Manager." >&2
  exit 1
fi
mkdir -p "$APP_BUNDLE/Contents/Frameworks"
ditto "$SPARKLE_FRAMEWORK" "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
if ! otool -l "$APP_BUNDLE/Contents/MacOS/Afterquill" | grep -F "@executable_path/../Frameworks" >/dev/null 2>&1; then
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP_BUNDLE/Contents/MacOS/Afterquill"
fi

echo "==> Rendering the app icon..."
ICON_TEMP="$(mktemp -d)"
trap 'rm -rf "$ICON_TEMP"' EXIT
mkdir "$ICON_TEMP/Afterquill.iconset"
swiftc -target arm64-apple-macosx13.0 Sources/HewnApp/{AfterquillMark,AppIcon,DockIcon,Models}.swift \
  scripts/RenderIcon.swift -o "$ICON_TEMP/render"
DOCK_PLUGIN="$APP_BUNDLE/Contents/PlugIns/AfterquillDockTile.docktileplugin"
mkdir -p "$DOCK_PLUGIN/Contents/MacOS" "$DOCK_PLUGIN/Contents/Resources"
"$ICON_TEMP/render" "$ICON_TEMP/Afterquill.iconset" "$DOCK_PLUGIN/Contents/Resources"
iconutil -c icns "$ICON_TEMP/Afterquill.iconset" -o "$APP_BUNDLE/Contents/Resources/icon.icns"

echo "==> Building the Dock tile plug-in..."
swiftc -O -swift-version 5 -target arm64-apple-macosx13.0 -module-name AfterquillDockTile \
  -emit-library -Xlinker -bundle Sources/HewnApp/DockIcon.swift DockTile/AfterquillDockTile.swift \
  -o "$DOCK_PLUGIN/Contents/MacOS/AfterquillDockTile"
cp DockTile/Info.plist "$DOCK_PLUGIN/Contents/Info.plist"

if [[ -d "$WORKER_SRC" ]]; then
  cp -R "$WORKER_SRC/"* "$APP_BUNDLE/Contents/Resources/worker/"
  chmod +x "$APP_BUNDLE/Contents/Resources/worker/whisper-cli" "$APP_BUNDLE/Contents/Resources/worker/llama-completion" 2>/dev/null || true
else
  echo "WARNING: worker directory not found at $WORKER_SRC" >&2
fi

echo "==> Ad-hoc signing Afterquill.app..."
codesign --force --sign - "$DOCK_PLUGIN"
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Verifying binary linkage..."
if otool -L "$APP_BUNDLE/Contents/MacOS/Afterquill" | tail -n +2 \
  | grep -vE '^\s+(/System/|/usr/lib/)' \
  | grep -vE '^\s+\S*Sparkle\.framework/Versions/(B|Current)/Sparkle(\s|$)' \
  | grep -q .; then
  echo "ERROR: Afterquill binary links unexpected non-system libraries!" >&2
  otool -L "$APP_BUNDLE/Contents/MacOS/Afterquill" >&2
  exit 1
fi
if [[ ! -d "$APP_BUNDLE/Contents/Frameworks/Sparkle.framework" ]]; then
  echo "ERROR: Sparkle.framework is missing from the app bundle!" >&2
  exit 1
fi

echo "==> Creating $DMG_NAME..."
mkdir -p "$DMG_STAGING"
cp -R "$APP_BUNDLE" "$DMG_STAGING/"
ln -s /Applications "$DMG_STAGING/Applications"
hdiutil create \
  -volname "Afterquill" \
  -srcfolder "$DMG_STAGING" \
  -ov \
  -format UDZO \
  "$DMG_PATH"
rm -rf "$DMG_STAGING"

echo "==> Creating $ZIP_NAME..."
ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"

echo "==> Writing SHA-256 checksums..."
(
  cd "$BUILD_DIR"
  shasum -a 256 "$DMG_NAME" > "$DMG_NAME.sha256"
  shasum -a 256 "$ZIP_NAME" > "$ZIP_NAME.sha256"
  shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS
)

echo "==> Done!"
ls -lh "$BUILD_DIR/$DMG_NAME" "$BUILD_DIR/$ZIP_NAME" "$BUILD_DIR/SHA256SUMS"
cat "$BUILD_DIR/SHA256SUMS"
