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
# INSTALLER_SIGN_IDENTITY and NOTARY_PROFILE are optional. Without the first no package is created, without the second it is not notarized.
# NOTARY_PROFILE is the name of a keychain profile created with `xcrun notarytool store-credentials`.

set -eu

: "${APP_SIGN_IDENTITY:?Set APP_SIGN_IDENTITY to your Developer ID Application identity}"
SCHEME="${SCHEME:-getgovroam}"
BUILD_DIR="${BUILD_DIR:-build/managed-mac}"

cd "$(dirname "$0")/.."

xcodebuild \
    -project geteduroam.xcodeproj \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$BUILD_DIR/DerivedData" \
    -skipMacroValidation \
    CODE_SIGNING_ALLOWED=NO \
    build

APP="$BUILD_DIR/DerivedData/Build/Products/Release/$SCHEME.app"

# Hardened runtime is required for notarization. No entitlements are passed on purpose: that leaves the App Sandbox off.
codesign --force --deep --options runtime --timestamp --sign "$APP_SIGN_IDENTITY" "$APP"
codesign --verify --strict --verbose=2 "$APP"

if [ -z "${INSTALLER_SIGN_IDENTITY:-}" ]; then
    echo "Signed app: $APP"
    exit 0
fi

PKG="$BUILD_DIR/$SCHEME.pkg"
productbuild --component "$APP" /Applications --sign "$INSTALLER_SIGN_IDENTITY" "$PKG"

if [ -n "${NOTARY_PROFILE:-}" ]; then
    xcrun notarytool submit "$PKG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$PKG"
fi

echo "Package: $PKG"
