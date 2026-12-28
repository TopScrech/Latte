#!/usr/bin/env bash

set -euo pipefail

PROJECT="Latte"
SCHEME="Latte"
NOTARY_PROFILE="AC_NOTARY"
TEAM_ID="8FQUA2F388"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/developer-id-signing.sh"
select_g2_identity

if ! xcodebuild -version >/dev/null 2>&1; then
    echo "xcodebuild is unavailable"
    echo "The active developer directory is likely set to Command Line Tools instead of full Xcode"
    echo "Fix it with:"
    echo "  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
    exit 1
fi

cd "$PROJECT_DIR"

ARCH="$HOME/Downloads/$PROJECT.xcarchive"
APP="$HOME/Downloads/$PROJECT.app"
VERSION="$(xcodebuild -project "./$PROJECT.xcodeproj" -scheme "$SCHEME" -configuration Release -showBuildSettings 2>/dev/null | awk -F " = " '/MARKETING_VERSION/ { print $2; exit }')"
ZIP="$HOME/Downloads/$PROJECT-$VERSION.zip"
DMG="$HOME/Downloads/$PROJECT-$VERSION.dmg"
STAGING="$(mktemp -d "${TMPDIR:-/tmp}/${PROJECT}DMG.XXXXXX")"

if [ -z "$VERSION" ]; then
    echo "Could not determine MARKETING_VERSION"
    exit 1
fi

echo "Project: $PROJECT_DIR"

cleanup() {
    rm -rf "$STAGING"
}
trap cleanup EXIT

submit_and_wait() {
    local file="$1"
    local label="$2"
    local submission
    local submission_id
    local result
    local status

    echo
    echo "Submitting $label for notarization..."
    submission="$(xcrun notarytool submit "$file" \
        --keychain-profile "$NOTARY_PROFILE" \
        --no-wait \
        --output-format json)"
    echo "$submission"

    submission_id="$(printf "%s" "$submission" | plutil -extract id raw -o - -- -)"

    echo
    echo "Waiting for $label notarization..."
    result="$(xcrun notarytool wait "$submission_id" \
        --keychain-profile "$NOTARY_PROFILE" \
        --timeout 30m \
        --output-format json)"
    echo "$result"

    status="$(printf "%s" "$result" | plutil -extract status raw -o - -- -)"
    if [ "$status" != "Accepted" ]; then
        echo
        echo "$label notarization failed"
        xcrun notarytool log "$submission_id" --keychain-profile "$NOTARY_PROFILE"
        exit 1
    fi
}

rm -rf "$ARCH" "$APP"
rm -f "$ZIP" "$DMG"

xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null

xcodebuild \
    -project "./$PROJECT.xcodeproj" \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination "generic/platform=macOS" \
    archive \
    -archivePath "$ARCH"

cp -R "$ARCH/Products/Applications/$PROJECT.app" "$APP"

xattr -cr "$APP"

# Re-signing drops entitlements, including App Sandbox, unless they are preserved
codesign --force --deep --timestamp --options runtime --preserve-metadata=entitlements --sign "$IDENTITY" "$APP"

if [ "$(codesign --display --entitlements - --xml "$APP" 2>/dev/null | plutil -extract 'com\.apple\.security\.app-sandbox' raw -o - -- -)" != "true" ]; then
    echo "App Sandbox entitlement is missing: $APP" >&2
    exit 1
fi

verify_g2_signature "$APP"

ditto -c -k --keepParent "$APP" "$ZIP"
submit_and_wait "$ZIP" "zip"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=2 "$APP"

# Include the stapled app in both downloadable assets
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
ditto -x -k "$ZIP" "$STAGING/zip-check"
verify_g2_signature "$STAGING/zip-check/$PROJECT.app"
xcrun stapler validate "$STAGING/zip-check/$PROJECT.app"
rm -rf "$STAGING/zip-check"

ditto "$APP" "$STAGING/$PROJECT.app"
ln -s /Applications "$STAGING/Applications"

hdiutil create \
    -volname "$PROJECT $VERSION" \
    -srcfolder "$STAGING" \
    -ov \
    -format UDZO \
    "$DMG"

codesign --force --timestamp --sign "$IDENTITY" "$DMG"
verify_g2_signature "$DMG" no

submit_and_wait "$DMG" "dmg"

echo
echo "Stapling dmg..."
xcrun stapler staple "$DMG"

echo
echo "Validating dmg..."
xcrun stapler validate "$DMG"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"

rm -rf "$ARCH"
rm -rf "$APP"

echo
echo "Zip: $ZIP"
echo "DMG: $DMG"
echo "Deleted: $APP"
