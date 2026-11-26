#!/bin/bash
set -euo pipefail

if [[ $# -ne 2 || ! $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! $2 =~ ^[1-9][0-9]*$ ]]; then
    echo "Usage: $0 <major.minor.patch> <increasing build number>" >&2
    exit 2
fi

version=$1
build=$2
tag="v$version"
repo=mjason/erhux
: "${ERHUX_APPLE_TEAM:?Set ERHUX_APPLE_TEAM to your Apple Developer team ID}"
: "${SPARKLE_TOOLS:?Set SPARKLE_TOOLS to the bin directory of the Sparkle release tools}"
sparkle_tools=$(cd "$SPARKLE_TOOLS" && pwd)

cd "$(dirname "$0")/.."
if [[ $(git branch --show-current) != main || -n $(git status --porcelain) ]]; then
    echo "Release from a clean main branch." >&2
    exit 1
fi

commit=$(git rev-parse HEAD)
remote_commit=$(gh api "repos/$repo/git/ref/heads/main" --jq .object.sha)
if [[ $commit != "$remote_commit" ]]; then
    echo "Push the release source to $repo main first." >&2
    exit 1
fi

public_key=$(/usr/libexec/PlistBuddy -c 'Print SUPublicEDKey' Config/Info-macOS.plist)
if [[ $("$sparkle_tools/generate_keys" --account ErhuX -p) != "$public_key" ]]; then
    echo "The ErhuX Sparkle key in Keychain does not match the app." >&2
    exit 1
fi

appcast=updates/appcast.xml
python3 Scripts/update-appcast.py "$appcast" "$version" "$build"

mkdir -p .build/releases
output=$(mktemp -d "$PWD/.build/releases/$tag.XXXXXX")
echo "Release files: $output"
archive="$output/ErhuX.xcarchive"
destination=upload
if [[ -n ${ERHUX_NOTARY_PROFILE:-} ]]; then
    destination=export
fi
cat > "$output/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>destination</key><string>$destination</string>
    <key>signingStyle</key><string>automatic</string>
    <key>teamID</key><string>$ERHUX_APPLE_TEAM</string>
</dict>
</plist>
EOF

xcodebuild archive -project ErhuX.xcodeproj -scheme ErhuX-macOS -configuration Release \
    -destination 'generic/platform=macOS' -archivePath "$archive" \
    -allowProvisioningUpdates -skipPackagePluginValidation \
    "DEVELOPMENT_TEAM=$ERHUX_APPLE_TEAM" "MARKETING_VERSION=$version" \
    "CURRENT_PROJECT_VERSION=$build" 'ARCHS=arm64 x86_64' ONLY_ACTIVE_ARCH=NO

export_args=(-exportArchive -archivePath "$archive"
    -exportOptionsPlist "$output/ExportOptions.plist" -allowProvisioningUpdates)
if [[ $destination == upload ]]; then
    xcodebuild "${export_args[@]}"
    attempts=0
    until xcodebuild -exportNotarizedApp -archivePath "$archive" -exportPath "$output/export" \
        > "$output/notary-export.log" 2>&1; do
        attempts=$((attempts + 1))
        if [[ $attempts -ge 60 ]]; then
            cat "$output/notary-export.log" >&2
            exit 1
        fi
        sleep 15
    done
else
    xcodebuild "${export_args[@]}" -exportPath "$output/export"
fi

app="$output/export/ErhuX.app"
codesign --verify --deep --strict "$app"
codesign -dv --verbose=4 "$app" 2>&1 | grep '^Authority=Developer ID Application:'
architectures=$(lipo -archs "$app/Contents/MacOS/ErhuX")
if [[ " $architectures " != *" arm64 "* || " $architectures " != *" x86_64 "* ]]; then
    echo "Expected arm64 and x86_64 in ErhuX, got: $architectures" >&2
    exit 1
fi

if [[ $destination == export ]] && ! xcrun stapler validate "$app"; then
    notary_zip="$output/ErhuX-for-notarization.zip"
    ditto -c -k --sequesterRsrc --keepParent "$app" "$notary_zip"
    xcrun notarytool submit "$notary_zip" --keychain-profile "$ERHUX_NOTARY_PROFILE" --wait
    xcrun stapler staple "$app"
fi
xcrun stapler validate "$app"
spctl --assess --type execute --verbose "$app"

zip="$output/ErhuX-$version-macOS.zip"
ditto -c -k --sequesterRsrc --keepParent "$app" "$zip"
signature=$("$sparkle_tools/sign_update" --account ErhuX -p "$zip")
"$sparkle_tools/sign_update" --account ErhuX --verify "$zip" "$signature"

next_appcast="$output/appcast.xml"
cp "$appcast" "$next_appcast"
python3 Scripts/update-appcast.py "$next_appcast" "$version" "$build" \
    --archive "$zip" --signature "$signature"

gh release create "$tag" "$zip" --repo "$repo" --target "$commit" \
    --title "ErhuX $version" --generate-notes

cp "$next_appcast" "$appcast"
git add "$appcast"
git commit -m "Publish macOS $version in the update feed"
git -c credential.helper= -c 'credential.helper=!gh auth git-credential' \
    push "https://github.com/$repo.git" HEAD:main
