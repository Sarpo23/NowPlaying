import AppKit
import CoreAudio
import CoreImage
import SwiftUI
import os.log

private let lockLog = Logger(subsystem: "samuel.NowPlaying", category: "lockscreen")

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
    private typealias ShowSpaces = @convention(c) (Int32, CFArray) -> Int32
    private typealias AddWindowsAndRemoveFromSpaces = @convention(c) (Int32, UInt64, CFArray, Int32) -> Int32

    /// kSLSSpaceAbsoluteLevelNotificationCenterAtScreenLock: where the system's own lock-screen
    /// notifications live — just above the lock screen itself (300), and still clickable.
    private static let lockScreenLevel: Int32 = 400
    /// kSLSSpaceAbsoluteLevelScreenLock: spaces below 300 are hidden while locked, so the
    /// backdrop must live at 300 with a low window level (.floating) below the clock/login UI.
    static let lockScreenBackdropLevel: Int32 = 300

    private let connection: Int32
    private let space: UInt64
    private let addWindows: AddWindowsAndRemoveFromSpaces

    init?(level: Int32 = lockScreenLevel) {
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
        addWindows = add
        let levelErr = setLevel(connection, space, level)
        let showErr = show(connection, [NSNumber(value: space)] as CFArray)
        lockLog.notice("SkyLight space \(self.space, privacy: .public) level \(level, privacy: .public) on connection \(self.connection, privacy: .public) (setLevel \(levelErr, privacy: .public), show \(showErr, privacy: .public))")
    }

    /// Moves `window` onto the lock-screen space. The window must already be ordered in (it
    /// has no window-server number before that).
    func adopt(_ window: NSWindow) {
        let err = addWindows(connection, space, [NSNumber(value: window.windowNumber)] as CFArray, 7)
        lockLog.notice("moved window \(window.windowNumber, privacy: .public) to lock-screen space (err \(err, privacy: .public))")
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
    /// change events). Nothing is read while unlocked.
    private static let resyncInterval: TimeInterval = 10

    private let poller: MusicPoller
    private let model = LockScreenModel()
    private lazy var skyLight = SkyLightSpace()
    private lazy var backdropSkyLight = SkyLightSpace(level: SkyLightSpace.lockScreenBackdropLevel)
    /// One per display, in `NSScreen.screens` order.
    private var panels: [NSPanel] = []
    private var backdropPanels: [NSPanel] = []
    private var isLocked = false
    private var screensAsleep = false
    private var saverWasActiveWhileLocked = false
    private var resyncTimer: Timer?
    private var idleTimer: Timer?
    private var artworkStamp: Date?
    private var backdropArtworkStamp: Date?
    private var artworkGeneration = 0
    private var backdropGeneration = 0
    private var backdropImage: CGImage?
    private var progressGeneration = 0
    private var hideTask: Task<Void, Never>?
    private let wallpaper = LockScreenWallpaper()

    /// Launch with `-lockScreenPreview YES` to show the card on the desktop for design work.
    private let isPreview = UserDefaults.standard.bool(forKey: "lockScreenPreview")

    init(poller: MusicPoller) {
        self.poller = poller
    }

    private var isEnabled: Bool {
        UserDefaults(suiteName: MusicPoller.groupID)?.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    private var isWallpaperEnabled: Bool {
        UserDefaults(suiteName: MusicPoller.groupID)?.object(forKey: Self.wallpaperEnabledKey) as? Bool ?? true
    }

    func start() {
        poller.onUpdate { [weak self] info in self?.trackDidChange(info) }

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setLocked(true) }
        }
        dnc.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setLocked(false) }
        }
        // While the screen saver runs it is the lock screen's backdrop, with this panel on top;
        // its buttons come back once the saver gives way to the regular lock screen.
        dnc.addObserver(forName: Notification.Name("com.apple.screensaver.didstart"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setSaverRunning(true) }
        }
        for name in ["com.apple.screensaver.willstop", "com.apple.screensaver.didstop", "samuel.NowPlaying.saverDidStop"] {
            dnc.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setSaverRunning(false) }
            }
        }
        // Monitors come and go (or sleep) while locked: keep one card per display.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isLocked else { return }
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
        setLocked(isPreview || Self.screenIsLocked())
    }

    private func setScreensAsleep(_ asleep: Bool) {
        guard asleep != screensAsleep else { return }
        screensAsleep = asleep
        updateResyncTimer()
        updateVisibility()
    }

    private static func screenIsLocked() -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    // MARK: State

    private func setLocked(_ locked: Bool) {
        let wasLocked = isLocked
        isLocked = locked || isPreview
        if !isLocked {
            if wasLocked { saverWasActiveWhileLocked = false }
            setSaverRunning(false)
        }
        updateResyncTimer()
        updateVisibility()
    }

    private func updateResyncTimer() {
        resyncTimer?.invalidate()
        resyncTimer = nil
        idleTimer?.invalidate()
        idleTimer = nil
        guard isLocked && !screensAsleep else { return }
        if poller.activeTrack != nil { refreshProgress() }
        if model.isPlaying {
            resyncTimer = Timer.scheduledTimer(withTimeInterval: Self.resyncInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshProgress()
                    // Picks up a pause turning idle (see MusicPoller.idleAfter) while locked.
                    self?.updateVisibility()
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

    private func setSaverRunning(_ running: Bool) {
        if running {
            saverWasActiveWhileLocked = true
            loadBackdropIfChanged()
        }
        guard running != model.hidesControls else { return }
        withAnimation(.smooth(duration: 0.4)) { model.hidesControls = running }
        updateVisibility()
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
        if trackChanged {
            progressGeneration += 1
            model.isFavorite = nil
            model.position = 0
            model.duration = 0
            model.positionDate = Date()
        }
        // Only decode artwork & compute GPU glow while actually locked and awake.
        if isLocked && !screensAsleep {
            loadArtworkIfChanged()
            if playStateChanged || trackChanged || (model.isPlaying != (resyncTimer != nil)) {
                updateResyncTimer()
            } else {
                refreshProgress()
            }
        }
        updateVisibility()
    }

    private func loadArtworkIfChanged() {
        guard let url = poller.artworkURL,
              let stamp = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              stamp != artworkStamp else { return }
        artworkGeneration += 1
        let gen = artworkGeneration
        Task {
            let assets = await Task.detached(priority: .userInitiated) {
                CoverAssets.make(from: url, maxPixelSize: 880)
            }.value
            guard gen == self.artworkGeneration, let assets else { return }
            self.artworkStamp = stamp
            self.model.setCover(assets)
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
            model.isFavorite   = progress.favorite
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
        case .previous:
            poller.perform("previous track")
        case .favorite:
            progressGeneration += 1
            let favorite = !(model.isFavorite ?? false)
            model.isFavorite = favorite
            poller.setFavorite(favorite)
        }
    }

    // MARK: Window

    private func updateVisibility() {
        let active = isLocked && isEnabled && poller.activeTrack != nil && (isPreview || skyLight != nil)
        let shouldShow = active && !screensAsleep
        lockLog.notice("visibility: locked \(self.isLocked, privacy: .public) asleep \(self.screensAsleep, privacy: .public) enabled \(self.isEnabled, privacy: .public) track \(self.poller.activeTrack != nil, privacy: .public) skylight \(self.skyLight != nil, privacy: .public) -> show \(shouldShow, privacy: .public)")
        shouldShow ? show() : hide()

        // When macOS exits the screen saver on lid open into the Lock Screen without changing
        // the system wallpaper, keep the cover backdrop visible underneath the lock UI.
        let showBackdrop = shouldShow && saverWasActiveWhileLocked && !model.hidesControls && !isWallpaperEnabled && !isPreview && backdropSkyLight != nil
        lockLog.notice("backdrop: saverWasActive \(self.saverWasActiveWhileLocked, privacy: .public) hidesControls \(self.model.hidesControls, privacy: .public) -> showBackdrop \(showBackdrop, privacy: .public)")
        showBackdrop ? showBackdrops() : hideBackdrops()

        // Never while previewing: that would swap the desktop picture of an unlocked Mac.
        // While displays are asleep, skip rendering new wallpapers without restoring yet.
        if !active || isPreview || !isWallpaperEnabled {
            wallpaper.restore()
        } else if shouldShow, let art = largestArtwork() {
            wallpaper.show(artwork: art)
        }
    }

    private func showBackdrops() {
        loadBackdropIfChanged()
        let screens = NSScreen.screens
        while backdropPanels.count > screens.count { tearDown(backdropPanels.removeLast()) }
        while backdropPanels.count < screens.count { backdropPanels.append(makeBackdropPanel()) }
        for (panel, screen) in zip(backdropPanels, screens) {
            panel.setFrame(screen.frame, display: true)
            (panel.contentView as? BackdropView)?.setImage(backdropImage)
            guard !panel.isVisible else { continue }
            panel.orderFrontRegardless()
            backdropSkyLight?.adopt(panel)
        }
    }

    private func hideBackdrops() {
        guard !backdropPanels.isEmpty else { return }
        backdropPanels.forEach(tearDown)
        backdropPanels = []
    }

    private func makeBackdropPanel() -> NSPanel {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = true
        panel.backgroundColor = .black
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        let view = BackdropView(frame: .zero)
        view.setImage(backdropImage)
        panel.contentView = view
        return panel
    }

    private func loadBackdropIfChanged() {
        guard let url = largestArtwork(),
              let stamp = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              stamp != backdropArtworkStamp else { return }
        let targetSize = NSScreen.main.map {
            CGSize(width: $0.frame.width * $0.backingScaleFactor, height: $0.frame.height * $0.backingScaleFactor)
        } ?? CGSize(width: 2880, height: 1800)
        backdropGeneration += 1
        let gen = backdropGeneration
        Task {
            let image: CGImage? = await Task.detached(priority: .userInitiated) {
                guard let ci = CoverBackdrop.image(cover: url, size: targetSize) else { return nil }
                return CoverBackdrop.context.createCGImage(ci, from: ci.extent)
            }.value
            guard gen == self.backdropGeneration, let image else { return }
            self.backdropArtworkStamp = stamp
            self.backdropImage = image
            lockLog.notice("backdrop rendered \(image.width, privacy: .public)x\(image.height, privacy: .public)")
            for panel in self.backdropPanels {
                (panel.contentView as? BackdropView)?.setImage(image)
            }
        }
    }

    /// The large cover when there is one; covers saved before it existed only have the
    /// widget-sized copy.
    private func largestArtwork() -> URL? {
        if let large = poller.largeArtworkURL, FileManager.default.fileExists(atPath: large.path) { return large }
        return poller.artworkURL
    }

    private func show() {
        hideTask?.cancel()
        hideTask = nil
        loadArtworkIfChanged()
        let screens = NSScreen.screens
        while panels.count > screens.count { tearDown(panels.removeLast()) }
        while panels.count < screens.count { panels.append(makePanel()) }
        for (panel, screen) in zip(panels, screens) {
            position(panel, on: screen)
            guard !panel.isVisible else { continue }
            panel.orderFrontRegardless()
            if !isPreview { skyLight?.adopt(panel) }
        }
        guard !model.isShown else { return }
        withAnimation(.smooth(duration: 0.6)) { model.isShown = true }
    }

    private func hide() {
        hideTask?.cancel()
        hideTask = nil
        guard !panels.isEmpty else { return }
        // Unlocking clears synchronously: the lock-screen space floats over the desktop too.
        if !isLocked {
            model.isShown = false
            panels.forEach(tearDown)
            panels = []
            return
        }
        withAnimation(.smooth(duration: 0.25)) { model.isShown = false }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            panels.forEach(tearDown)
            panels = []
        }
    }

    /// Tears the view down too: a hidden SwiftUI view keeps its animations and timers running,
    /// which cost ~20 % CPU for as long as music played on an unlocked Mac.
    private func tearDown(_ panel: NSPanel) {
        panel.orderOut(nil)
        panel.contentView = nil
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
                              width: size.width, height: size.height), display: true)
    }

    /// Picks a symbol for the current default output device: its name tells AirPods models
    /// apart, its transport type the rest.
    static func outputDeviceSymbol() -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return "laptopcomputer" }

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
                guard let self, self.shownStamp == nil,
                      UserDefaults.standard.dictionary(forKey: Self.originalsKey) != nil else { return }
                self.restore()
            }
        }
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
            guard let path = originals[key] ?? (showsCover ? fallbackPath : nil) else { continue }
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
    }

    private func saveOriginalsIfNeeded() {
        // Merged into what's saved: a display still pending from an earlier lock keeps its entry.
        var originals = UserDefaults.standard.dictionary(forKey: Self.originalsKey) as? [String: String] ?? [:]
        var originalOptions = UserDefaults.standard.dictionary(forKey: Self.originalOptionsKey) as? [String: [String: Any]] ?? [:]
        for screen in NSScreen.screens {
            let key = Self.key(for: screen)
            guard originals[key] == nil,
                  let url = NSWorkspace.shared.desktopImageURL(for: screen),
                  !url.path.hasPrefix(folder.path) else { continue }
            originals[key] = url.path
            if let opts = NSWorkspace.shared.desktopImageOptions(for: screen) {
                originalOptions[key] = Self.encodeOptions(opts)
            }
        }
        UserDefaults.standard.set(originals, forKey: Self.originalsKey)
        UserDefaults.standard.set(originalOptions, forKey: Self.originalOptionsKey)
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
        for file in files where file.lastPathComponent != keep?.lastPathComponent {
            try? FileManager.default.removeItem(at: file)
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

/// Draws the cover backdrop in a dedicated sublayer so AppKit's layer-backed redraws never
/// wipe `layer.contents` back to black when the panel resizes or displays.
private final class BackdropView: NSView {
    private let imageLayer = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.frame = bounds
        imageLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(imageLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        CATransaction.commit()
    }

    func setImage(_ image: CGImage?) {
        imageLayer.contents = image
    }
}

/// The lock screen owns the keyboard focus, so the panel never becomes key or active. Taking
/// the first click lets the buttons respond to that click instead of swallowing it.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

