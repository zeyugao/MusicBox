#!/bin/bash
set -euo pipefail

: "${RELEASE_TAG:?Missing release tag}"
: "${GITHUB_REPOSITORY:?Missing GitHub repository}"
: "${RUNNER_TEMP:?Missing temporary directory}"
: "${BUILD_CERTIFICATE_BASE64:?Missing Developer ID Application P12}"
: "${P12_PASSWORD:?Missing P12 password}"
: "${APPLE_ID:?Missing notarization Apple ID}"
: "${APPLE_APP_SPECIFIC_PASSWORD:?Missing app-specific password}"
: "${SPARKLE_PRIVATE_KEY:?Missing Sparkle EdDSA private key}"

if [[ ! "$RELEASE_TAG" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    echo 'Use a stable version tag such as v1.1.0.' >&2
    exit 1
fi
version="${RELEASE_TAG#v}"
root="$PWD"
work="$root/build/release"
publish="$work/publish"
private_dir="$(mktemp -d "$RUNNER_TEMP/musicbox-signing.XXXXXX")"
keychain="$private_dir/release.keychain-db"
keychain_password="$(openssl rand -hex 32)"
original_keychains=()
while IFS= read -r entry; do
    entry="${entry#*\"}"
    original_keychains+=("${entry%\"*}")
done < <(security list-keychains -d user)
cleanup() {
    security list-keychains -d user -s "${original_keychains[@]}"
    security delete-keychain "$keychain" 2>/dev/null || true
    rm -rf "$private_dir"
}
trap cleanup EXIT
printf '%s' "$BUILD_CERTIFICATE_BASE64" | base64 --decode > "$private_dir/certificate.p12"
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 21600 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
security import "$private_dir/certificate.p12" -P "$P12_PASSWORD" -k "$keychain" -T /usr/bin/codesign
security list-keychains -d user -s "$keychain" "${original_keychains[@]}"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain"
# Reject old development/ad-hoc certificates before producing a distributable app.
identity="$(security find-identity -v -p codesigning "$keychain" | /usr/bin/grep '"Developer ID Application:' | /usr/bin/cut -d '"' -f 2 || true)"
if [[ -z "$identity" || "$identity" == *$'\n'* ]]; then
    echo 'P12 must contain exactly one valid Developer ID Application identity and its private key.' >&2
    exit 1
fi
# The Developer ID name ends in the ten-character Apple team identifier.
team="${identity##*(}"
team="${team%)}"

xcodebuild -project MusicBox.xcodeproj -scheme MusicBox -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$work/DerivedData" \
    CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=NO \
    MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$version" build

app="$work/DerivedData/Build/Products/Release/MusicBox.app"
framework="$app/Contents/Frameworks/Sparkle.framework"
# Sign inside out; --deep signing would incorrectly propagate app entitlements to helpers.
for helper in XPCServices/Installer.xpc XPCServices/Downloader.xpc Autoupdate Updater.app; do
    codesign --force --sign "$identity" --keychain "$keychain" --options runtime --timestamp \
        --preserve-metadata=entitlements "$framework/Versions/B/$helper"
done
codesign --force --sign "$identity" --keychain "$keychain" --options runtime --timestamp "$framework"
cp MusicBox/MusicBox.entitlements "$private_dir/app.entitlements"
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")"
/usr/libexec/PlistBuddy -c "Set :com.apple.security.temporary-exception.mach-lookup.global-name:0 $bundle_id-spks" "$private_dir/app.entitlements"
/usr/libexec/PlistBuddy -c "Set :com.apple.security.temporary-exception.mach-lookup.global-name:1 $bundle_id-spki" "$private_dir/app.entitlements"
codesign --force --sign "$identity" --keychain "$keychain" --options runtime --timestamp \
    --entitlements "$private_dir/app.entitlements" "$app"
codesign --verify --deep --strict --verbose=2 "$app"

# Keep the app notarized and stapled before creating the exact bytes Sparkle signs.
ditto -c -k --sequesterRsrc --keepParent "$app" "$private_dir/notarization.zip"
xcrun notarytool submit "$private_dir/notarization.zip" --apple-id "$APPLE_ID" \
    --password "$APPLE_APP_SPECIFIC_PASSWORD" --team-id "$team" --wait
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose=2 "$app"
mkdir -p "$publish"
archive="$publish/MusicBox-$version.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$archive"

tools="$work/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin"
printf '%s' "$SPARKLE_PRIVATE_KEY" | "$tools/generate_appcast" --ed-key-file - \
    --download-url-prefix "https://github.com/$GITHUB_REPOSITORY/releases/download/$RELEASE_TAG/" \
    --link "https://github.com/$GITHUB_REPOSITORY/releases/tag/$RELEASE_TAG" \
    --maximum-deltas 0 "$publish"
# generate_appcast only warns for a mismatched key; an unsigned feed must never be published.
signature="$(xmllint --xpath 'string(//*[local-name()="enclosure"]/@*[local-name()="edSignature"])' "$publish/appcast.xml")"
if [[ -z "$signature" ]]; then
    echo 'Appcast is unsigned. SPARKLE_PRIVATE_KEY must match SUPublicEDKey in MusicBox/Info.plist.' >&2
    exit 1
fi
printf '%s' "$SPARKLE_PRIVATE_KEY" | "$tools/sign_update" --ed-key-file - --verify "$archive" "$signature"
ditto -c -k --keepParent "$work/DerivedData/Build/Products/Release/MusicBox.app.dSYM" "$publish/MusicBox-$version-dSYMs.zip"
