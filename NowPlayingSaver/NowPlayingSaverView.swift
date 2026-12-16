import CoreImage
import ImageIO
import ScreenSaver
import SwiftUI

/// Screen saver that shows what's playing exactly the way the lock screen does — the same
/// player card (PlayerCard.swift, compiled in from the app) at the same spot over the same
/// full-screen cover — so going from the saver to the lock screen changes nothing on screen.
/// macOS draws its own clock on top, which is why there's none here. The data comes from the
/// NowPlaying app (see ScreenSaverBridge.swift): the sandboxed saver host can't ask Music itself.
@objc(NowPlayingSaverView)
final class NowPlayingSaverView: ScreenSaverView {
    private let model = LockScreenModel()
    private let state = SaverState()
    private let wall = CoverWallView()
    private let backdrop = SaverBackdropView()
    private let goldHalo = GoldHaloView()

    private var cardHost: NSView?
    private var isActive = true
    private var pausedForSleep = false
    private var didNotifyStop = false
    private nonisolated(unsafe) var stopObserver: NSObjectProtocol?
    private nonisolated(unsafe) var sleepObserver: NSObjectProtocol?
    private nonisolated(unsafe) var wakeObserver: NSObjectProtocol?

    private let isThumbnail: Bool

    override init?(frame: NSRect, isPreview: Bool) {
        isThumbnail = isPreview
        super.init(frame: frame, isPreview: isPreview)
        // animateOneFrame only polls the state file; the views redraw on their own.
        animationTimeInterval = 1
        model.isShown = true
        wall.frame = bounds
        wall.autoresizingMask = [.width, .height]
        addSubview(wall)
        backdrop.frame = bounds
        backdrop.autoresizingMask = [.width, .height]
        addSubview(backdrop)
        goldHalo.frame = bounds
        goldHalo.autoresizingMask = [.width, .height]
        addSubview(goldHalo)
        let host = NSHostingView(rootView: SaverRootView(model: model, state: state))
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
        cardHost = host
        // Match the display up front so secondary monitors render at their own size on init
        // and the primary display doesn't trigger a redundant reload/melt in viewDidMoveToWindow.
        if !isPreview {
            state.screen = NSScreen.screens.first { $0.frame.size == frame.size }
        }
        // Start on the backdrop as soon as the host creates the view, which is a moment before
        // it puts it on screen: by then the colours are usually ready, instead of the saver
        // opening on black (this call was dropped on 20 Nov and the black start came with it).
        reload()

        // The host often never calls stopAnimation() and keeps old instances alive, so also
        // call stopAnimation() on "saver is going away" (for full-screen instances, not System
        // Settings thumbnails) so `isAnimating` clears and display wake can't revive a zombie.
        stopObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screensaver.willstop"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isThumbnail else { return }
                self.pausedForSleep = false
                self.stopAnimation()
            }
        }
        let ws = NSWorkspace.shared.notificationCenter
        sleepObserver = ws.addObserver(
            forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.isActive {
                    self.pausedForSleep = true
                    self.pauseForSleep()
                }
            }
        }
        wakeObserver = ws.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.pausedForSleep, self.isAnimating, self.window != nil else { return }
                self.pausedForSleep = false
                self.isActive = true
                self.model.isShown = true
                self.backdrop.setMotionEnabled(self.motionEnabled)
                self.wall.setMotionEnabled(self.motionEnabled)
                self.stateStamp = nil
                self.reload()
            }
        }
    }

    deinit {
        if let stopObserver {
            DistributedNotificationCenter.default().removeObserver(stopObserver)
        }
        let ws = NSWorkspace.shared.notificationCenter
        if let sleepObserver { ws.removeObserver(sleepObserver) }
        if let wakeObserver { ws.removeObserver(wakeObserver) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Stops timers/animations while displays sleep without fading the backdrop to black,
    /// so waking on the Lock Screen keeps the cover background visible immediately.
    private func pauseForSleep() {
        isActive = false
        model.isShown = false
        wall.setMotionEnabled(false)
        backdrop.setMotionEnabled(false)
    }

    private func pauseAll() {
        isActive = false
        model.isShown = false
        wall.tearDown()
        backdrop.setRunning(false)
        goldHalo.tearDown()
    }

    override func startAnimation() {
        super.startAnimation()
        pausedForSleep = false
        didNotifyStop = false
        isActive = true
        model.isShown = true
        backdrop.setMotionEnabled(motionEnabled)
        wall.setMotionEnabled(motionEnabled)
        holdCardBriefly()
        stateStamp = nil
        reload()
    }

    /// Keeps this saver's own card hidden for `cardDelay`, then lets `reload` decide (it stays
    /// hidden if the Mac locked meanwhile — the app's card shows there instead).
    private func holdCardBriefly() {
        guard !isThumbnail else { cardMayShow = true; return }
        cardMayShow = false
        cardDelayGeneration += 1
        let gen = cardDelayGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.cardDelay) { [weak self] in
            guard let self, gen == self.cardDelayGeneration else { return }
            self.cardMayShow = true
            self.stateStamp = nil
            self.reload()
        }
    }

    private func notifySaverStoppedIfNeeded() {
        guard !isThumbnail, !didNotifyStop else { return }
        didNotifyStop = true
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("samuel.NowPlaying.saverDidStop"),
            object: nil, userInfo: nil, deliverImmediately: true
        )
    }

    override func stopAnimation() {
        super.stopAnimation()
        pausedForSleep = false
        // Freeze on the current cover colours (0% CPU/GPU, timers stopped) instead of fading
        // to black, since macOS keeps the stopped ScreenSaverView on screen behind the Lock UI.
        pauseForSleep()
        notifySaverStoppedIfNeeded()
    }

    override func animateOneFrame() {
        guard isActive else { return }
        reload()
    }

    /// The host makes one saver per display; size the card and backdrop for this one.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else {
            pausedForSleep = false
            pauseAll()
            notifySaverStoppedIfNeeded()
            return
        }
        guard let screen = window.screen, screen != state.screen else { return }
        state.screen = screen
        stateStamp = nil
        backdropCoverName = nil
        cardCoverName = nil
        reload()
    }

    override var hasConfigureSheet: Bool { false }
    override var configureSheet: NSWindow? { nil }

    // MARK: State file

    /// ~/Library/Application Support/NowPlaying/ScreenSaver — must match ScreenSaverBridge.
    /// The real home is looked up directly: inside the sandbox, the usual APIs point at the
    /// host's container instead.
    private static let folder: URL = {
        let home = getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/NowPlaying/ScreenSaver", isDirectory: true)
    }()

    private var stateStamp: Date?
    private var motionEnabled = true
    private var backdropCoverName: String?
    private var cardCoverName: String?
    private var cardCoverGeneration = 0
    /// False for `cardDelay` after each start (see `reload`).
    private var cardMayShow = false
    private static let cardDelay: TimeInterval = 1.0
    private var cardDelayGeneration = 0

    private func reload() {
        guard isActive else { return }
        let stateURL = Self.folder.appendingPathComponent("state.json")
        guard let stamp = try? stateURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              stamp != stateStamp,
              let data = try? Data(contentsOf: stateURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        stateStamp = stamp

        let hasTrack = json["hasTrack"] as? Bool ?? false
        // The app drops the track once it has been paused for a while (`MusicPoller.idleAfter`);
        // until then a paused song keeps its cover backdrop, like the lock screen does. After
        // that the cover wall takes over.
        if !hasTrack { wall.reloadCovers(from: Self.folder.appendingPathComponent("history", isDirectory: true)) }
        // Off in Settings: both the song backdrop and the cover wall hold still.
        let motion = json["motion"] as? Bool ?? true
        motionEnabled = motion
        backdrop.setMotionEnabled(motion)
        wall.setMotionEnabled(motion)
        wall.setRunning(!hasTrack)
        backdrop.setRunning(hasTrack)
        backdrop.setPlaying(json["isPlaying"] as? Bool ?? false)
        let nextTitle = json["title"] as? String ?? ""
        let nextArtist = json["artist"] as? String ?? ""
        let nextAlbum = json["album"] as? String ?? ""
        let nextPlaying = json["isPlaying"] as? Bool ?? false
        let nextGolden = json["golden"] as? Bool ?? false
        let nextRed = json["red"] as? Bool ?? false
        let nextCredit = (json["credit"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if state.hasTrack != hasTrack || model.title != nextTitle || model.artist != nextArtist
            || model.album != nextAlbum || model.isPlaying != nextPlaying || model.isGolden != nextGolden
            || model.isRed != nextRed || model.credit != nextCredit {
            withAnimation(.easeInOut(duration: 0.5)) {
                if state.hasTrack != hasTrack { state.hasTrack = hasTrack }
                if model.title != nextTitle { model.title = nextTitle }
                if model.artist != nextArtist { model.artist = nextArtist }
                if model.album != nextAlbum { model.album = nextAlbum }
                if model.isPlaying != nextPlaying { model.isPlaying = nextPlaying }
                if model.isGolden != nextGolden { model.isGolden = nextGolden }
                if model.isRed != nextRed { model.isRed = nextRed }
                if model.credit != nextCredit { model.credit = nextCredit }
            }
        }
        goldHalo.setRed(model.isRed)
        goldHalo.setVisible(hasTrack && model.isGolden)
        let nextSource = (json["source"] as? String).flatMap(Source.init(rawValue:)) ?? .music
        if model.source != nextSource { model.source = nextSource }
        let nextFavorite = json["favorite"] as? Bool
        if model.isFavorite != nextFavorite { model.isFavorite = nextFavorite }
        let nextOutput = json["output"] as? String ?? "laptopcomputer"
        if model.outputSymbol != nextOutput { model.outputSymbol = nextOutput }
        model.position     = json["position"] as? Double ?? 0
        model.duration     = json["duration"] as? Double ?? 0
        model.positionDate = (json["sampledAt"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
        // Once the Mac is locked the app's lock-screen panel draws the player at this exact
        // spot, on top of the saver — drawing it here too showed a second, stale copy behind
        // it. So the saver keeps only the backdrop then (the settings thumbnail always shows it).
        // Its own card waits a moment after the saver starts: the Mac usually locks a beat
        // later and the app's lock-screen card grows in at this same spot, and for that beat
        // both showed — the saver's already full-size behind the growing one ("double").
        let nextShowsCard = isThumbnail || (cardMayShow && !(json["locked"] as? Bool ?? false))
        if state.showsCard != nextShowsCard { state.showsCard = nextShowsCard }

        if let name = json["cover"] as? String {
            let url = Self.folder.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) {
                // Cover may still be moving into place; retry on the next 1 s tick.
                stateStamp = nil
                return
            }
            if name != backdropCoverName {
                backdropCoverName = name
                let targetPoints = isThumbnail && bounds.width > 0 && bounds.height > 0 ? bounds.size : nil
                backdrop.setCover(url, screen: state.screen, overridePoints: targetPoints) { [weak self] ok in
                    guard let self, !ok, self.backdropCoverName == name else { return }
                    self.backdropCoverName = nil
                    self.stateStamp = nil
                }
            }
            // Only decode card artwork + blurs + glow when this saver actually shows the card.
            if state.showsCard, name != cardCoverName {
                cardCoverGeneration += 1
                let gen = cardCoverGeneration
                Task {
                    let assets = await Task.detached(priority: .userInitiated) {
                        CoverAssets.make(from: url, maxPixelSize: 880)
                    }.value
                    guard gen == self.cardCoverGeneration else { return }
                    guard let assets else {
                        self.stateStamp = nil
                        return
                    }
                    self.cardCoverName = name
                    self.model.setCover(assets)
                }
            }
        }
    }
}

@MainActor @Observable
final class SaverState {
    var hasTrack = false
    var showsCard = false
    /// The display this saver instance covers; nil until it's on screen.
    var screen: NSScreen?

    /// Height in points of the display the card is laid out for.
    var screenHeight: CGFloat? { (screen ?? NSScreen.screens.first)?.frame.height }
}

struct SaverRootView: View {
    let model: LockScreenModel
    let state: SaverState

    var body: some View {
        GeometryReader { geo in
            // Laid out in the lock screen's own points, then scaled to fit — so the small
            // preview in System Settings is a scaled-down copy of the real thing.
            let screenHeight = state.screenHeight ?? geo.size.height
            let scale = screenHeight > 0 ? geo.size.height / screenHeight : 1
            // Only the card: the backdrop (or, without a track, the cover wall) is drawn by the
            // views underneath.
            ZStack {
                if state.hasTrack {
                    if state.showsCard {
                        LockScreenPlayerView(model: model, showsControls: false,
                                             scale: LockScreenPlayerView.fitScale(screenHeight: screenHeight)) { _ in }
                            .scaleEffect(scale)
                            // Same spot as the lock-screen panel (see LockScreenPlayer.position(_:on:)).
                            .position(x: geo.size.width / 2,
                                      y: geo.size.height * (1 - LockScreenPlayerView.centerFromBottom))
                            .transition(.opacity)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
    }
}

// MARK: - Backdrop

/// The backdrop while a song is up: the cover's colours (the same soft field the lock screen
/// gets as its wallpaper) drifting very slowly under a fixed vignette and grain. Two copies of
/// the field move against each other — one circling, one mirrored and turning, half
/// see-through — so the colours keep melting into new shapes instead of just sliding by. Moved
/// only a few times a second (see `movesPerSecond`): the motion is what costs, not the picture.
final class SaverBackdropView: NSView {
    private let circling = CALayer()
    private let turning = CALayer()
    private let mirrored = CALayer()
    private let shading = CALayer()
    /// Dims the colours while the music is paused.
    private let hush = CALayer()
    private var shadingSize: CGSize = .zero
    private var coverGeneration = 0
    private var isRunning = false
    private var isPlaying = true
    private var motionEnabled = true
    private var arrangedSize: CGSize = .zero
    /// Backdrops rendered in this process for the current cover, one per screen size (the
    /// MacBook and the monitor differ), so a fresh view on either screen can reuse its own.
    private static var renders: [String: (colours: CGImage, shading: Any, points: CGSize)] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        for field in [circling, mirrored] {
            field.contentsGravity = .resizeAspectFill
            field.isOpaque = true
        }
        mirrored.transform = CATransform3DMakeScale(-1, 1, 1)
        turning.addSublayer(mirrored)
        turning.opacity = 0.5
        shading.contentsGravity = .resize
        // The real screen-saver host never calls layout() on its views; autoresizing keeps
        // the shading full-screen all the same.
        shading.frame = bounds
        shading.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        hush.backgroundColor = NSColor.black.cgColor
        hush.opacity = 0
        hush.frame = bounds
        hush.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        for sublayer in [circling, turning, hush, shading] { layer?.addSublayer(sublayer) }
        alphaValue = 0
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        ticker?.invalidate()
    }

    /// Shows `cover`'s colours, melting over from the previous song's. Rendered off the main
    /// thread so cover changes never stall animations.
    func setCover(_ cover: URL, screen: NSScreen?, overridePoints: CGSize? = nil,
                  completion: (@MainActor (Bool) -> Void)? = nil) {
        let screen = screen ?? window?.screen ?? NSScreen.screens.first
        let scale = screen?.backingScaleFactor ?? 2
        let points = overridePoints ?? screen?.frame.size ?? CGSize(width: 1728, height: 1117)
        let size = CGSize(width: points.width * scale, height: points.height * scale)
        let needsShading = points != shadingSize
        coverGeneration += 1
        let gen = coverGeneration
        // macOS often reuses the saver process and makes a fresh view in it: take the backdrop
        // the previous view already rendered (the very same images, nothing re-encoded), so the
        // new view doesn't go black and fade up again.
        let key = "\(cover.path)|\(Int(size.width))x\(Int(size.height))"
        if let last = Self.renders[key], overridePoints == nil {
            // macOS can run two saver views at once in this process; the second to see a new
            // cover finds it here. If a backdrop is already up, melt to it like any change —
            // set instantly, it cut over in one frame on whichever view rendered second (11 Dec).
            let melts = circling.contents != nil && isRunning
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shadingSize = last.points
            shading.contents = last.shading
            for field in [circling, mirrored] {
                if melts {
                    let melt = CATransition()
                    melt.type = .fade
                    melt.duration = 1.6
                    melt.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    melt.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 24, preferred: 20)
                    field.add(melt, forKey: "melt")
                }
                field.contents = last.colours
            }
            CATransaction.commit()
            revealPending = false
            if isRunning {
                // A short, eased fade rather than a cut: popping in on one frame read as a stutter.
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.4
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    animator().alphaValue = 1
                }
            }
            completion?(true)
            return
        }
        Task {
            let rendered: (colours: CGImage, shading: CGImage?)? = await Task.detached(priority: .userInitiated) {
                guard let field = CoverBackdrop.field(cover: cover, size: size),
                      let colours = CoverBackdrop.context.createCGImage(field, from: field.extent)
                else { return nil }
                let shadeImg = needsShading
                    ? CoverBackdrop.context.createCGImage(
                        CoverBackdrop.shading(size: points), from: CGRect(origin: .zero, size: points))
                    : nil
                return (colours, shadeImg)
            }.value
            guard gen == self.coverGeneration else { return }
            guard let rendered else {
                completion?(false)
                return
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if let shadeImg = rendered.shading {
                self.shadingSize = points
                self.shading.contents = shadeImg
            }
            if overridePoints == nil, let shade = self.shading.contents {
                // One per screen size for the current cover; older covers are dropped.
                Self.renders = Self.renders.filter { $0.key.hasPrefix(cover.path + "|") }
                Self.renders[key] = (rendered.colours, shade, points)
            }
            for field in [self.circling, self.mirrored] {
                if field.contents != nil, self.isRunning {
                    let melt = CATransition()
                    melt.type = .fade
                    melt.duration = 1.6
                    melt.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    melt.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 24, preferred: 20)
                    field.add(melt, forKey: "melt")
                }
                field.contents = rendered.colours
            }
            CATransaction.commit()
            self.revealIfPending()
            completion?(true)
        }
    }

    func setRunning(_ running: Bool) {
        guard running != isRunning else { return }
        isRunning = running
        if running {
            arrange()
        } else {
            circling.removeAnimation(forKey: "melt")
            mirrored.removeAnimation(forKey: "melt")
        }
        updateTicking()
        if running && circling.contents == nil {
            // No colours yet (a fresh saver process): wait for them in `setCover` and fade in
            // then, instead of a long fade that spent most of its time on black.
            revealPending = true
            return
        }
        revealPending = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = running ? 0.4 : 0.8
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = running ? 1 : 0
        }
    }

    /// Set while running but still waiting for the first colours.
    private var revealPending = false

    /// The same short, eased fade the reused-backdrop path uses.
    private func revealIfPending() {
        guard revealPending, isRunning else { return }
        revealPending = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.4
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
        }
    }

    /// Settings can switch the drift off altogether.
    func setMotionEnabled(_ enabled: Bool) {
        guard enabled != motionEnabled else { return }
        motionEnabled = enabled
        updateTicking()
    }

    /// Paused, the backdrop goes quiet: the colours dim and hold still until the music is back.
    func setPlaying(_ playing: Bool) {
        guard playing != isPlaying else { return }
        isPlaying = playing
        updateTicking()
        CATransaction.begin()
        CATransaction.setAnimationDuration(1.2)
        hush.opacity = playing ? 0 : 0.3
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        if isRunning, bounds.size != arrangedSize { arrange() }
    }

    /// Sizes the layers for the view.
    private func arrange() {
        arrangedSize = bounds.size
        guard bounds.width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shading.frame = bounds
        hush.frame = bounds
        // Larger than the screen by more than it wanders, so its edges never show.
        circling.bounds = CGRect(x: 0, y: 0, width: bounds.width * 1.3, height: bounds.height * 1.3)
        // A square that covers the screen at any angle.
        let side = hypot(bounds.width, bounds.height) * 1.1
        turning.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        turning.position = CGPoint(x: bounds.midX, y: bounds.midY)
        mirrored.frame = turning.bounds
        CATransaction.commit()
        place()
    }

    // MARK: Motion

    /// How often the colours move, per second. The field is pure blur moving on 45 s / 130 s
    /// cycles, so 6 steps/s looks continuous while cutting full-screen GPU recomposites by 40%.
    private static let movesPerSecond: Double = 6

    private static let circlePeriod: Double = 45     // seconds per lap
    private static let turnPeriod: Double = 130       // seconds per turn

    private nonisolated(unsafe) var ticker: Timer?
    private var tickRate: Double = 0
    /// Seconds of motion so far; stands still while paused, so it resumes where it stopped.
    private var travelled: Double = 0
    private var lastTick: CFTimeInterval = 0

    /// Runs the motion only while it can be seen and the music plays.
    private func updateTicking() {
        let rate = isRunning && isPlaying && motionEnabled ? Self.movesPerSecond : 0
        guard rate != tickRate || (rate > 0) != (ticker != nil) else { return }
        tickRate = rate
        ticker?.invalidate()
        ticker = nil
        guard rate > 0 else { return }
        lastTick = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1 / rate, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0.2 / rate
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func tick() {
        let now = CACurrentMediaTime()
        travelled += min(now - lastTick, 1)
        lastTick = now
        place()
    }

    /// Puts both colour layers where `travelled` says they are.
    private func place() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let lap = 2 * Double.pi * travelled / Self.circlePeriod
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        circling.position = CGPoint(x: bounds.midX + bounds.width * 0.11 * cos(lap),
                                    y: bounds.midY + bounds.height * 0.11 * sin(lap))
        turning.setAffineTransform(CGAffineTransform(rotationAngle: 2 * Double.pi * travelled / Self.turnPeriod))
        CATransaction.commit()
    }
}

// MARK: - Cover wall

/// Shown when nothing is playing: rows of album covers from the user's playlist, tilted slightly and
/// drifting sideways in alternating directions, dimmed so the system clock stays the focus.
/// The drift is plain Core Animation — the render server moves the rows on its own, with no
/// per-frame work in the saver — capped at 20 fps.
final class CoverWallView: NSView {
    private static let rows = 5
    private static let gap: CGFloat = 10
    private static let tilt: CGFloat = -0.12          // radians, ~7°
    private static let speed: CGFloat = 9             // points per second at full-screen size
    /// A random pick from the playlist's covers each time the wall loads.
    private nonisolated static let maxCovers = 96

    private struct RowSpec {
        let layer: CALayer
        let startX: CGFloat
        let loopWidth: CGFloat
        let leftward: Bool
        let duration: CFTimeInterval
        let timeOffset: CFTimeInterval
    }

    private let container = CALayer()
    /// An even dimming of the whole wall…
    private let shade = CALayer()
    /// …under the same vignette and grain the song backdrop has (see `CoverBackdrop.shading`),
    /// so both of the saver's faces are lit alike.
    private let shading = CALayer()
    private var shadingSize: CGSize = .zero
    private var covers: [CGImage] = []
    private var rowSpecs: [RowSpec] = []
    private var lastFolder: URL?
    private var folderStamp: Date?
    private var folderWasEmpty = false
    private var isLoadingCovers = false
    private var loadGeneration = 0
    private var isRunning = false
    private var motionEnabled = true
    private var builtSize: CGSize = .zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        layer?.addSublayer(container)
        shade.backgroundColor = NSColor(white: 0, alpha: 0.42).cgColor
        shading.contentsGravity = .resize
        // The real screen-saver host never calls layout() on this view, which left these
        // overlays sized to zero (an undimmed wall); autoresizing keeps them full-screen.
        for overlay in [shade, shading] {
            overlay.frame = bounds
            overlay.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            layer?.addSublayer(overlay)
        }
        alphaValue = 0
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func setRunning(_ running: Bool) {
        guard running != isRunning else { return }
        isRunning = running
        if running {
            if bounds.size == builtSize, !rowSpecs.isEmpty {
                if motionEnabled { startDrift() }
            } else {
                rebuild()
            }
        } else {
            stopDrift()
            // Cancel any in-flight decode/rebuild and drop tile bitmaps while hidden, keeping
            // `folderStamp` intact so waking with unchanged strips resumes without re-decoding.
            loadGeneration += 1
            isLoadingCovers = false
            covers = []
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.8
            animator().alphaValue = running ? 1 : 0
        }
    }

    /// Releases all baked row strips and shading bitmaps when the saver view detaches from its
    /// window (`legacyScreenSaver` retains old instances, so holding these leaks ~80 MB/display).
    func tearDown() {
        isRunning = false
        stopDrift()
        loadGeneration += 1
        isLoadingCovers = false
        covers = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.sublayers?.forEach { $0.removeFromSuperlayer() }
        rowSpecs = []
        shading.contents = nil
        shadingSize = .zero
        builtSize = .zero
        CATransaction.commit()
        alphaValue = 0
    }

    func setMotionEnabled(_ enabled: Bool) {
        guard enabled != motionEnabled else { return }
        motionEnabled = enabled
        guard isRunning else { return }
        if enabled {
            if bounds.size == builtSize, !rowSpecs.isEmpty {
                startDrift()
            } else {
                rebuild()
            }
        } else {
            stopDrift()
        }
    }

    /// Reloads the covers off the main thread when the history folder has changed.
    func reloadCovers(from folder: URL, force: Bool = false) {
        lastFolder = folder
        let stamp = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if stamp != folderStamp { folderWasEmpty = false }
        guard force || stamp != folderStamp || (covers.isEmpty && rowSpecs.isEmpty && !folderWasEmpty && !isLoadingCovers) else { return }
        folderStamp = stamp
        isLoadingCovers = true
        loadGeneration += 1
        let gen = loadGeneration
        Task {
            let decoded: [CGImage] = await Task.detached(priority: .utility) {
                let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 256,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                ]
                return files.filter { $0.pathExtension == "jpg" }.shuffled().prefix(Self.maxCovers).compactMap { url in
                    CGImageSourceCreateWithURL(url as CFURL, nil)
                        .flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
                }
            }.value
            guard gen == self.loadGeneration else { return }
            self.isLoadingCovers = false
            self.folderWasEmpty = decoded.isEmpty
            guard self.isRunning else { return }
            self.covers = decoded
            self.rebuild()
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shade.frame = bounds
        shading.frame = bounds
        CATransaction.commit()
        if isRunning, bounds.size != builtSize { rebuild() }
    }

    private func startDrift() {
        for spec in rowSpecs {
            let drift = CABasicAnimation(keyPath: "position.x")
            drift.fromValue = spec.leftward ? spec.startX : spec.startX - spec.loopWidth
            drift.toValue = spec.leftward ? spec.startX - spec.loopWidth : spec.startX
            drift.duration = spec.duration
            drift.repeatCount = .infinity
            drift.timeOffset = spec.timeOffset
            drift.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 24, preferred: 20)
            spec.layer.add(drift, forKey: "drift")
        }
    }

    private func stopDrift() {
        container.sublayers?.forEach { $0.removeAllAnimations() }
    }

    private func rebuild() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        if covers.isEmpty {
            if folderWasEmpty {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                container.sublayers?.forEach { $0.removeFromSuperlayer() }
                rowSpecs = []
                CATransaction.commit()
            } else if !isLoadingCovers, let folder = lastFolder {
                reloadCovers(from: folder, force: true)
            }
            return
        }
        builtSize = bounds.size
        let targetBounds = bounds
        let coversSnapshot = covers
        let needsShading = CGSize(width: targetBounds.width.rounded(.up), height: targetBounds.height.rounded(.up)) != shadingSize
        let shadingExtent = CGSize(width: targetBounds.width.rounded(.up), height: targetBounds.height.rounded(.up))

        // The tilted wall is drawn larger than the screen so its corners never show.
        let span = hypot(targetBounds.width, targetBounds.height) * 1.05
        let unit = targetBounds.height / 1117                 // sizes follow the screen (and the small preview)
        let gap = Self.gap * unit
        let rowCount = Int(ceil(span / (targetBounds.height / CGFloat(Self.rows))))
        let tile = (span - gap * CGFloat(rowCount - 1)) / CGFloat(rowCount)
        let step = tile + gap
        let perLoop = Int(ceil(span / step)) + 1              // tiles in one seamless loop segment
        let loopWidth = CGFloat(perLoop) * step

        loadGeneration += 1
        let gen = loadGeneration
        Task { [weak self] in
            let rendered: (shading: CGImage?, strips: [CGImage?]) = await Task.detached(priority: .utility) {
                let shadeImg = needsShading
                    ? CoverBackdrop.context.createCGImage(
                        CoverBackdrop.shading(size: shadingExtent),
                        from: CGRect(origin: .zero, size: shadingExtent))
                    : nil
                var strips: [CGImage?] = []
                strips.reserveCapacity(rowCount)
                for row in 0..<rowCount {
                    strips.append(CoverWallView.renderRowStrip(
                        row: row, perLoop: perLoop, tile: tile, gap: gap, covers: coversSnapshot))
                }
                return (shadeImg, strips)
            }.value
            guard let self, gen == self.loadGeneration, self.isRunning, self.bounds.size == targetBounds.size else { return }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.container.sublayers?.forEach { $0.removeFromSuperlayer() }
            self.rowSpecs = []
            self.shade.frame = targetBounds
            self.shading.frame = targetBounds
            if let shadeImg = rendered.shading {
                self.shadingSize = shadingExtent
                self.shading.contents = shadeImg
            }
            self.container.bounds = CGRect(x: 0, y: 0, width: span, height: span)
            self.container.position = CGPoint(x: targetBounds.midX, y: targetBounds.midY)
            self.container.transform = CATransform3DMakeRotation(Self.tilt, 0, 0, 1)

            for row in 0..<rowCount {
                let rowLayer = CALayer()
                rowLayer.anchorPoint = .zero
                rowLayer.bounds = CGRect(x: 0, y: 0, width: loopWidth * 2, height: tile)
                let startX = -CGFloat(row % 3) * step / 3   // stagger the rows
                rowLayer.position = CGPoint(x: startX, y: CGFloat(row) * step)
                if let strip = rendered.strips[row] {
                    for half in 0..<2 {
                        let segment = CALayer()
                        segment.contents = strip
                        segment.contentsGravity = .resize
                        segment.frame = CGRect(x: CGFloat(half) * loopWidth, y: 0, width: loopWidth, height: tile)
                        rowLayer.addSublayer(segment)
                    }
                }
                self.container.addSublayer(rowLayer)

                let duration = CFTimeInterval(loopWidth / max(Self.speed * unit, 0.1))
                self.rowSpecs.append(RowSpec(
                    layer: rowLayer, startX: startX, loopWidth: loopWidth,
                    leftward: row % 2 == 0, duration: duration,
                    timeOffset: duration * Double(row) / Double(rowCount)
                ))
            }
            CATransaction.commit()
            if self.motionEnabled { self.startDrift() }
        }
    }

    /// Pre-renders one seamless row segment (width `perLoop * (tile + gap)`, height `tile`) with
    /// rounded corners baked in, eliminating per-frame masking of ~140 sublayers on the GPU.
    private nonisolated static func renderRowStrip(row: Int, perLoop: Int, tile: CGFloat, gap: CGFloat,
                                                   covers: [CGImage]) -> CGImage? {
        let step = tile + gap
        let width = max(Int((CGFloat(perLoop) * step).rounded(.up)), 1)
        let height = max(Int(tile.rounded(.up)), 1)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.interpolationQuality = .medium
        let radius = tile * 0.04
        for i in 0..<perLoop {
            let img = covers[(row * perLoop + i) % covers.count]
            let rect = CGRect(x: CGFloat(i) * step, y: 0, width: tile, height: tile)
            ctx.saveGState()
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.clip()
            let iw = CGFloat(img.width), ih = CGFloat(img.height)
            let s = max(tile / max(iw, 1), tile / max(ih, 1))
            let dw = iw * s, dh = ih * s
            ctx.draw(img, in: CGRect(x: rect.midX - dw / 2, y: rect.midY - dh / 2, width: dw, height: dh))
            ctx.restoreGState()
        }
        return ctx.makeImage()
    }
}


/// A soft gold light coming in from every edge of the screen, shown while a highlighted
/// song is up. It's the glow ("shadow") of a ring just outside the screen, drawn once
/// and rasterised, so it costs nothing while it stays on screen — no animation, for battery.
final class GoldHaloView: NSView {
    private let ring = CAShapeLayer()
    private let rim = CAShapeLayer()
    private var isOn = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        // The wide glow in a deeper amber than `CoverGlow.gold` (that one alone read a bit
        // khaki over dark covers), with the pale rim below for the shine.
        ring.fillColor = NSColor.black.cgColor
        ring.shadowColor = NSColor(srgbRed: 0.95, green: 0.65, blue: 0.22, alpha: 1).cgColor
        ring.shadowOpacity = 0.85
        ring.shadowOffset = .zero
        ring.fillRule = .evenOdd
        ring.shouldRasterize = true
        layer?.addSublayer(ring)
        // A second, tighter and paler glow right at the edge: the light reads as polished
        // metal catching it instead of a flat haze. Also static and rasterised.
        rim.fillColor = NSColor.black.cgColor
        rim.shadowColor = NSColor(srgbRed: 1.0, green: 0.88, blue: 0.6, alpha: 1).cgColor
        rim.shadowOpacity = 0.55
        rim.shadowOffset = .zero
        rim.fillRule = .evenOdd
        rim.shouldRasterize = true
        layer?.addSublayer(rim)
        alphaValue = 0
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        shape()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        shape()
    }

    /// The ring sits just outside the screen; only its glow reaches in.
    private func shape() {
        guard isOn, bounds.width > 0, bounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let reach = max(bounds.width, bounds.height) * 0.045       // how far the light comes in
        let outer = CGPath(rect: bounds.insetBy(dx: -reach * 3, dy: -reach * 3), transform: nil)
        let path = CGMutablePath()
        path.addPath(outer)
        path.addPath(CGPath(rect: bounds, transform: nil))
        ring.frame = bounds
        ring.path = path
        ring.shadowRadius = reach
        ring.rasterizationScale = 1
        rim.frame = bounds
        rim.path = path
        rim.shadowRadius = reach * 0.18
        rim.rasterizationScale = 1
        CATransaction.commit()
    }

    /// Red instead of gold for Mar Mejía's songs (the halo is re-rasterised once on a change).
    private var isRed = false
    func setRed(_ red: Bool) {
        guard red != isRed else { return }
        isRed = red
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.shadowColor = red ? NSColor(srgbRed: 0.90, green: 0.18, blue: 0.26, alpha: 1).cgColor
                               : NSColor(srgbRed: 0.95, green: 0.65, blue: 0.22, alpha: 1).cgColor
        rim.shadowColor = red ? NSColor(srgbRed: 1.0, green: 0.62, blue: 0.62, alpha: 1).cgColor
                              : NSColor(srgbRed: 1.0, green: 0.88, blue: 0.6, alpha: 1).cgColor
        CATransaction.commit()
    }

    func setVisible(_ visible: Bool) {
        guard visible != isOn else { return }
        isOn = visible
        if visible {
            isHidden = false
            shape()
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 1.2
            animator().alphaValue = visible ? 1 : 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isOn else { return }
                self.isHidden = true
                self.ring.path = nil
                self.rim.path = nil
            }
        })
    }

    /// Releases the rasterised GPU surfaces when the saver view detaches from its window.
    func tearDown() {
        isOn = false
        alphaValue = 0
        isHidden = true
        ring.path = nil
        rim.path = nil
    }
}
