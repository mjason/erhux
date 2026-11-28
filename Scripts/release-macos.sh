#!/bin/bash
set -euo pipefail

if [[ $# -ne 4 || ! $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! $2 =~ ^[1-9][0-9]*$ || ! $3 =~ ^(verify|sign)$ ]]; then
    echo "Usage: $0 <major.minor.patch> <increasing build number> <verify|sign> <output directory>" >&2
    exit 2
fi

version=$1
build=$2
mode=$3
mkdir -p "$4"
output=$(cd "$4" && pwd)
cd "$(dirname "$0")/.."
python3 Scripts/update-appcast.py updates/appcast.xml "$version" "$build"
xcodebuild -version

archive="$output/ErhuX.xcarchive"
signing_args=(CODE_SIGNING_ALLOWED=NO)
if [[ "$mode" == sign ]]; then
    : "${ERHUX_APPLE_TEAM:?Set the APPLE_TEAM_ID environment variable in GitHub}"
    : "${DEVELOPER_ID_P12_BASE64:?Set the DEVELOPER_ID_P12_BASE64 secret in GitHub}"
    : "${DEVELOPER_ID_P12_PASSWORD:?Set the DEVELOPER_ID_P12_PASSWORD secret in GitHub}"
    : "${NOTARY_API_KEY:?Set the NOTARY_API_KEY secret in GitHub}"
    : "${NOTARY_KEY_ID:?Set the NOTARY_KEY_ID secret in GitHub}"
    : "${NOTARY_ISSUER_ID:?Set the NOTARY_ISSUER_ID secret in GitHub}"
    : "${SPARKLE_ED25519_PRIVATE_KEY:?Set the SPARKLE_ED25519_PRIVATE_KEY secret in GitHub}"
    sparkle_private_key=$SPARKLE_ED25519_PRIVATE_KEY
    unset SPARKLE_ED25519_PRIVATE_KEY

    umask 077
    secrets=$(mktemp -d "${RUNNER_TEMP:-/tmp}/erhux-signing.XXXXXX")
    keychain="$secrets/signing.keychain-db"
    original_keychains=()
    while IFS= read -r path; do
        original_keychains+=("$path")
    done < <(security list-keychains -d user | sed -E 's/^[[:space:]]*"([^"]*)"$/\1/')
    cleanup() {
        security list-keychains -d user -s "${original_keychains[@]}" || true
        security delete-keychain "$keychain" 2>/dev/null || true
        rm -rf "$secrets"
    }
    trap cleanup EXIT

    keychain_password=$(openssl rand -hex 24)
    printf '%s' "$DEVELOPER_ID_P12_BASE64" | base64 -D > "$secrets/developer-id.p12"
    printf '%s\n' "$NOTARY_API_KEY" > "$secrets/notary.p8"
    security create-keychain -p "$keychain_password" "$keychain"
    security set-keychain-settings -lut 21600 "$keychain"
    security unlock-keychain -p "$keychain_password" "$keychain"
    security import "$secrets/developer-id.p12" -k "$keychain" -P "$DEVELOPER_ID_P12_PASSWORD" -T /usr/bin/codesign
    security set-key-partition-list -S apple-tool:,apple: -s -k "$keychain_password" "$keychain"
    security list-keychains -d user -s "$keychain" "${original_keychains[@]}"
    rm "$secrets/developer-id.p12"
    unset DEVELOPER_ID_P12_BASE64 DEVELOPER_ID_P12_PASSWORD NOTARY_API_KEY keychain_password

    if ! security find-identity -v -p codesigning "$keychain" | grep 'Developer ID Application:'; then
        echo "The signing keychain has no valid Developer ID Application identity." >&2
        exit 1
    fi
    signing_args=(CODE_SIGN_STYLE=Manual 'CODE_SIGN_IDENTITY=Developer ID Application'
        "DEVELOPMENT_TEAM=$ERHUX_APPLE_TEAM")
fi

xcodebuild archive -project ErhuX.xcodeproj -scheme ErhuX-macOS -configuration Release \
    -destination 'generic/platform=macOS' -archivePath "$archive" \
    -skipMacroValidation -skipPackagePluginValidation -onlyUsePackageVersionsFromResolvedFile \
    "MARKETING_VERSION=$version" "CURRENT_PROJECT_VERSION=$build" \
    'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO "${signing_args[@]}"

app="$archive/Products/Applications/ErhuX.app"
[[ $(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist") == "$version" ]]
[[ $(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist") == "$build" ]]
architectures=$(lipo -archs "$app/Contents/MacOS/ErhuX")
if [[ " $architectures " != *" arm64 "* || " $architectures " != *" x86_64 "* ]]; then
    echo "Expected arm64 and x86_64 in ErhuX, got: $architectures" >&2
    exit 1
fi
echo "Built ErhuX $version ($build) for $architectures"
if [[ "$mode" == verify ]]; then
    exit 0
fi

cat > "$output/ExportOptions.plist" <<EOF2
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>destination</key><string>export</string>
    <key>signingStyle</key><string>manual</string>
    <key>signingCertificate</key><string>Developer ID Application</string>
    <key>teamID</key><string>$ERHUX_APPLE_TEAM</string>
</dict>
</plist>
EOF2
xcodebuild -exportArchive -archivePath "$archive" -exportPath "$output/export" \
    -exportOptionsPlist "$output/ExportOptions.plist"

app="$output/export/ErhuX.app"
codesign --verify --deep --strict "$app"
codesign -dv --verbose=4 "$app" 2>&1 | grep '^Authority=Developer ID Application:'
codesign -dv --verbose=4 "$app" 2>&1 | grep -Fx "TeamIdentifier=$ERHUX_APPLE_TEAM"

notary_zip="$output/ErhuX-for-notarization.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$notary_zip"
xcrun notarytool submit "$notary_zip" --key "$secrets/notary.p8" \
    --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID" --wait --timeout 15m \
    --output-format json | tee "$output/notarization.json"
if ! jq -e '.status == "Accepted"' "$output/notarization.json" > /dev/null; then
    echo "Apple notarization was not accepted." >&2
    exit 1
fi
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl --assess --type execute --verbose "$app"

zip="$output/ErhuX-$version-macOS.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"

sparkle_archive="$output/Sparkle-2.10.1.tar.xz"
curl -fsSL --retry 3 --max-time 60 \
    https://github.com/sparkle-project/Sparkle/releases/download/2.10.1/Sparkle-2.10.1.tar.xz \
    -o "$sparkle_archive"
echo "1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27  $sparkle_archive" | shasum -a 256 -c
tar -xf "$sparkle_archive" -C "$output" bin/sign_update
signature=$(printf '%s\n' "$sparkle_private_key" | "$output/bin/sign_update" --ed-key-file - -p "$zip")
unset sparkle_private_key

public_key=$(plutil -extract SUPublicEDKey raw "$app/Contents/Info.plist")
xcrun swift - "$zip" "$signature" "$public_key" <<'SWIFT'
import CryptoKit
import Foundation

let arguments = CommandLine.arguments
let file = try Data(contentsOf: URL(fileURLWithPath: arguments[1]))
guard let signature = Data(base64Encoded: arguments[2]),
      let publicKey = Data(base64Encoded: arguments[3]),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
      key.isValidSignature(signature, for: file) else {
    fatalError("The Sparkle signature does not match the public key embedded in ErhuX.")
}
SWIFT
printf '%s\n' "$signature" > "$output/sparkle-signature"
