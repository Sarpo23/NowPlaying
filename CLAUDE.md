# NowPlaying — context for Claude

Personal macOS app by the user (Samuel; non-technical, speaks Spanish — answer in Spanish,
but the app's UI text and code comments are in English). Shows what Apple Music / Spotify is
playing in three places: a **desktop widget**, a **card on the lock screen**, and its own
**screen saver**. Mac: MacBook Pro M5 Pro (built-in 3456×2234, 120 Hz) + often an **ASUS VG35V**
ultrawide (3440×1440 @100 Hz, run in HiDPI "looks like 3440×1440" via BetterDisplay). macOS 27
beta. The user cares a lot about battery and about the look — measure, don't guess, and never
ship a visual change without checking it (see "Testing" below).

## Build & install (always Release)

```sh
xcodebuild -project NowPlaying.xcodeproj -scheme NowPlaying -configuration Release -allowProvisioningUpdates build
pkill -x NowPlaying; rm -rf /Applications/NowPlaying.app
cp -R ~/Library/Developer/Xcode/DerivedData/NowPlaying-*/Build/Products/Release/NowPlaying.app /Applications/
open /Applications/NowPlaying.app; pkill -x NowPlayingWidgetExtension   # widget keeps old code otherwise
```

- **Never install the Debug build**: it depends on Xcode's debug dylib and won't open from /Applications.
- **Screen saver** is not an Xcode target for development: `./NowPlayingSaver/build.sh` compiles
  `NowPlayingSaverView.swift + PlayerCard.swift + BibleVerses.swift` with swiftc, ad-hoc signs, installs to
  `~/Library/Screen Savers/`. Then `pkill -f legacyScreenSaver` so the next start loads it.
  (Xcode also embeds a copy in the app for the Settings "Install screen saver" button.)
- **Signing**: manual, no provisioning profile, app group `88C626N4HN.samuel.NowPlaying`
  (team-prefixed, so a free Apple account works without 7-day profiles). Don't switch to
  Automatic signing or a `group.` ID. Certs expire 2027; the fix then is a rebuild with a new cert.
- Commit/push only when the user says so (they usually do after confirming it works). Branch: `main`.

## Files

| File | What it is |
|---|---|
| `MusicPoller.swift` | Reads Music/Spotify via AppleScript (+ change notifications), artwork, idle logic (`idleAfter`, `pausedSince`), sends commands (`perform`), `claimMediaKeys()`. Writes the widget's shared state. |
| `LockScreenPlayer.swift` | Lock-screen card (one `NSPanel` per display, moved onto a SkyLight space at absolute level **400**), when it shows (see rules below), and `LockScreenWallpaper` (cover-as-wallpaper swap). |
| `ScreenSaverBridge.swift` | Writes `~/Library/Application Support/NowPlaying/ScreenSaver/state.json` + the current cover for the saver; syncs the idle cover wall (`history/`, `played/`). |
| `BibleVerses.swift` | Hidden verse behind the cover + `TrackpadHaptic` (see below). Shared by app and saver. |
| `PlayerCard.swift` | **Shared by app and saver**: `LockScreenModel`, `LockScreenPlayerView` (the card), `CoverBackdrop` (blurred colour field + vignette/grain), `CoverGlow`, `CoverTransitionView` (the "focus pull" cover change). |
| `NowPlayingSaver/NowPlayingSaverView.swift` | The screen saver: backdrop (`SaverBackdropView`), idle cover wall (`CoverWallView`), card. |
| `WidgetFace.swift` | **Shared by app and widget**: the widget's look (small/medium/large); Settings shows the same view as preview. |
| `NowPlayingWidget/` | WidgetKit extension. |
| `SettingsView.swift` | Settings window (tabs Widget / Lock Screen / Screen Saver). Self-sizing via `onGeometryChange` — **don't** set `NSHostingController.sizingOptions` (AppKit constraint-loop crash). |
| `NowPlayingArtworkHelper/` | dylib + perl loader that reads artwork from MediaRemote (streamed tracks often expose no artwork to AppleScript). |

Settings live in the app-group defaults (`UserDefaults(suiteName: MusicPoller.groupID)`), e.g.
`lockScreenPlayerEnabled` (ON), `lockScreenWallpaperEnabled` (ON), `idleMinutes`,
`wallSource`/`wallPlaylist`, `saverMotion`, `clockGrowsWhenIdle`.

## Lock screen — the rules the user chose (don't change without asking)

The card shows only when **all** hold (`LockScreenPlayer.updateVisibility`):
1. Mac is locked, the setting is on, a song is active (playing, or paused < `idleMinutes`).
2. **The lock involved the screen saver** (`lockInvolvedSaver`): the saver locked the Mac (idle,
   or started by hand — password is required immediately, so the saver always locks) or the
   saver started while locked. **A manual lock (Lock Screen button / shortcut) → plain lock screen.**
3. **The displays haven't woken up since the lock** (`plainLockScreenUntilUnlock`): after the
   screen slept (lid closed, or idle display sleep from the saver) and woke again — with or
   without the ASUS — the user wants the plain lock screen: their own wallpaper, no card, no
   cover, like waking from a manual sleep. (Hiding the *saver's* content after a sleep was tried
   on 23 Nov and reverted — kept in `git stash`; only this lock-screen rule stayed.)
   **A monitor unplugged while locked WITH THE LID CLOSED counts the same** (closing the lid, or unplugging with the lid open, does NOT — the card stays) (`lastExternalCount` + `lidWasClosed` from AppleClamshellState; monitors are counted because macOS renumbers them while the lid is closed, 11 Dec):
   unplugging the ASUS in clamshell hands over to the built-in screen without any sleep/wake
   notification, and the card was showing there.

While the saver runs the card hides its buttons; they come back on any mouse/key input or display
wake, because **macOS only posts `screensaver.didstop` at unlock** while locked.
The card is centred in the band between the system clock and the user picture
(`LockScreenPlayerView.bandTop/bandBottom`, `fitScale`) — at 0.42 it covered the user picture.

**Cover wallpaper swap — REMOVED 28 Nov** (the user hates it; don't bring it back): the Settings
switch is gone and the desktop picture is never swapped; `LockScreenWallpaper.restore()` /
`repairStuckCovers()` remain only to undo a swap left by an older version. History: while the
card showed, the desktop picture was swapped for the blurred cover and restored at unlock. Pitfalls already fixed: per-Space wallpapers
(restore only reaches the visible Space → `repairStuckCovers()` on Space change), originals saved
per display **UUID**, and moved picture files (`resolve()` finds them by name under ~/Pictures).
On 19 Nov a stuck ASUS cover upset the user — be careful here.
**System cache**: macOS caches every desktop picture as full-size BMPs in
`~/Library/Containers/com.apple.wallpaper.agent/.../extension-com.apple.wallpaper.extension.image`,
named `<sha256(path)>-W-H-…`, and never cleans it — one cover per song made it 30 GB (27 Nov).
`purgeSystemCache(for:)` deletes the entries of covers we remove. Keep it if the swap changes.

## Screen saver

- macOS draws its own clock on top — don't add one.
- Backdrop = cover blurred into a colour field (`CoverBackdrop.field`, rendered at 0.125×) under a
  vignette/grain layer, drifting at **6 steps/s** (deliberate, for battery; the user measured
  ~0.4 W). Idle (no song) → drifting wall of the user's played covers.
- Start-up black: `reload()` must run in `init` (it was dropped on 20 Nov and the saver opened on
  ~1 s of black). New views in a reused saver process take the in-memory backdrop
  (`SaverBackdropView.renders`) and fade in over 0.4 s (an instant cut looked like a stutter).
  ~0.3 s of black remains = macOS opening the saver window; accepted.
- **Tried and rejected**: pre-rendering the backdrop to files in the app — the PNG round-trip broke
  the vignette's alpha and looked awful. Kept in `git stash` "prerendered-backdrop-attempt"; don't
  revive without comparing old vs new images first.
- When a saver starts with a paused song, `claimMediaKeys()` plays+pauses it muted for 0.3 s so the
  keyboard Play key resumes **that** song (otherwise it went to e.g. a paused YouTube tab).
- Never draws its own card while the Mac is locked (the app's panel covers that spot).

## Gold for starred songs

Songs starred in Apple Music (`TrackInfo.isFavorite`, read with the track) get the gold look:
gold glow/bar/title on the card (`LockScreenModel.isGolden`, `CoverAssets.goldGlow`), the saver's
`GoldHaloView` (static, rasterised — only costs while shown), and the widget's gold title +
`WidgetGoldEdge` (group key `trackGolden`) — a soft amber glow from the edges, no hard line (the user
chose it 28 Nov to match the saver halo), plus a gold divider between the clocks. It lives in the
widget's container background on purpose: macOS fades that while an app is in front, and the user
wants the glow gone then. The backdrop sits on a widget-sized `Color.clear` so the glow's frame
matches the widget (otherwise it came out thinner at the top and bottom). Spotify can't tell liked songs. The branch
`latin-grammy-gold` (a gift version for the user's cousin; never merge it into main) adds Latin
Grammy winners (`LatinGrammy.swift`) and a trophy (`showsTrophy`, key `trackTrophy`).

## Hidden Bible verse (added 18 Dec)

`BibleVerses.swift` (compiled into the app **and** the saver via `build.sh`): holding the lock-screen
cover **5 s** turns it over like a card (`CardFlip`) and shows a random verse (`VerseFace`, 129 verses,
no repeat twice in a row). Spanish RVR1960 if Spanish is anywhere in the Mac's languages (the user's Mac
is English first, Spanish second, and wants Spanish), else KJV. **Always gold** (the user's choice, starred
or not). A faint ring runs round the edge from 1.5 s; turns back after 10–24 s or on a tap. While turned,
the cover is a static `Image` (3D rotation doesn't reach `TransitioningCover`'s NSView). Gold Latin cross on
top (`VerseCross`). Background = even dim like the sheets (a vignette looked like a dark frame). While the verse
is up the cover's shadow and glow are hidden and a soft even gold light sits behind it (the user saw a dark
frame from the shadow and from dark covers' glow, 18 Dec; checked off a phone photo with contrast raised).
Clicks outside close it through the controller's full-screen catchers (`model.showsVerse`,
`.setShowsVerse`); the bar gets its own tap overlay. Haptic: `TrackpadHaptic` drives the motor via private MultitouchSupport because the user keeps
"Force Click and haptic feedback" OFF (then `NSHapticFeedbackManager` does nothing).

## Things the user explicitly does NOT want

- **The cover as desktop/lock-screen wallpaper** (`lockScreenWallpaperEnabled`): the user hates it and keeps it OFF — they want their own wallpaper; the blurred cover belongs only in the screen saver. Never turn it back on.
- Keeping the display awake on the lock screen. A neutral placeholder cover (wants the real one).
- Catalog / "other albums" covers in the wall. A restyle of the widget (likes its minimal look).
- Full-screen test windows (one trapped them) — use off-screen rendering or ask first.

## Testing / debugging tips

- Logs: `/usr/bin/log show --predicate 'subsystem == "samuel.NowPlaying"'` — use `/usr/bin/log`,
  zsh's builtin `log` shadows it and silently prints nothing. Categories: `lockscreen`, `artwork`, `playback`, `screensaver`.
- See the saver start: a tiny Swift watcher that, on `com.apple.screensaver.didstart`, runs
  `screencapture -v -V 5 -D 1 -x out.mov`; then `ffmpeg … tile=8x3` to look at frames. (The saver
  backdrop itself sometimes doesn't appear in captures.)
- Lock/unlock: watch `com.apple.screenIsLocked/Unlocked`; display hot-plugs show as
  `hotplug-state` in WindowServer logs.
- Unlock stutter with the ASUS was **BetterDisplay's "Reinitialize on wake"** (now off), not this app.
- Widget layouts / saver look can be checked off-screen with `ImageRenderer` / `cacheDisplay` into PNGs.
