#!/usr/bin/env bash
set -euo pipefail

# Builds build/Skra.app. Optional environment variables for a public release:
#   SIGN_IDENTITY   "Developer ID Application: Name (TEAMID)"; default is ad-hoc signing
#   NOTARY_PROFILE  keychain profile made with `xcrun notarytool store-credentials`
#   MAKE_DMG=1      also create build/Skra.dmg
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
MAKE_DMG="${MAKE_DMG:-}"

if [[ -n "$NOTARY_PROFILE" && "$SIGN_IDENTITY" == "-" ]]; then
    echo "Error: notarization needs SIGN_IDENTITY" >&2
    exit 1
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> Building Skra (release, Apple Silicon and Intel)..."
BUILD_FLAGS=(-c release --arch arm64 --arch x86_64)
swift build "${BUILD_FLAGS[@]}"

BIN_DIR="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path)"
BINARY_PATH="$BIN_DIR/Skra"

if [[ ! -x "$BINARY_PATH" ]]; then
    echo "Error: expected release binary at $BINARY_PATH" >&2
    exit 1
fi

APP_DIR="$ROOT_DIR/build/Skra.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "==> Assembling $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BINARY_PATH" "$MACOS_DIR/Skra"
chmod +x "$MACOS_DIR/Skra"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
cp "$ROOT_DIR/LICENSE" "$RESOURCES_DIR/LICENSE"

printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

cat > "$CONTENTS_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Skra</string>
    <key>CFBundleExecutable</key>
    <string>Skra</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>dev.skra.Skra</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Skra</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.2</string>
    <key>CFBundleVersion</key>
    <string>3</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHumanReadableCopyright</key>
    <string>© 2027 shubhmjain30. Free software under the GNU GPL, version 3.</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>pdf</string>
            </array>
            <key>CFBundleTypeName</key>
            <string>PDF Document</string>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>com.adobe.pdf</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

plutil -lint "$CONTENTS_DIR/Info.plist"

echo "==> Signing $APP_DIR..."
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    codesign --force --sign - "$APP_DIR"
else
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP_DIR"
fi

echo "==> Verifying code signature..."
codesign --verify --strict "$APP_DIR"

notarize() {
    xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait
}

if [[ -n "$NOTARY_PROFILE" ]]; then
    echo "==> Notarizing the app..."
    ditto -c -k --keepParent "$APP_DIR" "$ROOT_DIR/build/Skra.zip"
    notarize "$ROOT_DIR/build/Skra.zip"
    xcrun stapler staple "$APP_DIR"
fi

if [[ -n "$MAKE_DMG" ]]; then
    DMG_PATH="$ROOT_DIR/build/Skra.dmg"
    STAGING_DIR="$(mktemp -d)"
    trap 'rm -r "$STAGING_DIR"' EXIT
    echo "==> Creating $DMG_PATH..."
    ditto "$APP_DIR" "$STAGING_DIR/Skra.app"
    ln -s /Applications "$STAGING_DIR/Applications"
    hdiutil create -volname Skra -srcfolder "$STAGING_DIR" -format UDZO -ov "$DMG_PATH"
    if [[ "$SIGN_IDENTITY" != "-" ]]; then
        codesign --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
    fi
    if [[ -n "$NOTARY_PROFILE" ]]; then
        notarize "$DMG_PATH"
        xcrun stapler staple "$DMG_PATH"
    fi
fi

echo "==> Built and verified: $APP_DIR"
