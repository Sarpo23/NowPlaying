#!/bin/zsh
set -euo pipefail

# Builds a Release NowPlaying.app, packages it into NowPlaying.zip (preserving signatures),
# and publishes it to GitHub Releases so installed copies can self-update in one click.
#
# Usage:
#   ./release.sh 1.1 "Fixed AirPods switching and unlock stutter"

if [ $# -lt 1 ]; then
    echo "Usage: $0 <version> [release notes]" >&2
    exit 1
fi

VERSION="$1"
NOTES="${2:-NowPlaying $VERSION}"

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

BRANCH="$(git rev-parse --abbrev-ref HEAD)"
if [ "$BRANCH" = "latin-grammy-gold" ]; then
    TAG="latin-grammy-v${VERSION}"
    TITLE="NowPlaying ${VERSION} (Latin Grammy)"
else
    TAG="v${VERSION}"
    TITLE="NowPlaying ${VERSION}"
fi

echo "Branch:  $BRANCH"
echo "Tag:     $TAG"
echo "Version: $VERSION"

# Bump MARKETING_VERSION in the Xcode project so the built bundle matches the release tag.
PBXPROJ="$ROOT/NowPlaying.xcodeproj/project.pbxproj"
python3 - "$PBXPROJ" "$VERSION" <<'PY'
import re, sys
path, version = sys.argv[1], sys.argv[2]
text = open(path, "r", encoding="utf-8").read()
updated = re.sub(r"(MARKETING_VERSION\s*=\s*)[^;]+;", rf"\g<1>{version};", text)
open(path, "w", encoding="utf-8").write(updated)
PY

echo "Building Release..."
xcodebuild -project "$ROOT/NowPlaying.xcodeproj" -scheme NowPlaying -configuration Release -allowProvisioningUpdates build >/tmp/nowplaying-release-build.log

BUILT_DIR=$(xcodebuild -project "$ROOT/NowPlaying.xcodeproj" -scheme NowPlaying -configuration Release -showBuildSettings 2>/dev/null | awk -F ' = ' '$1 ~ /BUILT_PRODUCTS_DIR$/ { dir = $2 } END { print dir }')
APP_PATH="$BUILT_DIR/NowPlaying.app"
if [ ! -d "$APP_PATH" ]; then
    echo "Error: Built NowPlaying.app not found." >&2
    exit 1
fi

STAGING="$(mktemp -d /tmp/nowplaying-release-XXXXXX)"
trap 'rm -rf "$STAGING"' EXIT

ZIP_PATH="$STAGING/NowPlaying.zip"
echo "Packaging $APP_PATH -> $ZIP_PATH"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"

echo "Publishing GitHub Release $TAG..."
gh release create "$TAG" "$ZIP_PATH" \
    --repo Sarpo23/NowPlaying \
    --title "$TITLE" \
    --notes "$NOTES"

echo "Done! Published $TAG."
