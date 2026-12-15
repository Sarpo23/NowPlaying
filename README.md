<div align="center">

<img src="Assets.xcassets/AppIcon.appiconset/icon_256.png" width="120" height="120" alt="NowPlaying App Icon" />

# NowPlaying

**Your music, seamlessly integrated into macOS.**  
A native desktop widget, Lock Screen player card, and ambient screen saver for **Apple Music** and **Spotify** — built with Swift, SwiftUI, and WidgetKit.

[![macOS](https://img.shields.io/badge/macOS-26.5%2B-000000?style=flat-square&logo=apple&logoColor=white)](https://github.com/Sarpo23/NowPlaying/releases)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-222222?style=flat-square&logo=apple&logoColor=white)](https://github.com/Sarpo23/NowPlaying/releases)
[![Swift](https://img.shields.io/badge/Swift-SwiftUI%20%2B%20WidgetKit-F05138?style=flat-square&logo=swift&logoColor=white)](https://developer.apple.com/swift/)
[![Release](https://img.shields.io/github/v/release/Sarpo23/NowPlaying?style=flat-square&color=1f6feb&label=Latest%20Release)](https://github.com/Sarpo23/NowPlaying/releases)

[Features](#-features) • [Highlights](#-thoughtful-details) • [Installation](#-installation) • [Building from Source](#-building-from-source) • [Architecture](#-architecture)

</div>

---

## ✨ Features

<table>
  <tr>
    <td width="33%" valign="top">
      <h3>🖥️ Desktop Widget</h3>
      <p>Available in <strong>Small</strong>, <strong>Medium</strong>, and <strong>Large</strong> sizes with live artwork and dual customizable world clocks.</p>
      <ul>
        <li>Custom clock size, weight &amp; 12/24h format</li>
        <li>Card or full-bleed artwork layout</li>
        <li>Custom blurred wallpaper backdrop</li>
        <li>Click track to open player, clocks for Settings</li>
      </ul>
    </td>
    <td width="33%" valign="top">
      <h3>🔒 Lock Screen Card</h3>
      <p>Floats cleanly over the macOS Lock Screen with full playback control whenever your screen saver locks the Mac.</p>
      <ul>
        <li>Play/pause, skip, scrub &amp; favorite toggle</li>
        <li>Interactive <strong>Up Next</strong> queue &amp; audio output picker</li>
        <li>Auto-hides on manual lock or display wake</li>
        <li>Atomic unlock transition with zero stutter</li>
      </ul>
    </td>
    <td width="33%" valign="top">
      <h3>🌌 Ambient Screen Saver</h3>
      <p>A native <code>NowPlaying.saver</code> that turns your album art into a soft, slowly drifting color field.</p>
      <ul>
        <li>Engineered for battery life (~0.4 W draw)</li>
        <li>Drifting cover wall of played tracks when idle</li>
        <li>Seamless handoff with macOS's native clock</li>
        <li>One-click install &amp; auto-sync from Settings</li>
      </ul>
    </td>
  </tr>
</table>

---

## 💡 Thoughtful Details

- **🏆 Gold Look for Starred Songs** — Starred Apple Music tracks glow in warm gold across the desktop widget's title and edges, the Lock Screen card, and the screen saver's ambient halo.
- **🎧 Smart Media Keys (Zero AirPods Hijacking)** — When the screen saver starts with music paused, pressing the keyboard **Play** key resumes the song shown on screen instead of a paused browser tab — staying completely silent so your AirPods are never pulled away from your iPhone or iPad.
- **⚡ Battery-First Architecture** — Runs at `0.0%` CPU when idle, pauses artwork decoding while unlocked, and renders screen saver backdrops at low GPU overhead.
- **🔄 Built-in Automatic Updates** — Checks GitHub Releases once a day (or on demand in **Settings → Check for Updates**) to download, replace, sync the screen saver, and relaunch in one click.

---

## 📦 Installation

1. Download the latest **`NowPlaying.zip`** from [**GitHub Releases**](https://github.com/Sarpo23/NowPlaying/releases).
2. Unzip and drag **`NowPlaying.app`** into `/Applications`.
3. Open **NowPlaying** and grant **Automation** permission when prompted so it can read Apple Music / Spotify.
4. Add the **NowPlaying** widget from the macOS Desktop Widget gallery, and optionally install the bundled screen saver in **Settings → Screen Saver**.

> [!NOTE]
> Because NowPlaying is distributed directly outside the Mac App Store, macOS may ask you to confirm on first launch. Open **System Settings → Privacy & Security** and click **Open Anyway** once.

---

## 🛠️ Building from Source

<details>
<summary><strong>Build, install &amp; release commands</strong></summary>

<br />

Always build the **Release** configuration (Debug builds depend on Xcode's debug dylib and won't launch standalone):

```sh
xcodebuild -project NowPlaying.xcodeproj \
  -scheme NowPlaying \
  -configuration Release \
  -allowProvisioningUpdates build
```

Install the freshly built app and refresh the WidgetKit extension:

```sh
pkill -x NowPlaying; rm -rf /Applications/NowPlaying.app
cp -R ~/Library/Developer/Xcode/DerivedData/NowPlaying-*/Build/Products/Release/NowPlaying.app /Applications/
open /Applications/NowPlaying.app; pkill -x NowPlayingWidgetExtension
```

Publish a new GitHub Release in one command:

```sh
./release.sh 1.1 "What's new in 1.1"
```

</details>

---

## 🧩 Architecture

<details>
<summary><strong>Project file overview</strong></summary>

<br />

| File / Folder | Purpose |
| :--- | :--- |
| `MusicPoller.swift` | Polls Apple Music & Spotify state, artwork, idle logic, and silent media-key ownership. |
| `LockScreenPlayer.swift` | Lock-screen `NSPanel` cards hosted on an atomic SkyLight lock-screen space. |
| `ScreenSaverBridge.swift` | Syncs current track state, artwork, and played-cover history to `NowPlaying.saver`. |
| `PlayerCard.swift` | Shared SwiftUI card, blurred color field backdrop, glow, and focus-pull cover transitions. |
| `NowPlayingSaver/` | Native macOS screen saver bundle (`NowPlaying.saver`). |
| `WidgetFace.swift` & `NowPlayingWidget/` | Desktop WidgetKit extension and live Settings preview. |
| `SettingsView.swift` | Preferences window (Widget, Lock Screen, Screen Saver, and Updates). |
| `AppUpdater.swift` | Lightweight self-updater backed by GitHub Releases. |
| `NowPlayingArtworkHelper/` | MediaRemote helper for streamed artwork, queue inspection, and active-player detection. |

</details>

---

<div align="center">
  <sub>Built for macOS • Apple Music &amp; Spotify</sub>
</div>
