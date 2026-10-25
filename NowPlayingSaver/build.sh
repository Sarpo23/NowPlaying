#!/bin/zsh
# Builds NowPlaying.saver and installs it to ~/Library/Screen Savers.
# Run: ./NowPlayingSaver/build.sh   (pass --no-install to only build)
set -euo pipefail
cd "$(dirname "$0")"

OUT=build/NowPlaying.saver
rm -rf build
mkdir -p "$OUT/Contents/MacOS"
cp Info.plist "$OUT/Contents/"
# Picture shown for the saver in System Settings.
mkdir -p "$OUT/Contents/Resources"
cp Resources/thumbnail.png Resources/thumbnail@2x.png "$OUT/Contents/Resources/"

swiftc -O -parse-as-library -module-name NowPlayingSaver \
    -target arm64-apple-macos26.0 \
    -Xlinker -bundle \
    -framework ScreenSaver -framework SwiftUI \
    -o "$OUT/Contents/MacOS/NowPlayingSaver" \
    NowPlayingSaverView.swift ../PlayerCard.swift

# Ad-hoc is enough: the screen-saver host loads plug-ins without library validation.
codesign --force --sign - "$OUT"

if [[ "${1:-}" != "--no-install" ]]; then
    DEST="$HOME/Library/Screen Savers/NowPlaying.saver"
    mkdir -p "$HOME/Library/Screen Savers"
    rm -rf "$DEST"
    cp -R "$OUT" "$DEST"
    # The screen-saver host caches loaded savers until it restarts.
    killall legacyScreenSaver 2>/dev/null || true
    echo "Installed $DEST"
fi
