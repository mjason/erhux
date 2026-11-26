#!/bin/bash
set -euo pipefail

if [[ $# -ne 3 || ! $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! $2 =~ ^[1-9][0-9]*$ ]]; then
    echo "Usage: $0 <major.minor.patch> <build number> <signed release directory>" >&2
    exit 2
fi

version=$1
build=$2
output=$(cd "$3" && pwd)
tag="v$version"
repo=mjason/erhux
zip="$output/ErhuX-$version-macOS.zip"
signature=$(cat "$output/sparkle-signature")
cd "$(dirname "$0")/.."
source_commit=$(git rev-parse HEAD)

git fetch origin main
if [[ $(git rev-parse FETCH_HEAD) != "$source_commit" ]]; then
    echo "main changed after this workflow started. Start a new run from the latest main." >&2
    exit 1
fi

appcast=updates/appcast.xml
python3 Scripts/update-appcast.py "$appcast" "$version" "$build" --archive "$zip" --signature "$signature"
git -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
    commit -m "Publish macOS $version in the update feed" -- "$appcast"

if gh release view "$tag" --repo "$repo" --json tagName >/dev/null 2>&1; then
    tag_commit=$(gh api "repos/$repo/commits/$tag" --jq .sha)
    if [[ "$tag_commit" != "$source_commit" ]]; then
        echo "The existing $tag release points to a different source commit." >&2
        exit 1
    fi
else
    gh release create "$tag" "$zip" --repo "$repo" --target "$source_commit" \
        --title "ErhuX $version" --generate-notes
fi
digest=$(shasum -a 256 "$zip" | awk '{print $1}')
remote_digest=$(gh release view "$tag" --repo "$repo" --json isDraft,isPrerelease,assets \
    --jq "select(.isDraft == false and .isPrerelease == false) | .assets[] | select(.name == \"ErhuX-$version-macOS.zip\") | .digest")
if [[ "$remote_digest" != "sha256:$digest" ]]; then
    echo "GitHub did not return the expected digest for the release ZIP." >&2
    exit 1
fi
git -c credential.helper= -c 'credential.helper=!gh auth git-credential' push origin HEAD:main
