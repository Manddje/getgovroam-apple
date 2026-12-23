#!/bin/sh

# Builds the Mac app for distribution outside the Mac App Store, e.g. with an MDM solution.
# See Documentation/ManagedMac.md for background.
#
# The app is built without code signing and then signed with a Developer ID, without the App Sandbox.
# Without the sandbox the app configures the network directly instead of asking the user to install a configuration profile.
#
# Usage:
#   APP_SIGN_IDENTITY="Developer ID Application: Example (TEAMID)" \
#   INSTALLER_SIGN_IDENTITY="Developer ID Installer: Example (TEAMID)" \
#   NOTARY_PROFILE="notary" \
#   Scripts/build-managed-mac.sh
#
# All of these are optional. Without APP_SIGN_IDENTITY the app is only built, to check that it compiles.
# Without INSTALLER_SIGN_IDENTITY no package is created, without NOTARY_PROFILE it is not notarized.
# NOTARY_PROFILE is the name of a keychain profile created with `xcrun notarytool store-credentials`,
# NOTARY_KEYCHAIN the keychain it is stored in if that isn't the default keychain.
#
# VERSION and BUILD_NUMBER optionally override the version and build number of the app.

set -eu

SCHEME="${SCHEME:-getgovroam}"
BUILD_DIR="${BUILD_DIR:-build/managed-mac}"

cd "$(dirname "$0")/.."

if [ -n "${VERSION:-}" ]; then
    set -- "MARKETING_VERSION=$VERSION"
else
    set --
fi

xcodebuild \
    -project geteduroam.xcodeproj \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$BUILD_DIR/DerivedData" \
    -skipMacroValidation \
    CODE_SIGNING_ALLOWED=NO \
    ${1+"$@"} \
    build

APP="$BUILD_DIR/DerivedData/Build/Products/Release/$SCHEME.app"

if [ -n "${BUILD_NUMBER:-}" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$APP/Contents/Info.plist"
fi

if [ -z "${APP_SIGN_IDENTITY:-}" ]; then
    echo "Unsigned app: $APP"
    exit 0
fi

# Hardened runtime is required for notarization. No entitlements are passed on purpose: that leaves the App Sandbox off.
codesign --force --deep --options runtime --timestamp --sign "$APP_SIGN_IDENTITY" "$APP"
codesign --verify --strict --verbose=2 "$APP"

if [ -z "${INSTALLER_SIGN_IDENTITY:-}" ]; then
    echo "Signed app: $APP"
    exit 0
fi

# The package installs the app and a LaunchAgent that lets the app renew the network access in the background.
# The LaunchAgent starts for each user at login and daily after that, the app itself decides if renewing is needed.
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
ROOT="$BUILD_DIR/root"
LAUNCH_AGENT="$ROOT/Library/LaunchAgents/$BUNDLE_ID.renew.plist"

rm -rf "$ROOT"
mkdir -p "$ROOT/Applications" "$ROOT/Library/LaunchAgents"
ditto "$APP" "$ROOT/Applications/$SCHEME.app"

cat > "$LAUNCH_AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$BUNDLE_ID.renew</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Applications/$SCHEME.app/Contents/MacOS/$SCHEME</string>
        <string>--renew</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>StartCalendarInterval</key>
    <dict>
        <key>Hour</key>
        <integer>10</integer>
        <key>Minute</key>
        <integer>30</integer>
    </dict>
    <key>ProcessType</key>
    <string>Background</string>
</dict>
</plist>
PLIST
chmod 644 "$LAUNCH_AGENT"
plutil -lint "$LAUNCH_AGENT"

# Always install in /Applications, the LaunchAgent expects the app there
COMPONENT_PLIST="$BUILD_DIR/component.plist"
pkgbuild --analyze --root "$ROOT" "$COMPONENT_PLIST"
/usr/libexec/PlistBuddy -c 'Set :0:BundleIsRelocatable false' "$COMPONENT_PLIST"

COMPONENT_PKG="$BUILD_DIR/$SCHEME-component.pkg"
pkgbuild \
    --root "$ROOT" \
    --component-plist "$COMPONENT_PLIST" \
    --identifier "$BUNDLE_ID.pkg" \
    --version "$VERSION" \
    --install-location / \
    "$COMPONENT_PKG"

PKG="$BUILD_DIR/$SCHEME.pkg"
productbuild --package "$COMPONENT_PKG" --sign "$INSTALLER_SIGN_IDENTITY" "$PKG"

if [ -n "${NOTARY_PROFILE:-}" ]; then
    if [ -n "${NOTARY_KEYCHAIN:-}" ]; then
        xcrun notarytool submit "$PKG" --keychain-profile "$NOTARY_PROFILE" --keychain "$NOTARY_KEYCHAIN" --wait
    else
        xcrun notarytool submit "$PKG" --keychain-profile "$NOTARY_PROFILE" --wait
    fi
    xcrun stapler staple "$PKG"
fi

echo "Package: $PKG"
