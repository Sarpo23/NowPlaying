#!/bin/zsh
# Builds the artwork helper library and copies it, with its perl loader, into the app's
# Resources. Run by Xcode as a build phase of the NowPlaying target.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
dest="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
mkdir -p "$dest"
xcrun clang -O2 -fobjc-arc -dynamiclib -arch arm64 -mmacosx-version-min=26.0 \
    -framework Foundation -o "$dest/libNowPlayingArtwork.dylib" "$here/NowPlayingArtwork.m"
cp "$here/now-playing-artwork.pl" "$dest/now-playing-artwork.pl"
