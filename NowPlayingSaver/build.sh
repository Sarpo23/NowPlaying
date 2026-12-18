#!/bin/zsh
# Builds NowPlaying.saver.
# - When invoked by Xcode (TARGET_BUILD_DIR set), embeds NowPlaying.saver inside the app's Resources.
# - Standalone: ./NowPlayingSaver/build.sh   (pass --no-install to only build)
set -euo pipefail
cd "$(dirname "$0")"

if [[ -n "${TARGET_BUILD_DIR:-}" && -n "${UNLOCALIZED_RESOURCES_FOLDER_PATH:-}" ]]; then
    WORK="$(mktemp -d)"
    trap 'rm -rf "$WORK"' EXIT
    OUT="$WORK/NowPlaying.saver"
else
    rm -rf build
    OUT="build/NowPlaying.saver"
fi

mkdir -p "$OUT/Contents/MacOS"
cp Info.plist "$OUT/Contents/"
# Picture shown for the saver in System Settings.
mkdir -p "$OUT/Contents/Resources"
cp Resources/thumbnail.png Resources/thumbnail@2x.png "$OUT/Contents/Resources/"

xcrun swiftc -O -parse-as-library -module-name NowPlayingSaver \
    -target arm64-apple-macos26.0 \
    -Xlinker -bundle \
    -framework ScreenSaver -framework SwiftUI \
    -o "$OUT/Contents/MacOS/NowPlayingSaver" \
    NowPlayingSaverView.swift ../PlayerCard.swift ../BibleVerses.swift

# Ad-hoc is enough: the screen-saver host loads plug-ins without library validation.
codesign --force --sign - "$OUT"

if [[ -n "${TARGET_BUILD_DIR:-}" && -n "${UNLOCALIZED_RESOURCES_FOLDER_PATH:-}" ]]; then
    DEST="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/NowPlaying.saver"
    rm -rf "$DEST"
    mkdir -p "$(dirname "$DEST")"
    cp -R "$OUT" "$DEST"
elif [[ "${1:-}" != "--no-install" ]]; then
    DEST="$HOME/Library/Screen Savers/NowPlaying.saver"
    mkdir -p "$HOME/Library/Screen Savers"
    rm -rf "$DEST"
    cp -R "$OUT" "$DEST"
    # The screen-saver host caches loaded savers until it restarts.
    killall legacyScreenSaver 2>/dev/null || true
    echo "Installed $DEST"
fi
