#!/usr/bin/env bash
set -euo pipefail

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d "/Applications/Xcode.app/Contents/Developer" ]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi

APP_NAME="Window Switcher"
BUNDLE_ID="com.priyanshu.window-switcher"
APP_DIR="/Applications/${APP_NAME}.app"
CONTENTS_DIR="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

echo "Building Window Switcher..."
swift build -c release --quiet

EXECUTABLE="$(swift build -c release --show-bin-path)/WindowSwitcherForMacApp"
if [ ! -f "$EXECUTABLE" ]; then
    echo "Build failed - executable not found."
    exit 1
fi

echo "Creating ${APP_DIR}..."
if [ -d "$APP_DIR" ]; then
    rm -rf "$APP_DIR"
fi

mkdir -p "$MACOS_DIR"
mkdir -p "$RESOURCES_DIR"
cp "$EXECUTABLE" "$MACOS_DIR/WindowSwitcherForMacApp"
cp "Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"

cat > "$CONTENTS_DIR/Info.plist" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleVersion</key>
    <string>1.0.22</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.22</string>
    <key>CFBundleExecutable</key>
    <string>WindowSwitcherForMacApp</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
</dict>
</plist>
PLIST

# Prefer a persistent local signing identity when available so macOS preserves
# Accessibility, Input Monitoring, and Screen Recording grants across rebuilds.
SIGN_IDENTITY="${WINDOW_SWITCHER_SIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Window Switcher[^"]*\|Apple Development:[^"]*\)".*/\1/p' | head -n 1 || true)"
fi

if [ -n "$SIGN_IDENTITY" ]; then
    echo "Signing with identity: ${SIGN_IDENTITY}"
    codesign --force --sign "$SIGN_IDENTITY" --timestamp=none "$APP_DIR"
else
    codesign --force --sign - --timestamp=none "$APP_DIR"
    echo "Signed ad-hoc. Create a self-signed 'Window Switcher' code-signing certificate in Keychain Access to preserve macOS permissions across reinstalls."
fi

echo "Installed to ${APP_DIR}"
echo "Launch with: open '${APP_DIR}'"
