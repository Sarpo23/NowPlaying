# NowPlaying

A lightweight, native macOS companion for **Apple Music** and **Spotify** that brings what you're listening to across three surfaces: a **desktop widget**, a **Lock Screen player card**, and an ambient **screen saver** — built with Swift, SwiftUI, and WidgetKit with a strong focus on minimal design and low battery impact.

## Features

- **Desktop Widget (Small, Medium & Large)**
  - Displays the current track, album artwork, and dual customizable world clocks.
  - Configurable clock size, weight, 12/24-hour format, custom blurred background image, and full-bleed or card cover layout.
  - Clicking the song opens your active player; clicking the clocks opens Settings.
- **Lock Screen Player Card**
  - Appears cleanly over the macOS Lock Screen when locked via the screen saver, with full playback controls (play/pause, next, previous, scrubbing, favorite toggle, Up Next queue, and audio output / volume picker).
  - Automatically hides on manual lock or display wake to keep your regular lock screen uncluttered, and lowers atomically on unlock for stutter-free transitions.
- **Ambient Screen Saver (`NowPlaying.saver`)**
  - Renders a softly blurred, slowly drifting color field derived from the current album cover (~0.4 W power draw).
  - Switches to a drifting cover wall of your recently played tracks when idle.
- **Gold Highlight for Starred Songs**
  - Starred Apple Music tracks get a subtle gold glow, edge accent, and halo across the widget, Lock Screen card, and screen saver.
- **Smart Media Keys (Zero AirPods Hijacking)**
  - When the screen saver activates with music paused, pressing the keyboard Play key resumes the song shown on screen instead of a paused browser tab — without waking audio hardware or pulling AirPods away from your iPhone or iPad.
- **Built-in Automatic Updates**
  - Checks GitHub Releases once a day (or on demand from Settings) to download, install, and relaunch in one click, keeping the embedded screen saver in sync.

## Requirements

- **macOS 26.5+** (Apple Silicon)
- **Apple Music** and/or **Spotify**

## Installation

1. Download the latest `NowPlaying.zip` from [Releases](https://github.com/Sarpo23/NowPlaying/releases).
2. Unzip and drag `NowPlaying.app` to `/Applications`.
3. Launch `NowPlaying` (on first launch, allow it in **System Settings → Privacy & Security** and grant Automation permission for Apple Music / Spotify).
4. Add the **NowPlaying** widget from the macOS Desktop Widget gallery, and optionally install the bundled screen saver from **Settings → Screen Saver**.

## Building from Source

Always build the **Release** configuration:

```sh
xcodebuild -project NowPlaying.xcodeproj -scheme NowPlaying -configuration Release -allowProvisioningUpdates build
```

Install the built app and refresh the widget extension:

```sh
pkill -x NowPlaying; rm -rf /Applications/NowPlaying.app
cp -R ~/Library/Developer/Xcode/DerivedData/NowPlaying-*/Build/Products/Release/NowPlaying.app /Applications/
open /Applications/NowPlaying.app; pkill -x NowPlayingWidgetExtension
```

To publish a new GitHub Release in one command:

```sh
./release.sh 1.1 "Release notes"
```

## Project Structure

| File / Folder | Description |
|---|---|
| `MusicPoller.swift` | Polls Apple Music / Spotify state, artwork, idle timeout, and silent media-key ownership. |
| `LockScreenPlayer.swift` | Lock-screen `NSPanel` cards rendered on a SkyLight lock-screen space. |
| `ScreenSaverBridge.swift` | Syncs current track state, artwork, and played-cover history to `NowPlaying.saver`. |
| `PlayerCard.swift` | Shared SwiftUI card, backdrop blur, glow, and cover transitions used by both app and saver. |
| `NowPlayingSaver/` | Native macOS screen saver bundle (`NowPlaying.saver`). |
| `WidgetFace.swift` & `NowPlayingWidget/` | Desktop WidgetKit extension and live Settings preview. |
| `SettingsView.swift` | Preferences window (Widget, Lock Screen, Screen Saver, and Updates). |
| `AppUpdater.swift` | Lightweight self-updater backed by GitHub Releases. |
| `NowPlayingArtworkHelper/` | MediaRemote helper for streamed artwork, queue inspection, and active-player detection. |
