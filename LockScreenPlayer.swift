import AppKit
import AudioToolbox
import CoreAudio
import CoreImage
import CryptoKit
import IOKit
import SwiftUI
import os.log

private nonisolated let lockLog = Logger(subsystem: "samuel.NowPlaying", category: "lockscreen")

// MARK: - SkyLight bridge

/// The lock screen sits on its own window-server space above every app, so an ordinary window
/// stays hidden behind it whatever its level. SkyLight (the private framework under AppKit's
/// window management) can create a space at the lock screen's absolute level and move a window
/// onto it — that's how the player shows up over the lock screen. Being private API, every
/// symbol is looked up at runtime: if a future macOS drops one, the feature just switches off
/// instead of crashing the app.
private final class SkyLightSpace {
    private typealias MainConnectionID = @convention(c) () -> Int32
    private typealias SpaceCreate = @convention(c) (Int32, Int32, Int) -> UInt64
    private typealias SpaceSetAbsoluteLevel = @convention(c) (Int32, UInt64, Int32) -> Int32
    private typealias ShowSpaces = @convention(c) (Int32, CFArray) -> Void
    private typealias HideSpaces = @convention(c) (Int32, CFArray) -> Void
    private typealias AddWindowsAndRemoveFromSpaces = @convention(c) (Int32, UInt64, CFArray, Int32) -> Void
    private typealias SetWindowAlpha = @convention(c) (Int32, UInt32, Float) -> Int32

    /// kSLSSpaceAbsoluteLevelNotificationCenterAtScreenLock: where the system's own lock-screen
    /// notifications live — just above the lock screen itself (300), and still clickable.
    private static let lockScreenLevel: Int32 = 400

    private let connection: Int32
    private let space: UInt64
    private let showSpaces: ShowSpaces
    private let hideSpaces: HideSpaces?
    private let addWindows: AddWindowsAndRemoveFromSpaces
    private let setWindowAlpha: SetWindowAlpha?
    private var isSpaceVisible = false

    init?() {
        guard let lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        else { return nil }
        func symbol<T>(_ name: String, as _: T.Type) -> T? {
            dlsym(lib, name).map { unsafeBitCast($0, to: T.self) }
        }
        guard let mainConnection = symbol("SLSMainConnectionID", as: MainConnectionID.self),
              let create   = symbol("SLSSpaceCreate", as: SpaceCreate.self),
              let setLevel = symbol("SLSSpaceSetAbsoluteLevel", as: SpaceSetAbsoluteLevel.self),
              let show     = symbol("SLSShowSpaces", as: ShowSpaces.self),
              let add      = symbol("SLSSpaceAddWindowsAndRemoveFromSpaces", as: AddWindowsAndRemoveFromSpaces.self)
        else {
            lockLog.error("SkyLight symbols missing — lock-screen player disabled")
            return nil
        }
        connection = mainConnection()
        space = create(connection, 1, 0)
        guard space != 0 else {
            lockLog.error("SkyLight space creation returned 0 — lock-screen player disabled")
            return nil
        }
        showSpaces = show
        hideSpaces = symbol("SLSHideSpaces", as: HideSpaces.self)
        addWindows = add
        setWindowAlpha = symbol("SLSSetWindowAlpha", as: SetWindowAlpha.self)
        let levelErr = setLevel(connection, space, Self.lockScreenLevel)
        // If SLSHideSpaces is unavailable, keep the space shown (legacy behavior); otherwise
        // show it only while the lock-screen card is up so unlock lowers it atomically.
        if hideSpaces == nil {
            show(connection, [NSNumber(value: space)] as CFArray)
            isSpaceVisible = true
            lockLog.notice("SkyLight space \(self.space, privacy: .public) on connection \(self.connection, privacy: .public) (setLevel \(levelErr, privacy: .public), always shown)")
        } else {
            lockLog.notice("SkyLight space \(self.space, privacy: .public) on connection \(self.connection, privacy: .public) (setLevel \(levelErr, privacy: .public), initially hidden)")
        }
    }

    /// Shows or hides the lock-screen space atomically in WindowServer. Hiding the whole space
    /// on unlock avoids per-window alpha/orderOut commits during macOS's unlock fade, which
    /// otherwise triggered 500 ms `timed out fence` hitches in WindowServer.
    @discardableResult
    func setVisible(_ visible: Bool) -> Bool {
        if visible {
            guard !isSpaceVisible else { return true }
            showSpaces(connection, [NSNumber(value: space)] as CFArray)
            isSpaceVisible = true
            lockLog.notice("show lock-screen space \(self.space, privacy: .public)")
            return true
        } else {
            guard let hideSpaces else { return false }
            guard isSpaceVisible else { return true }
            hideSpaces(connection, [NSNumber(value: space)] as CFArray)
            isSpaceVisible = false
            lockLog.notice("hide lock-screen space \(self.space, privacy: .public)")
            return true
        }
    }

    /// Moves `window` onto the lock-screen space. The window must already be ordered in (it
    /// has no window-server number before that).
    func adopt(_ window: NSWindow) {
        addWindows(connection, space, [NSNumber(value: window.windowNumber)] as CFArray, 7)
        lockLog.notice("moved window \(window.windowNumber, privacy: .public) to lock-screen space")
    }

    /// Sets the window's alpha straight in the window server (fallback when `SLSHideSpaces` isn't
    /// used, or to keep retiring windows invisible if the space is shown again before cleanup).
    @discardableResult
    func hideNow(_ window: NSWindow) -> Bool {
        guard let setWindowAlpha, window.windowNumber > 0 else { return false }
        let err = setWindowAlpha(connection, UInt32(window.windowNumber), 0)
        lockLog.notice("server alpha 0 for window \(window.windowNumber, privacy: .public) (err \(err, privacy: .public))")
        return err == 0
    }
}

// MARK: - Controller

/// Shows a Now Playing card — cover, title, progress and playback buttons — over the lock
/// screen while music is playing or paused, and removes it as soon as the Mac unlocks.
@MainActor
final class LockScreenPlayer {
    nonisolated static let enabledKey = "lockScreenPlayerEnabled"
    nonisolated static let wallpaperEnabledKey = "lockScreenWallpaperEnabled"

    /// While locked, how often the progress bar re-syncs with the player (seeks don't post
    /// change events — not even a restart with the keyboard's previous key, 28 Nov test).
    /// Was 10 s, which left the bar wrong that long; 3 s costs one tiny AppleScript read.
    /// Nothing is read while unlocked or paused.
    private static let resyncInterval: TimeInterval = 3

    private let poller: MusicPoller
    private let model = LockScreenModel()
    private lazy var skyLight = SkyLightSpace()
    /// One per display, in `NSScreen.screens` order.
    private var panels: [NSPanel] = []
    private var isLocked = false
    private var screensAsleep = false
    /// Set when the displays wake up while locked (lid opened, or woken after sleeping from
    /// being idle): the user wants the plain lock screen then — their own desktop picture, no
    /// card, no cover — until unlock.
    private var plainLockScreenUntilUnlock = false
    /// The card only shows on a lock that involved the screen saver (the Mac locked itself
    /// after going idle, or the saver came up while locked). Locking by hand — the Lock Screen
    /// button or shortcut — keeps the plain lock screen, as the user asked.
    private var lockInvolvedSaver = false
    /// The displays online, refreshed at lock and on every display change while locked. A
    /// monitor pulled out while the lid is closed counts like a display wake (closing the lid,
    /// or unplugging with the lid open, does not): plain lock screen until unlock (macOS posts no
    /// sleep/wake for that hand-off, so the card came back on the built-in screen).
    private var lastExternalCount = 0
    private var lidWasClosed = false
    private var lastSaverStart: Date?
    private var resyncTimer: Timer?
    private var idleTimer: Timer?
    private var artworkStamp: Date?
    /// A cover that couldn't be decoded, so it isn't retried (or waited for) on every show.
    private var failedArtworkStamp: Date?
    private var waitingForArtwork = false
    private var artworkGeneration = 0
    private var progressGeneration = 0
    private var upNextGeneration = 0
    private var selectedAirPlayID: String?
    /// Bumped each time the Audio sheet opens or an output is picked, so a slow answer about
    /// where the sound goes never overrides a newer one.
    private var routeGeneration = 0
    /// False from the moment the Audio sheet opens until Music has said whether it's playing to
    /// an AirPlay device; volume moved meanwhile waits here instead of going to the Mac.
    private var routeKnown = true
    private var volumeAwaitingRoute: Double?
    private var pendingRemoteVolume: Double?
    private var isApplyingRemoteVolume = false
    private var hideTask: Task<Void, Never>?
    private var saverStopTask: Task<Void, Never>?
    /// Panels already hidden (`alphaValue = 0`, ordered out), kept alive briefly so their
    /// Core Animation contexts finish committing before SwiftUI views and windows are torn down
    /// (destroying them in the same turn stalled WindowServer for ~0.5 s on unsignalled fences).
    private var retiringPanels: [NSPanel] = []
    /// While the saver is up: when it started, and a light watch for the input that dismisses it.
    private var saverStartedAt: Date?
    private var saverWatchTimer: Timer?
    private let wallpaper = LockScreenWallpaper()

    /// Launch with `-lockScreenPreview YES` to show the card on the desktop for design work.
    private let isPreview = UserDefaults.standard.bool(forKey: "lockScreenPreview")

    init(poller: MusicPoller) {
        self.poller = poller
    }

    private var isEnabled: Bool {
        UserDefaults(suiteName: MusicPoller.groupID)?.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    /// True when the lock-screen conditions allow the card to appear (modulo having an active
    /// track), gating progress polling and GPU cover blurs so manual locks and sleeping displays
    /// stay completely idle.
    private var canShowCard: Bool {
        isLocked && !screensAsleep && isEnabled && (lockInvolvedSaver || isPreview) && !plainLockScreenUntilUnlock
            && (isPreview || skyLight != nil)
    }


    func start() {
        poller.onUpdate { [weak self] info in self?.trackDidChange(info) }
        // A restart from elsewhere (keyboard, AirPods, Music) changes only the position.
        poller.onPlayerEvent { [weak self] in
            guard let self, self.canShowCard else { return }
            self.refreshProgressSoon()
        }
        NotificationCenter.default.addObserver(forName: ScreenSaverBridge.saverSettingsDidChange,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateResyncTimer()
                self.updateVisibility()
            }
        }

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setLocked(true) }
        }
        dnc.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setLocked(false) }
        }
        // Posted by loginwindow as soon as authentication lowers the lock-screen shield space
        // (several ms before `screenIsUnlocked`), so the card disappears right with the lock UI.
        dnc.addObserver(forName: Notification.Name("com.apple.shieldWindowLowered"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isLocked, !self.isPreview else { return }
                self.setLocked(false)
            }
        }
        // While the screen saver runs it is the lock screen's backdrop, with this panel on top;
        // its buttons come back once the saver gives way to the regular lock screen.
        dnc.addObserver(forName: Notification.Name("com.apple.screensaver.didstart"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setSaverRunning(true) }
        }
        for name in ["com.apple.screensaver.willstop", "com.apple.screensaver.didstop", "samuel.NowPlaying.saverDidStop"] {
            dnc.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.handleSaverStopNotification() }
            }
        }
        // Monitors come and go (or sleep) while locked: keep one card per display.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isLocked else { return }
                // Only a monitor unplugged while the lid was closed counts (the picture then jumps
                // to the built-in screen). Closing the lid, or unplugging with the lid open, keeps
                // the card. The lid is read from the power manager: a closed MacBook can still be
                // listed among the online displays.
                // Monitors are counted, not followed by ID: macOS renumbers a monitor while the
                // lid is closed (5 → 8), and an ID that's gone can't say it was external.
                let before = self.lastExternalCount
                let now = Self.externalDisplayCount()
                let lidNow = Self.lidIsClosed()
                let lidWasClosed = self.lidWasClosed || lidNow
                self.lastExternalCount = now
                self.lidWasClosed = lidNow
                let unpluggedInClamshell = lidWasClosed && now < before
                lockLog.notice("external displays \(before, privacy: .public) -> \(now, privacy: .public), lid closed \(lidNow, privacy: .public) (was \(lidWasClosed, privacy: .public))")
                if !self.isPreview, unpluggedInClamshell {
                    lockLog.notice("displays changed while locked -> plain lock screen")
                    self.plainLockScreenUntilUnlock = true
                    self.updateResyncTimer()
                }
                self.updateVisibility()
            }
        }
        // Pause panels and progress polling while displays are dark, before the Mac fully sleeps.
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setScreensAsleep(true) }
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setScreensAsleep(false) }
        }

        trackDidChange(poller.current)
        let initiallyLocked = isPreview || Self.screenIsLocked()
        setLocked(initiallyLocked)
        if !initiallyLocked { updateVisibility() }
    }

    private func setScreensAsleep(_ asleep: Bool) {
        guard asleep != screensAsleep else { return }
        screensAsleep = asleep
        // Waking locked displays (lid opened, or the screen woken after it slept from being idle)
        // gives the plain lock screen, like waking from a manual sleep: no card, no cover.
        if !asleep && isLocked { plainLockScreenUntilUnlock = true }
        // Nothing to watch while the displays are dark; waking resets the controls anyway.
        if asleep {
            saverWatchTimer?.invalidate()
            saverWatchTimer = nil
        }
        // Waking (lid opened, display woken) lands on the regular lock screen, not the saver —
        // and macOS doesn't say the saver ended until the Mac unlocks.
        if !asleep && model.hidesControls { setSaverRunning(false) }
        updateResyncTimer()
        updateVisibility()
    }

    private static func externalDisplayCount() -> Int {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return 0 }
        return ids.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 }.count
    }

    /// The MacBook's lid, as the power manager sees it (AppleClamshellState).
    private static func lidIsClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return (value as? Bool) ?? false
    }

    private static func screenIsLocked() -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    // MARK: State

    private func setLocked(_ locked: Bool) {
        let next = locked || isPreview
        guard next != isLocked else { return }
        if next { lastExternalCount = Self.externalDisplayCount(); lidWasClosed = Self.lidIsClosed() }
        isLocked = next
        if !isLocked {
            plainLockScreenUntilUnlock = false
            lockInvolvedSaver = false
            poller.releaseMediaKeys()
            // Stop saver timers without animating `model.hidesControls` on the live card just
            // before `hide()` orders it out (that resize created unsignalled WindowServer fences).
            cancelSaverWatch()
            if panels.isEmpty, retiringPanels.isEmpty, model.hidesControls {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) { model.hidesControls = false }
            }
        } else if model.hidesControls || lastSaverStart.map({ Date().timeIntervalSince($0) < 5 }) == true {
            // The saver's "started" note arrives just before the lock's.
            lockInvolvedSaver = true
        }
        updateResyncTimer()
        updateVisibility()
    }

    private func updateResyncTimer() {
        resyncTimer?.invalidate()
        resyncTimer = nil
        idleTimer?.invalidate()
        idleTimer = nil
        guard canShowCard else { return }
        if poller.activeTrack != nil { refreshProgress() }
        if model.isPlaying {
            resyncTimer = Timer.scheduledTimer(withTimeInterval: Self.resyncInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.refreshProgress()
                    if self.poller.activeTrack == nil { self.updateVisibility() }
                }
            }
            resyncTimer?.tolerance = 2
        } else if let pausedSince = poller.pausedSince {
            // While paused, position doesn't advance — schedule a single one-shot timer for
            // the idle cutoff instead of polling AppleScript every 10 seconds.
            let remaining = MusicPoller.idleAfter - Date().timeIntervalSince(pausedSince)
            if remaining > 0 {
                idleTimer = Timer.scheduledTimer(withTimeInterval: remaining + 1, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.updateVisibility() }
                }
            }
        }
    }

    private func cancelSaverWatch() {
        saverStopTask?.cancel()
        saverStopTask = nil
        saverWatchTimer?.invalidate()
        saverWatchTimer = nil
        saverStartedAt = nil
    }

    /// On unlock, macOS posts `screensaver.willstop`/`didstop` ~10 ms before `screenIsUnlocked`.
    /// Starting a control-bar expand animation in that gap dirties the hosting view right as the
    /// card is torn down, stalling WindowServer on render fences. Wait briefly while locked so a
    /// real unlock skips the animation entirely, while any non-unlock stop still reveals controls.
    private func handleSaverStopNotification() {
        guard isLocked, !isPreview else {
            setSaverRunning(false)
            return
        }
        saverWatchTimer?.invalidate()
        saverWatchTimer = nil
        saverStartedAt = nil
        saverStopTask?.cancel()
        saverStopTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, self.isLocked, !self.screensAsleep else { return }
            self.setSaverRunning(false)
        }
    }

    private func setSaverRunning(_ running: Bool) {
        saverStopTask?.cancel()
        saverStopTask = nil
        if running {
            lastSaverStart = Date()
            // The saver shows this (paused) song, so the play key should resume it.
            if poller.activeTrack != nil { poller.claimMediaKeys() }
            if isLocked && !lockInvolvedSaver {
                lockInvolvedSaver = true
                updateResyncTimer()
                updateVisibility()
            }
        } else if !isLocked {
            poller.releaseMediaKeys()
        }
        saverWatchTimer?.invalidate()
        saverWatchTimer = nil
        saverStartedAt = running ? Date() : nil
        if running, !screensAsleep, canShowCard, poller.activeTrack != nil { watchForSaverDismissal() }
        if running { closeOverlays() }   // sheets go with the buttons
        // While unlocked panels are retiring off screen, leave `model` untouched until `retire`
        // resets it cleanly so a late `saverDidStop` from the dying saver host never dirties them.
        if !running, panels.isEmpty, !retiringPanels.isEmpty { return }
        guard running != model.hidesControls else { return }
        lockLog.notice("saver running \(running, privacy: .public) -> controls \(running ? "hidden" : "shown", privacy: .public)")
        if !panels.isEmpty {
            withAnimation(.smooth(duration: 0.4)) { model.hidesControls = running }
        } else {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) { model.hidesControls = running }
        }
    }

    /// While locked, macOS posts "saver stopped" only at unlock, so a mouse move or key press
    /// that brings up the password field would leave the card without its buttons. Any input
    /// after the saver started (past a short grace for the lock shortcut itself) means it's gone.
    private func watchForSaverDismissal() {
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let started = self.saverStartedAt else { return }
                let sinceStart = Date().timeIntervalSince(started)
                guard sinceStart > 2 else { return }
                let sinceInput = CGEventSource.secondsSinceLastEventType(
                    .combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
                if sinceInput < sinceStart - 2 { self.setSaverRunning(false) }
            }
        }
        timer.tolerance = 0.2
        saverWatchTimer = timer
    }

    private func trackDidChange(_ info: TrackInfo?) {
        guard let info else {
            updateResyncTimer()
            updateVisibility()
            return
        }
        let trackChanged = info.title != model.title || info.artist != model.artist || info.album != model.album
        let playStateChanged = info.isPlaying != model.isPlaying
        model.title     = info.title
        model.artist    = info.artist
        model.album     = info.album
        model.isPlaying = info.isPlaying
        model.source    = info.source
        model.isGolden  = MusicPoller.isGolden(info)   // Latin Grammy winners only, not starred songs
        model.isRed     = MusicPoller.isRed(info)      // Mar Mejía: the same highlight in red
        model.credit    = LatinGrammy.vibarcoCredit(title: info.title, artist: info.artist, composer: info.composer)
        if trackChanged {
            progressGeneration += 1
            model.isFavorite = nil
            model.position = 0
            model.duration = 0
            model.positionDate = Date()
            if model.showsUpNext { refreshUpNext() }
        }
        // Only decode artwork & compute GPU glow while the card can actually be shown.
        if canShowCard {
            loadArtworkIfChanged()
            if playStateChanged || trackChanged || (model.isPlaying != (resyncTimer != nil)) {
                updateResyncTimer()
            } else {
                refreshProgress()
            }
        } else {
            updateResyncTimer()
        }
        updateVisibility()
    }

    /// Starts decoding the current cover if it isn't the one on the card yet. Returns false
    /// when there's nothing to load. `completion` runs once the load is over, whatever came of it.
    @discardableResult
    private func loadArtworkIfChanged(completion: (() -> Void)? = nil) -> Bool {
        guard let url = poller.artworkURL,
              let stamp = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              stamp != artworkStamp, stamp != failedArtworkStamp else { return false }
        artworkGeneration += 1
        let gen = artworkGeneration
        Task {
            let assets = await Task.detached(priority: .userInitiated) {
                CoverAssets.make(from: url, maxPixelSize: 880)
            }.value
            if gen == self.artworkGeneration {
                if let assets {
                    self.artworkStamp = stamp
                    self.model.setCover(assets)
                } else {
                    self.failedArtworkStamp = stamp
                }
            }
            completion?()
        }
        return true
    }

    /// Asks for the position again shortly after a skip, once the player has acted on it.
    private func refreshProgressSoon() {
        for delay in [0.35, 1.2] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.canShowCard else { return }
                self.refreshProgress()
            }
        }
    }

    private func refreshProgress() {
        let source = model.source
        let symbol = Self.outputDeviceSymbol()
        if symbol != model.outputSymbol { model.outputSymbol = symbol }
        progressGeneration += 1
        let gen = progressGeneration
        Task {
            let progress = await Task.detached(priority: .userInitiated) {
                MusicPoller.fetchProgress(from: source)
            }.value
            guard gen == self.progressGeneration, let progress else { return }
            model.position     = progress.position
            model.duration     = progress.duration
            model.positionDate = Date()
            // Gold here follows the gift rules (not the star), so only the star itself waits.
            let favorite = poller.favoriteOverride(for: poller.current?.key) ?? progress.favorite
            if favorite != model.isFavorite { model.isFavorite = favorite }
        }
    }

    // MARK: Commands

    private func send(_ command: LockScreenCommand) {
        switch command {
        case .playPause:
            // Flip right away so the button answers the click; the poll that follows confirms it.
            model.position     = model.elapsed(at: Date())
            model.positionDate = Date()
            model.isPlaying.toggle()
            updateResyncTimer()
            poller.perform("playpause")
        case .next:
            poller.perform("next track")
            refreshProgressSoon()
        case .previous:
            // Past the first seconds, "previous" restarts the same song: nothing about the track
            // changes, so without asking again the bar kept going from where it was.
            model.position     = 0
            model.positionDate = Date()
            poller.perform("previous track")
            refreshProgressSoon()
        case .favorite:
            progressGeneration += 1
            let favorite = !(model.isFavorite ?? false)
            model.isFavorite = favorite
            poller.setFavorite(favorite)
        case .seek(let seconds):
            progressGeneration += 1
            let clamped = min(max(seconds, 0), max(model.duration, seconds))
            model.position     = clamped
            model.positionDate = Date()
            poller.seek(to: clamped)
            refreshProgressSoon()
        case .toggleOutputs:
            if model.showsOutputs {
                setShowsOutputs(false)
                return
            }
            if model.showsUpNext { model.showsUpNext = false }
            // The Mac's own outputs and volume at once; Music's AirPlay devices join a moment
            // later (asking Music takes a fraction of a second).
            selectedAirPlayID = nil
            routeGeneration += 1
            let generation = routeGeneration
            routeKnown = false
            volumeAwaitingRoute = nil
            if let caVol = Self.coreAudioVolume() { model.volume = caVol }
            model.outputs = Self.audioOutputs(airPlay: [])
            setShowsOutputs(true)
            let source = model.source
            Task {
                let (airPlay, appVol) = await Task.detached(priority: .userInitiated) {
                    let ap = MusicPoller.airPlayDevices()
                    let pv = ap.contains(where: { $0.selected }) ? nil : MusicPoller.playerVolume(from: source)
                    return (ap, pv)
                }.value
                guard generation == self.routeGeneration else { return }
                let activeAP = airPlay.first(where: { $0.selected })
                self.selectedAirPlayID = activeAP?.id
                self.routeKnown = true
                if let waiting = self.volumeAwaitingRoute {
                    // Moved before we knew: now it goes where the sound really is.
                    self.volumeAwaitingRoute = nil
                    self.applyVolume(waiting)
                } else if self.model.showsOutputs {
                    if let activeAP {
                        self.model.volume = Double(activeAP.volume) / 100
                    } else if Self.coreAudioVolume() == nil, let appVol {
                        self.model.volume = appVol
                    }
                }
                if self.model.showsOutputs { self.model.outputs = Self.audioOutputs(airPlay: airPlay) }
            }
        case .selectOutput(let id):
            setShowsOutputs(false)
            routeGeneration += 1
            routeKnown = true
            volumeAwaitingRoute = nil
            if id.hasPrefix("ap:") {
                let persistentID = String(id.dropFirst(3))
                selectedAirPlayID = persistentID
                Task.detached(priority: .userInitiated) { MusicPoller.selectAirPlayDevice(persistentID) }
                model.outputSymbol = "airplay.audio"
            } else if let device = UInt32(id.dropFirst(3)) {
                selectedAirPlayID = nil
                Self.makeDefaultOutput(device)
                // And Music back on the Mac, if it was playing to an AirPlay device.
                Task.detached(priority: .userInitiated) {
                    if MusicPoller.airPlayDevices().contains(where: { $0.selected }) {
                        MusicPoller.selectAirPlayDevice(nil)
                    }
                }
                model.outputSymbol = Self.outputDeviceSymbol()
            }
        case .setVolume(let volume):
            let clamped = min(max(volume, 0), 1)
            model.volume = clamped
            guard routeKnown else {
                volumeAwaitingRoute = clamped
                return
            }
            applyVolume(clamped)
        case .toggleUpNext:
            if model.showsUpNext {
                setShowsUpNext(false)
                return
            }
            if model.showsOutputs { model.showsOutputs = false }
            setShowsUpNext(true)
            refreshUpNext()
        case .playUpcoming(let item):
            setShowsUpNext(false)
            progressGeneration += 1
            model.position     = 0
            model.positionDate = Date()
            model.isPlaying    = true
            updateResyncTimer()
            poller.playUpcoming(item)
            refreshProgressSoon()
        case .setShuffle(let on):
            setShuffle(on)
        case .setShowsVerse(let shows):
            if model.showsVerse != shows { model.showsVerse = shows }
            syncOverlayCatchers()
        }
    }

    /// Sends a volume to wherever the sound goes: the AirPlay device Music plays to, else the
    /// Mac's output, else (fixed-volume outputs such as a display) the player's own volume.
    private func applyVolume(_ volume: Double) {
        if selectedAirPlayID == nil, Self.setCoreAudioVolume(volume) { return }
        applyRemoteVolume(volume)
    }

    private func applyRemoteVolume(_ volume: Double) {
        pendingRemoteVolume = volume
        guard !isApplyingRemoteVolume else { return }
        isApplyingRemoteVolume = true
        Task {
            while let next = self.pendingRemoteVolume {
                self.pendingRemoteVolume = nil
                let airPlayID = self.selectedAirPlayID
                let source = self.model.source
                await Task.detached(priority: .userInitiated) {
                    if let airPlayID {
                        MusicPoller.setAirPlayVolume(next, persistentID: airPlayID)
                    } else {
                        MusicPoller.setPlayerVolume(next, for: source)
                    }
                }.value
            }
            self.isApplyingRemoteVolume = false
        }
    }

    /// Sets shuffle in the player, then reads Up Next again. Turning it on shows the shuffle
    /// sign at once; turning it off shows the spinner until the real order is known.
    private func setShuffle(_ on: Bool) {
        let source = model.source
        upNextGeneration += 1
        let gen = upNextGeneration
        model.upNext = on ? .shuffle : .loading
        Task {
            let (state, from) = await Task.detached(priority: .userInitiated) {
                MusicPoller.setShuffle(on, for: source)
                // The player's queue takes a moment to reorder.
                Thread.sleep(forTimeInterval: 0.35)
                return (MusicPoller.fetchUpNext(from: source), MusicPoller.upNextSourceName(from: source))
            }.value
            guard gen == self.upNextGeneration else { return }
            self.model.upNext = state
            self.model.upNextFrom = from
        }
    }

    private func refreshUpNext() {
        let source = model.source
        upNextGeneration += 1
        let gen = upNextGeneration
        // A list already up stays while it refreshes; anything else shows the spinner.
        if case .tracks(let t) = model.upNext, !t.isEmpty {} else { model.upNext = .loading }
        Task {
            let (state, from) = await Task.detached(priority: .userInitiated) {
                (MusicPoller.fetchUpNext(from: source), MusicPoller.upNextSourceName(from: source))
            }.value
            guard gen == self.upNextGeneration else { return }
            self.model.upNext = state
            self.model.upNextFrom = from
        }
    }

    // MARK: Cover overlays

    /// Full-screen, nearly invisible panels behind the card while an overlay (Audio or Up Next)
    /// is open, so a click anywhere on the screen — the moving backdrop included, which belongs
    /// to the lock screen and never reaches the app — closes it. Gone as soon as it closes, so
    /// they never stand in the way of the password field.
    private var outputCatchers: [NSPanel] = []

    private func setShowsOutputs(_ shows: Bool) {
        if model.showsOutputs != shows { model.showsOutputs = shows }
        syncOverlayCatchers()
    }

    private func setShowsUpNext(_ shows: Bool) {
        if model.showsUpNext != shows { model.showsUpNext = shows }
        syncOverlayCatchers()
    }

    private func closeOverlays() {
        if model.showsOutputs { model.showsOutputs = false }
        if model.showsUpNext { model.showsUpNext = false }
        if model.showsVerse { model.showsVerse = false }
        syncOverlayCatchers()
    }

    private func syncOverlayCatchers() {
        let shows = model.showsOutputs || model.showsUpNext || model.showsVerse
        if shows, outputCatchers.isEmpty, !panels.isEmpty {
            for screen in NSScreen.screens {
                let catcher = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered, defer: false)
                catcher.isOpaque = false
                catcher.backgroundColor = .clear
                catcher.hasShadow = false
                catcher.level = isPreview ? .floating : .screenSaver
                catcher.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
                catcher.isReleasedWhenClosed = false
                catcher.hidesOnDeactivate = false
                catcher.animationBehavior = .none
                catcher.contentView = ClickCatcherView { [weak self] in self?.closeOverlays() }
                catcher.setFrame(screen.frame, display: true)
                catcher.orderFrontRegardless()
                if !isPreview { skyLight?.adopt(catcher) }
                outputCatchers.append(catcher)
            }
            // The cards back on top of the catchers.
            for panel in panels where panel.isVisible {
                panel.orderFrontRegardless()
                if !isPreview { skyLight?.adopt(panel) }
            }
        } else if !shows, !outputCatchers.isEmpty {
            let catchers = outputCatchers
            outputCatchers = []
            retire(catchers, resetModelWhenIdle: false)
        }
    }

    // MARK: Window

    /// Decides whether the card (and the cover wallpaper) is up. The rules, as the user chose
    /// them (see also CLAUDE.md):
    /// - locked, setting on, and a song that's playing or only briefly paused;
    /// - the lock involved the screen saver (`lockInvolvedSaver`) — a lock by hand keeps the
    ///   plain lock screen;
    /// - the displays haven't slept and woken since the lock (`plainLockScreenUntilUnlock`) —
    ///   after that the user wants their own wallpaper, as after waking from a manual sleep;
    /// - shown only while the displays are awake.
    /// Called on every relevant change (lock, saver, track, displays), so it must stay cheap.
    private func updateVisibility() {
        let shouldShow = canShowCard && poller.activeTrack != nil
        lockLog.notice("visibility: locked \(self.isLocked, privacy: .public) asleep \(self.screensAsleep, privacy: .public) enabled \(self.isEnabled, privacy: .public) track \(self.poller.activeTrack != nil, privacy: .public) -> show \(shouldShow, privacy: .public)")
        shouldShow ? show() : hide()

        // The cover-as-wallpaper option is gone (the user hated it, 28 Nov): the desktop picture
        // is never swapped any more. `restore()` stays so a picture left from an older version
        // (or a crash while it was swapped) still comes back.
        wallpaper.restore()
    }

    private func show() {
        hideTask?.cancel()
        hideTask = nil
        // If a previous unlock happened moments ago and its staged cleanup hasn't reset `model`
        // yet, reset quietly before building new panels so the fresh card fades in cleanly.
        if panels.isEmpty, model.isShown {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                model.isShown = false
                model.showsOutputs = false
                model.showsUpNext = false
                model.showsVerse = false
                if saverStartedAt == nil { model.hidesControls = false }
            }
        }
        // Covers aren't decoded while unlocked (to save power), so a song picked since the last
        // lock still has the old cover here. Wait for the new one before the card first appears
        // instead of showing the old song's cover and switching a moment later.
        if panels.isEmpty, !model.isShown {
            if waitingForArtwork { return }
            if loadArtworkIfChanged(completion: { [weak self] in
                guard let self else { return }
                self.waitingForArtwork = false
                self.updateVisibility()
            }) {
                waitingForArtwork = true
                return
            }
        } else {
            loadArtworkIfChanged()
        }
        let screens = NSScreen.screens
        if panels.count > screens.count {
            let extra = Array(panels.suffix(panels.count - screens.count))
            panels.removeLast(extra.count)
            retire(extra, resetModelWhenIdle: false)
        }
        if !isPreview {
            // Keep any still-retiring panels from a just-finished unlock invisible before
            // bringing the lock-screen space back up.
            for stale in retiringPanels { skyLight?.hideNow(stale) }
            skyLight?.setVisible(true)
        }
        while panels.count < screens.count { panels.append(makePanel()) }
        for (panel, screen) in zip(panels, screens) {
            position(panel, on: screen)
            guard !panel.isVisible else { continue }
            panel.orderFrontRegardless()
            if !isPreview { skyLight?.adopt(panel) }
        }
        if saverStartedAt != nil, !screensAsleep, saverWatchTimer == nil {
            watchForSaverDismissal()
        }
        guard !model.isShown else { return }
        withAnimation(.smooth(duration: 0.6)) { model.isShown = true }
    }

    private func hide() {
        hideTask?.cancel()
        hideTask = nil
        saverWatchTimer?.invalidate()
        saverWatchTimer = nil
        if !isLocked || screensAsleep || poller.activeTrack == nil {
            poller.releaseMediaKeys()
        }
        // Unlocking (or sleeping displays) clears the windows at once without dirtying or
        // tearing down the SwiftUI hosting view in the same turn: mutating `model` + setting
        // `contentView = nil` + deallocating `NSPanel` synchronously left uncommitted render
        // seeds/fences in WindowServer, causing four 100 ms `synchronize timed out` stalls and
        // a 500 ms `timed out fence` hitch right during macOS's unlock fade.
        if !isLocked || screensAsleep {
            if !outputCatchers.isEmpty {
                let catchers = outputCatchers
                outputCatchers = []
                retire(catchers, resetModelWhenIdle: false)
            }
            guard !panels.isEmpty else { return }
            let gone = panels
            panels = []
            retire(gone, resetModelWhenIdle: true)
            return
        }
        closeOverlays()
        guard !panels.isEmpty else { return }
        withAnimation(.smooth(duration: 0.25)) { model.isShown = false }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            let gone = panels
            panels = []
            retire(gone, resetModelWhenIdle: true)
        }
    }

    /// Makes `gone` transparent at once (both Core Animation layer opacity and WindowServer alpha)
    /// *without* calling `orderOut(nil)` in the same turn: `orderOut` on a Liquid Glass window
    /// acquires SkyBridge fences that occasionally timed out (0.5 s) while the progress bar was
    /// ticking, holding even `alphaValue = 0` back and leaving the card visible for ~0.25 s on
    /// the unlocked desktop. Once the card is invisible and unlock has settled, its timers are
    /// stopped first, then the idle window is ordered out, detached, and released in stages.
    private func retire(_ gone: [NSPanel], resetModelWhenIdle: Bool) {
        guard !gone.isEmpty else { return }
        retiringPanels.append(contentsOf: gone)
        // On unlock or display sleep, hide the whole lock-screen space atomically in WindowServer
        // instead of mutating individual windows during macOS's unlock fade.
        let hiddenByServer: Bool
        if !isPreview, resetModelWhenIdle, panels.isEmpty, skyLight?.setVisible(false) == true {
            hiddenByServer = true
        } else {
            hiddenByServer = !isPreview && gone.allSatisfy { skyLight?.hideNow($0) == true }
        }
        func finishHiding() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for panel in gone {
                panel.ignoresMouseEvents = true
                panel.contentView?.layer?.opacity = 0
                panel.contentView?.superview?.layer?.opacity = 0
                panel.alphaValue = 0
            }
            CATransaction.commit()
            CATransaction.flush()
        }
        if !hiddenByServer { finishHiding() }
        Task {
            if hiddenByServer {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                finishHiding()
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            if resetModelWhenIdle, self.panels.isEmpty {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    self.model.isShown = false
                    self.model.showsOutputs = false
                    self.model.showsUpNext = false
                    self.model.showsVerse = false
                    if self.saverStartedAt == nil { self.model.hidesControls = false }
                }
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
            for panel in gone {
                panel.orderOut(nil)
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
            for panel in gone {
                panel.contentView = nil
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
            self.retiringPanels.removeAll { candidate in gone.contains(where: { $0 === candidate }) }
        }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false               // the card draws its own, softer shadow
        panel.level = isPreview ? .floating : .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.animationBehavior = .none
        let root = LockScreenPlayerView(model: model) { [weak self] in self?.send($0) }
        panel.contentView = FirstMouseHostingView(rootView: root)
        return panel
    }

    /// Centres the player on `screen`, a little below the middle: clear of the big clock above
    /// and of the user picture and password field below.
    private func position(_ panel: NSPanel, on screen: NSScreen) {
        let size = LockScreenPlayerView.windowSize
        let frame = screen.frame
        let centerY = frame.minY + frame.height * LockScreenPlayerView.centerFromBottom
        panel.setFrame(NSRect(x: frame.midX - size.width / 2, y: centerY - size.height / 2,
                              width: size.width, height: size.height), display: false)
        if let host = panel.contentView as? FirstMouseHostingView<LockScreenPlayerView> {
            let scale = LockScreenPlayerView.fitScale(screenHeight: frame.height)
            if host.rootView.scale != scale {
                host.rootView = LockScreenPlayerView(model: model, scale: scale) { [weak self] in self?.send($0) }
            }
            // Lay the card out at its final size and scale right now. Otherwise SwiftUI does it
            // on the next pass, inside the fade-in animation that `show()` starts, and the card
            // glided in from the panel's corner while the cover (an AppKit view) was already in
            // place.
            host.layoutSubtreeIfNeeded()
        }
        panel.displayIfNeeded()
    }

    /// Picks a symbol for the current default output device: its name tells AirPods models
    /// apart, its transport type the rest.
    static func outputDeviceSymbol() -> String {
        guard let device = defaultOutputDevice() else { return "laptopcomputer" }
        return symbol(for: device)
    }

    private static func defaultOutputDevice() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return nil }
        return device
    }

    private static func deviceName(_ device: AudioDeviceID) -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr else { return "" }
        return name?.takeRetainedValue() as String? ?? ""
    }

    /// Reads the default output device's virtual main volume (0…1), or nil when the device has
    /// fixed hardware volume (such as an HDMI / DisplayPort display).
    private static func coreAudioVolume() -> Double? {
        guard let device = defaultOutputDevice() else { return nil }
        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable = DarwinBoolean(false)
        guard AudioObjectHasProperty(device, &volAddr),
              AudioObjectIsPropertySettable(device, &volAddr, &settable) == noErr,
              settable.boolValue else { return nil }

        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var muted: UInt32 = 0
        var muteSize = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectHasProperty(device, &muteAddr),
           AudioObjectGetPropertyData(device, &muteAddr, 0, nil, &muteSize, &muted) == noErr,
           muted != 0 {
            return 0
        }

        var vol: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &volAddr, 0, nil, &size, &vol) == noErr else { return nil }
        return Double(min(max(vol, 0), 1))
    }

    /// Sets the default output device's virtual main volume (0…1). Returns false when the
    /// device doesn't expose settable volume so the caller can fall back to player volume.
    private static func setCoreAudioVolume(_ volume: Double) -> Bool {
        guard let device = defaultOutputDevice() else { return false }
        var volAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var settable = DarwinBoolean(false)
        guard AudioObjectHasProperty(device, &volAddr),
              AudioObjectIsPropertySettable(device, &volAddr, &settable) == noErr,
              settable.boolValue else { return false }

        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(device, &muteAddr) {
            var muteSettable = DarwinBoolean(false)
            if AudioObjectIsPropertySettable(device, &muteAddr, &muteSettable) == noErr, muteSettable.boolValue {
                var muteVal: UInt32 = volume <= 0.001 ? 1 : 0
                let muteSize = UInt32(MemoryLayout<UInt32>.size)
                _ = AudioObjectSetPropertyData(device, &muteAddr, 0, nil, muteSize, &muteVal)
            }
        }

        var scalar = Float32(min(max(volume, 0), 1))
        let size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectSetPropertyData(device, &volAddr, 0, nil, size, &scalar) == noErr
    }

    /// Every device the sound can go to right now (speakers, connected headphones, displays,
    /// AirPlay…), for the card's output list. Hidden helper devices (aggregates, devices
    /// apps create for themselves) are left out.
    static func audioOutputs(airPlay: [(id: String, name: String, kind: String, selected: Bool, volume: Int)]) -> [AudioOutputChoice] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
        else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr
        else { return [] }
        // Music playing to an AirPlay device means the Mac's own outputs aren't where it plays.
        let playingElsewhere = airPlay.contains { $0.selected }
        let current = playingElsewhere ? nil : defaultOutputDevice()
        var choices: [AudioOutputChoice] = []
        for device in devices {
            var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                     mScope: kAudioDevicePropertyScopeOutput,
                                                     mElement: kAudioObjectPropertyElementMain)
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &streamSize) == noErr, streamSize > 0 else { continue }
            var transport: UInt32 = 0
            var transportSize = UInt32(MemoryLayout<UInt32>.size)
            var transportAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                                              mScope: kAudioObjectPropertyScopeGlobal,
                                                              mElement: kAudioObjectPropertyElementMain)
            _ = AudioObjectGetPropertyData(device, &transportAddress, 0, nil, &transportSize, &transport)
            if transport == kAudioDeviceTransportTypeAggregate || transport == kAudioDeviceTransportTypeAutoAggregate { continue }
            var hidden: UInt32 = 0
            var hiddenSize = UInt32(MemoryLayout<UInt32>.size)
            var hiddenAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyIsHidden,
                                                           mScope: kAudioObjectPropertyScopeGlobal,
                                                           mElement: kAudioObjectPropertyElementMain)
            if AudioObjectGetPropertyData(device, &hiddenAddress, 0, nil, &hiddenSize, &hidden) == noErr, hidden != 0 { continue }
            let name = deviceName(device)
            guard !name.isEmpty else { continue }
            choices.append(AudioOutputChoice(id: "ca:\(device)", name: name, symbol: symbol(for: device), isCurrent: device == current))
        }
        // Music's AirPlay devices, minus Bluetooth headphones already listed as the Mac's own.
        let names = Set(choices.map { $0.name.lowercased() })
        let repeated = Dictionary(grouping: airPlay, by: { $0.name.lowercased() }).filter { $0.value.count > 1 }.keys
        for device in airPlay {
            let kind = device.kind.lowercased()
            if kind.contains("bluetooth"), names.contains(device.name.lowercased()) { continue }
            let symbol: String
            let label: String
            switch true {
            case kind.contains("homepod"):   symbol = "homepod.fill";       label = "HomePod"
            case kind.contains("tv"):        symbol = "appletv.fill";       label = "Apple TV"
            case kind.contains("bluetooth"): symbol = "headphones";         label = "Bluetooth"
            default:                         symbol = "airplay.audio";      label = "AirPlay"
            }
            let safeSymbol = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil ? symbol : "airplay.audio"
            choices.append(AudioOutputChoice(id: "ap:\(device.id)", name: device.name,
                                             detail: repeated.contains(device.name.lowercased()) ? label : nil,
                                             symbol: safeSymbol, isCurrent: device.selected))
        }
        // The one in use first, then by name.
        return choices.sorted { ($0.isCurrent ? 0 : 1, $0.name) < ($1.isCurrent ? 0 : 1, $1.name) }
    }

    /// Sends music and system sounds to `device`, as choosing it in the Sound menu does.
    static func makeDefaultOutput(_ device: AudioDeviceID) {
        var id = device
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let err = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, size, &id)
        address.mSelector = kAudioHardwarePropertyDefaultSystemOutputDevice
        _ = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, size, &id)
        lockLog.notice("output set to \(deviceName(device), privacy: .public) (err \(err, privacy: .public))")
    }

    /// Picks a symbol for `device`: its name tells AirPods models apart, its transport the rest.
    private static func symbol(for device: AudioDeviceID) -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        address.mSelector = kAudioObjectPropertyName
        let deviceName = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr
            ? (name?.takeRetainedValue() as String? ?? "").lowercased() : ""

        var transport: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyTransportType
        _ = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport)

        let symbol: String
        if deviceName.contains("airpods max")      { symbol = "airpodsmax" }
        else if deviceName.contains("airpods pro") { symbol = "airpodspro" }
        else if deviceName.contains("airpods")     { symbol = "airpods" }
        else if deviceName.contains("homepod")     { symbol = "homepod.fill" }
        else if deviceName.contains("beats")       { symbol = "beats.headphones" }
        else {
            switch transport {
            case kAudioDeviceTransportTypeBuiltIn:                            symbol = "laptopcomputer"
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: symbol = "headphones"
            case kAudioDeviceTransportTypeAirPlay:                            symbol = "airplay.audio"
            case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: symbol = "tv"
            default:                                                          symbol = "hifispeaker.fill"
            }
        }
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil ? symbol : "speaker.wave.2.fill"
    }
}

// MARK: - Wallpaper

/// Puts the album cover, full screen, behind the lock screen while it's up. The lock screen
/// draws the desktop picture underneath its clock and password field, and nothing can be
/// slipped in between, so the desktop picture itself is swapped for the cover on lock and the
/// user's own picture put back on unlock. The originals are saved to disk before the first
/// swap, so a crash while locked is undone the next time the app starts.
@MainActor
private final class LockScreenWallpaper {
    private static let originalsKey = "lockScreenWallpaperOriginals"
    private static let originalOptionsKey = "lockScreenWallpaperOriginalOptions"
    /// The user's own picture per display, kept for good (never cleared on restore): a Space
    /// that wasn't on screen at unlock can still be put back whenever it shows up again.
    private static let lastKnownKey = "lockScreenWallpaperLastKnown"
    private static let lastKnownOptionsKey = "lockScreenWallpaperLastKnownOptions"
    private static let fillOptions: [NSWorkspace.DesktopImageOptionKey: Any] = [
        .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
        .allowClipping: true,
    ]

    private let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("NowPlaying/Wallpapers", isDirectory: true)
    }()
    private var shownStamp: Date?
    /// Bumped on every show/restore, so a render that finishes late can't undo a newer call.
    private var generation = 0

    init() {
        // Left over from a crash or forced quit while locked.
        if UserDefaults.standard.dictionary(forKey: Self.originalsKey) != nil { restore() }
        // A display that was off or unplugged at unlock still shows the cover; put its picture
        // back once it reappears.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.shownStamp == nil else { return }
                if UserDefaults.standard.dictionary(forKey: Self.originalsKey) != nil { self.restore() }
                self.repairStuckCovers()
            }
        }
        // Each Space has its own desktop picture and setting one only reaches the Space on
        // screen. If a Space still shows a cover once it comes up (it was the 19 Nov bug: the
        // ASUS stayed on a cover), put the user's picture back right there.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.shownStamp == nil else { return }
                self.repairStuckCovers()
            }
        }
        if !Self.screenIsLocked() { rememberUserPictures() }
        repairStuckCovers()
    }

    /// macOS keeps showing a desktop picture whose file was moved (from its own cache), so the
    /// saved path can be stale — on 21 Nov the ASUS picture had moved from "Fondo F-22" to
    /// "Fondos de pantalla" and the cover stayed up. Looks for a file with the same name in
    /// ~/Pictures before giving up.
    /// Results of earlier searches for missing files (nil = not found), so a picture that lives
    /// outside ~/Pictures doesn't cost a folder walk on every song change.
    private static var resolvedMissing: [String: String?] = [:]

    private static func resolve(_ path: String) -> String? {
        let fm = FileManager.default
        if fm.fileExists(atPath: path) { return path }
        if let cached = resolvedMissing[path], cached.map({ fm.fileExists(atPath: $0) }) ?? true { return cached }
        let found = search(for: path)
        resolvedMissing[path] = found
        return found
    }

    private static func search(for path: String) -> String? {
        let fm = FileManager.default
        let name = (path as NSString).lastPathComponent
        let pictures = fm.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
        guard let walker = fm.enumerator(at: pictures, includingPropertiesForKeys: nil,
                                         options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return nil }
        for case let url as URL in walker where url.lastPathComponent == name {
            lockLog.notice("found moved picture \(name, privacy: .public) at \(url.path, privacy: .public)")
            return url.path
        }
        return nil
    }

    /// Any saved picture that still exists — better on a display than a leftover cover.
    private static func anyExisting(_ paths: [String: String]) -> String? {
        for key in paths.keys.sorted() {
            if let p = paths[key].flatMap(resolve) { return p }
        }
        return nil
    }

    /// Puts the user's picture back on any display whose current Space still shows a cover
    /// while the Mac is unlocked.
    private func repairStuckCovers() {
        guard !LockScreenWallpaper.screenIsLocked() else { return }
        let lastKnown = UserDefaults.standard.dictionary(forKey: Self.lastKnownKey) as? [String: String] ?? [:]
        let lastOptions = UserDefaults.standard.dictionary(forKey: Self.lastKnownOptionsKey) as? [String: [String: Any]] ?? [:]
        let fallbackKey = lastKnown.keys.sorted().first
        for screen in NSScreen.screens {
            guard NSWorkspace.shared.desktopImageURL(for: screen)?.path.hasPrefix(folder.path) == true else { continue }
            let key = Self.key(for: screen)
            let useKey = lastKnown[key] != nil ? key : fallbackKey
            guard let path = useKey.flatMap({ lastKnown[$0] }).flatMap(Self.resolve) ?? Self.anyExisting(lastKnown) else {
                lockLog.error("cover stuck on \(key, privacy: .public) but no saved picture to put back")
                continue
            }
            do {
                try NSWorkspace.shared.setDesktopImageURL(URL(fileURLWithPath: path), for: screen,
                                                         options: Self.decodeOptions(useKey.flatMap { lastOptions[$0] }))
                lockLog.notice("repaired stuck cover on \(key, privacy: .public)")
            } catch {
                lockLog.error("repair failed for \(key, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func screenIsLocked() -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    func show(artwork url: URL) {
        guard let stamp = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              stamp != shownStamp else { return }
        shownStamp = stamp
        generation += 1
        let gen = generation
        saveOriginalsIfNeeded()

        // Render at 1× point resolution (capped at 2560px): the wallpaper is pure heavy blur +
        // vignette, so 1× looks identical at 4× less GPU/VRAM/disk work.
        let rawSize = NSScreen.screens.map { $0.frame.size }
            .max { $0.width * $0.height < $1.width * $1.height } ?? CGSize(width: 1728, height: 1117)
        let capScale = min(1, 2560 / max(rawSize.width, rawSize.height, 1))
        let size = CGSize(width: (rawSize.width * capScale).rounded(), height: (rawSize.height * capScale).rounded())
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // A fresh name each time: the system caches desktop pictures by URL.
        let dest = folder.appendingPathComponent("cover-\(UUID().uuidString).jpg")
        Task {
            let ok = await Task.detached(priority: .userInitiated) {
                Self.render(cover: url, size: size, to: dest)
            }.value
            guard ok, gen == generation else {
                if !ok, gen == generation { self.shownStamp = nil }
                try? FileManager.default.removeItem(at: dest)
                return
            }
            for screen in NSScreen.screens {
                try? NSWorkspace.shared.setDesktopImageURL(dest, for: screen, options: Self.fillOptions)
            }
            lockLog.notice("lock-screen wallpaper set to cover")
            removeRenderedCovers(except: dest)
        }
    }

    func restore() {
        generation += 1
        shownStamp = nil
        guard var originals = UserDefaults.standard.dictionary(forKey: Self.originalsKey) as? [String: String]
        else { return }
        var originalOptions = UserDefaults.standard.dictionary(forKey: Self.originalOptionsKey) as? [String: [String: Any]] ?? [:]
        let fallbackKey = originals.keys.sorted().first
        let fallbackPath = fallbackKey.flatMap { originals[$0] }
        let fallbackOptions = fallbackKey.flatMap { originalOptions[$0] }
        for screen in NSScreen.screens {
            let key = Self.key(for: screen)
            let showsCover = NSWorkspace.shared.desktopImageURL(for: screen)?.path.hasPrefix(folder.path) ?? false
            // A display without a saved picture (plugged in while locked) only gets one if it's
            // showing a cover, so it never ends up pointing at a deleted file.
            guard let saved = originals[key] ?? (showsCover ? fallbackPath : nil) else { continue }
            // A moved file is looked up by name; failing that, a display showing a cover gets
            // another saved picture instead of keeping the cover for good.
            guard let path = Self.resolve(saved) ?? (showsCover ? Self.anyExisting(originals) : nil) else {
                lockLog.error("saved picture for \(key, privacy: .public) is gone: \(saved, privacy: .public)")
                originals[key] = nil
                originalOptions[key] = nil
                continue
            }
            let savedOptions = originals[key] != nil ? originalOptions[key] : fallbackOptions
            let options = Self.decodeOptions(savedOptions)
            do {
                try NSWorkspace.shared.setDesktopImageURL(URL(fileURLWithPath: path), for: screen, options: options)
                originals[key] = nil
                originalOptions[key] = nil
            } catch {
                lockLog.error("desktop picture restore failed for \(key, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        // Displays that are off or unplugged right now keep their entry (and the cover they
        // still point at) until they come back.
        if originals.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.originalsKey)
            UserDefaults.standard.removeObject(forKey: Self.originalOptionsKey)
            removeRenderedCovers(except: nil)
        } else {
            UserDefaults.standard.set(originals, forKey: Self.originalsKey)
            UserDefaults.standard.set(originalOptions, forKey: Self.originalOptionsKey)
        }
        lockLog.notice("desktop picture restored (\(originals.count, privacy: .public) display(s) pending)")
        // The unlock animation can still be settling; check again once it has.
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard shownStamp == nil else { return }
            repairStuckCovers()
        }
    }

    private func saveOriginalsIfNeeded() {
        // Merged into what's saved: a display still pending from an earlier lock keeps its entry.
        var originals = UserDefaults.standard.dictionary(forKey: Self.originalsKey) as? [String: String] ?? [:]
        var originalOptions = UserDefaults.standard.dictionary(forKey: Self.originalOptionsKey) as? [String: [String: Any]] ?? [:]
        rememberUserPictures()
        for screen in NSScreen.screens {
            let key = Self.key(for: screen)
            guard originals[key] == nil,
                  let url = NSWorkspace.shared.desktopImageURL(for: screen),
                  !url.path.hasPrefix(folder.path) else { continue }
            originals[key] = Self.resolve(url.path) ?? url.path
            if let opts = NSWorkspace.shared.desktopImageOptions(for: screen) {
                originalOptions[key] = Self.encodeOptions(opts)
            }
        }
        UserDefaults.standard.set(originals, forKey: Self.originalsKey)
        UserDefaults.standard.set(originalOptions, forKey: Self.originalOptionsKey)
    }

    /// Records each display's current picture as the user's own, unless it's one of our covers.
    private func rememberUserPictures() {
        var lastKnown = UserDefaults.standard.dictionary(forKey: Self.lastKnownKey) as? [String: String] ?? [:]
        var lastOptions = UserDefaults.standard.dictionary(forKey: Self.lastKnownOptionsKey) as? [String: [String: Any]] ?? [:]
        for screen in NSScreen.screens {
            guard let url = NSWorkspace.shared.desktopImageURL(for: screen), !url.path.hasPrefix(folder.path) else { continue }
            let key = Self.key(for: screen)
            lastKnown[key] = Self.resolve(url.path) ?? url.path
            lastOptions[key] = NSWorkspace.shared.desktopImageOptions(for: screen).map(Self.encodeOptions)
        }
        UserDefaults.standard.set(lastKnown, forKey: Self.lastKnownKey)
        UserDefaults.standard.set(lastOptions, forKey: Self.lastKnownOptionsKey)
    }

    private static func encodeOptions(_ options: [NSWorkspace.DesktopImageOptionKey: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        if let scaling = options[.imageScaling] as? Int {
            out["imageScaling"] = scaling
        } else if let scaling = (options[.imageScaling] as? NSNumber)?.intValue {
            out["imageScaling"] = scaling
        }
        if let clipping = options[.allowClipping] as? Bool {
            out["allowClipping"] = clipping
        }
        if let color = options[.fillColor] as? NSColor,
           let data = try? NSKeyedArchiver.archivedData(withRootObject: color, requiringSecureCoding: true) {
            out["fillColor"] = data
        }
        return out
    }

    private static func decodeOptions(_ dict: [String: Any]?) -> [NSWorkspace.DesktopImageOptionKey: Any] {
        guard let dict else { return fillOptions }
        var out: [NSWorkspace.DesktopImageOptionKey: Any] = [:]
        if let scaling = dict["imageScaling"] as? Int {
            out[.imageScaling] = scaling
        }
        if let clipping = dict["allowClipping"] as? Bool {
            out[.allowClipping] = clipping
        }
        if let data = dict["fillColor"] as? Data,
           let color = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: data) {
            out[.fillColor] = color
        }
        return out.isEmpty ? fillOptions : out
    }

    private func removeRenderedCovers(except keep: URL?) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let gone = files.filter { $0.lastPathComponent != keep?.lastPathComponent }
        for file in gone {
            try? FileManager.default.removeItem(at: file)
        }
        Self.purgeSystemCache(for: gone)
    }

    /// macOS keeps a full-size BMP (20–60 MB, one per display size) of every desktop picture it
    /// has shown, in the wallpaper agent's cache, and never deletes them. Each song's cover is a
    /// new file, so that cache grew to 30 GB by Nov 2026. Its files are named
    /// `<sha256 of the picture's path>-<width>-<height>-…bmp`, so the entries of the covers we
    /// just deleted can be found and removed exactly; the user's own pictures are never touched.
    private static let systemCacheFolder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Containers/com.apple.wallpaper.agent/Data/Library/Caches/com.apple.wallpaper.caches/extension-com.apple.wallpaper.extension.image")

    private static func purgeSystemCache(for covers: [URL]) {
        guard !covers.isEmpty else { return }
        let prefixes = Set(covers.map { url in
            SHA256.hash(data: Data(url.path.utf8)).map { String(format: "%02x", $0) }.joined()
        })
        let folder = systemCacheFolder
        Task.detached(priority: .utility) {
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: folder.path) } catch {
                lockLog.error("can't read the wallpaper cache: \(error.localizedDescription, privacy: .public)")
                return
            }
            var removed = 0
            for name in names {
                guard let hash = name.split(separator: "-").first, prefixes.contains(String(hash)) else { continue }
                if (try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))) != nil { removed += 1 }
            }
            if removed > 0 { lockLog.notice("removed \(removed) cached wallpaper copies of old covers") }
        }
    }

    /// The display's UUID: unlike its display number, it stays the same across reconnects
    /// and restarts.
    private static func key(for screen: NSScreen) -> String {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue()
        else { return "main" }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private nonisolated static func render(cover: URL, size: CGSize, to dest: URL) -> Bool {
        guard let image = CoverBackdrop.image(cover: cover, size: size) else { return false }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
        let options = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.85]
        do {
            try CoverBackdrop.context.writeJPEGRepresentation(of: image, to: dest, colorSpace: space, options: options)
            return true
        } catch {
            lockLog.error("wallpaper render failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}

/// The lock screen owns the keyboard focus, so the panel never becomes key or active. Taking
/// the first click lets the buttons respond to that click instead of swallowing it.
/// Takes any click and reports it; drawn at ~1 % black, the least macOS still counts as a
/// surface (clicks go through fully clear pixels).
private final class ClickCatcherView: NSView {
    private let onClick: () -> Void

    init(onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.012).cgColor
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick() }
}

private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

