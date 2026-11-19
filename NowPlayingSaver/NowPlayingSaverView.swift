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

    private var cardHost: NSView?
    private nonisolated(unsafe) var stopObserver: NSObjectProtocol?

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
        let host = NSHostingView(rootView: SaverRootView(model: model, state: state))
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
        cardHost = host
        reload()

        // The host often never calls stopAnimation() and keeps old instances alive, so also
        // stop on the system's own "saver is going away" notice.
        stopObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screensaver.willstop"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.model.isShown = false
                self?.wall.setRunning(false)
                self?.backdrop.setRunning(false)
            }
        }
    }

    deinit {
        if let stopObserver {
            DistributedNotificationCenter.default().removeObserver(stopObserver)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func startAnimation() {
        super.startAnimation()
        model.isShown = true
        reload()
        startBreathing()
    }

    /// The card swells by a hair and settles again, very slowly, so the screen never looks
    /// frozen. One Core Animation transform on the card's layer — nothing is redrawn for it.
    private func startBreathing() {
        guard motionEnabled, let host = cardHost, let layer = host.layer, bounds.width > 0 else { return }
        breathingSize = bounds.size
        // Grow around the card's centre, not the screen's.
        let fromBottom = LockScreenPlayerView.centerFromBottom
        let center = CGPoint(x: bounds.midX, y: bounds.height * (host.isFlipped ? 1 - fromBottom : fromBottom))
        var swollen = CATransform3DMakeTranslation(center.x, center.y, 0)
        swollen = CATransform3DScale(swollen, 1.012, 1.012, 1)
        swollen = CATransform3DTranslate(swollen, -center.x, -center.y, 0)
        let breath = CABasicAnimation(keyPath: "transform")
        breath.fromValue = CATransform3DIdentity
        breath.toValue = swollen
        breath.duration = 7
        breath.autoreverses = true
        breath.repeatCount = .infinity
        breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        breath.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 24)
        layer.add(breath, forKey: "breath")
    }

    override func stopAnimation() {
        super.stopAnimation()
        model.isShown = false
        wall.setRunning(false)
        backdrop.setRunning(false)
        cardHost?.layer?.removeAnimation(forKey: "breath")
    }

    override func animateOneFrame() {
        reload()
    }

    /// The host makes one saver per display; size the card and backdrop for this one.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let screen = window?.screen, screen != state.screen else { return }
        state.screen = screen
        stateStamp = nil
        coverName = nil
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
    private var breathingSize: CGSize = .zero
    private var motionEnabled = true
    private var coverName: String?

    private func reload() {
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
        wall.setRunning(!hasTrack)
        // Off in Settings: the backdrop holds still and the card doesn't breathe.
        let motion = json["motion"] as? Bool ?? true
        backdrop.setMotionEnabled(motion)
        if motion != motionEnabled {
            motionEnabled = motion
            if motion { startBreathing() } else { cardHost?.layer?.removeAnimation(forKey: "breath") }
        }
        backdrop.setRunning(hasTrack)
        backdrop.setPlaying(json["isPlaying"] as? Bool ?? false)
        withAnimation(.easeInOut(duration: 0.5)) {
            state.hasTrack   = hasTrack
            model.title      = json["title"] as? String ?? ""
            model.artist     = json["artist"] as? String ?? ""
            model.album      = json["album"] as? String ?? ""
            model.isPlaying  = json["isPlaying"] as? Bool ?? false
        }
        model.source       = (json["source"] as? String).flatMap(Source.init(rawValue:)) ?? .music
        model.isFavorite   = json["favorite"] as? Bool
        model.outputSymbol = json["output"] as? String ?? "laptopcomputer"
        model.position     = json["position"] as? Double ?? 0
        model.duration     = json["duration"] as? Double ?? 0
        model.positionDate = (json["sampledAt"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
        // The display may have changed size since the breathing was centred.
        if breathingSize != bounds.size, cardHost?.layer?.animation(forKey: "breath") != nil {
            breathingSize = bounds.size
            startBreathing()
        }
        // Once the Mac is locked the app's lock-screen panel draws the player at this exact
        // spot, on top of the saver — drawing it here too showed a second, stale copy behind
        // it. So the saver keeps only the backdrop then (the settings thumbnail always shows it).
        state.showsCard = isThumbnail || !(json["locked"] as? Bool ?? false)

        if let name = json["cover"] as? String, name != coverName {
            let url = Self.folder.appendingPathComponent(name)
            guard let image = NSImage(contentsOf: url) else { return }
            coverName = name
            backdrop.setCover(url, screen: state.screen)
            withAnimation(.easeInOut(duration: 0.8)) { model.setArtwork(image) }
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
            let scale = geo.size.height / screenHeight
            // Only the card: the backdrop (or, without a track, the cover wall) is drawn by the
            // views underneath.
            ZStack {
                if state.hasTrack {
                    if state.showsCard {
                        LockScreenPlayerView(model: model, showsControls: false) { _ in }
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
    private var isRunning = false
    private var isPlaying = true
    private var motionEnabled = true
    private var arrangedSize: CGSize = .zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        for field in [circling, mirrored] { field.contentsGravity = .resizeAspectFill }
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

    /// Shows `cover`'s colours, melting over from the previous song's.
    func setCover(_ cover: URL, screen: NSScreen?) {
        let screen = screen ?? window?.screen ?? NSScreen.screens.first
        let scale = screen?.backingScaleFactor ?? 2
        let points = screen?.frame.size ?? CGSize(width: 1728, height: 1117)
        let size = CGSize(width: points.width * scale, height: points.height * scale)
        guard let field = CoverBackdrop.field(cover: cover, size: size),
              let colours = CoverBackdrop.context.createCGImage(field, from: field.extent) else { return }
        if size != shadingSize {
            shadingSize = size
            shading.contents = CoverBackdrop.context.createCGImage(
                CoverBackdrop.shading(size: size), from: CGRect(origin: .zero, size: size))
        }
        for field in [circling, mirrored] {
            if field.contents != nil, isRunning {
                let melt = CATransition()
                melt.type = .fade
                melt.duration = 1.6
                melt.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                // Like every other animation here: never at the display's full rate.
                melt.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
                field.add(melt, forKey: "melt")
            }
            field.contents = colours
        }
    }

    func setRunning(_ running: Bool) {
        guard running != isRunning else { return }
        isRunning = running
        if running { arrange() }
        updateTicking()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.8
            animator().alphaValue = running ? 1 : 0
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
        guard bounds.width > 0 else { return }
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

    /// How often the colours move, per second. The field is so soft that this looks as smooth
    /// as the display's own pace, and it keeps the redraws (the whole screen, plus the glass
    /// of the clock and the player bar over it) few. Measured on a MacBook Pro with a second
    /// display, 2026-11: WindowServer sits at ~54 % of a core for as long as any screen saver
    /// is up — the same with this saver drawing nothing but black — and the motion made no
    /// difference that could be told from the noise at 0, 3, 6 or 12 moves a second.
    private static let movesPerSecond: Double = 10

    private static let circlePeriod: Double = 45     // seconds per lap
    private static let turnPeriod: Double = 130       // seconds per turn

    private var ticker: Timer?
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
        guard bounds.width > 0 else { return }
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
/// per-frame work in the saver — capped at 30 fps.
final class CoverWallView: NSView {
    private static let rows = 5
    private static let gap: CGFloat = 10
    private static let tilt: CGFloat = -0.12          // radians, ~7°
    private static let speed: CGFloat = 9             // points per second at full-screen size
    /// A random pick from the playlist's covers each time the wall loads.
    private static let maxCovers = 96

    private let container = CALayer()
    /// An even dimming of the whole wall…
    private let shade = CALayer()
    /// …under the same vignette and grain the song backdrop has (see `CoverBackdrop.shading`),
    /// so both of the saver's faces are lit alike.
    private let shading = CALayer()
    private var shadingSize: CGSize = .zero
    private var covers: [CGImage] = []
    private var folderStamp: Date?
    private var isRunning = false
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
        if running { rebuild() } else { stopDrift() }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.8
            animator().alphaValue = running ? 1 : 0
        }
    }

    /// Reloads the covers when the history folder has changed since the last look.
    func reloadCovers(from folder: URL) {
        let stamp = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        guard stamp != folderStamp || covers.isEmpty else { return }
        folderStamp = stamp
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 384,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        covers = files.filter { $0.pathExtension == "jpg" }.shuffled().prefix(Self.maxCovers).compactMap { url in
            CGImageSourceCreateWithURL(url as CFURL, nil)
                .flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
        }
        if isRunning { rebuild() }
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

    private func stopDrift() {
        container.sublayers?.forEach { $0.removeAllAnimations() }
    }

    private func rebuild() {
        builtSize = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.sublayers?.forEach { $0.removeFromSuperlayer() }
        shade.frame = bounds
        shading.frame = bounds
        defer { CATransaction.commit() }
        guard !covers.isEmpty, bounds.width > 0 else { return }

        let scale = window?.backingScaleFactor ?? 2
        let pixels = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if pixels != shadingSize {
            shadingSize = pixels
            shading.contents = CoverBackdrop.context.createCGImage(
                CoverBackdrop.shading(size: pixels), from: CGRect(origin: .zero, size: pixels))
        }

        // The tilted wall is drawn larger than the screen so its corners never show.
        let span = hypot(bounds.width, bounds.height) * 1.05
        container.bounds = CGRect(x: 0, y: 0, width: span, height: span)
        container.position = CGPoint(x: bounds.midX, y: bounds.midY)
        container.transform = CATransform3DMakeRotation(Self.tilt, 0, 0, 1)

        let unit = bounds.height / 1117                 // sizes follow the screen (and the small preview)
        let gap = Self.gap * unit
        let rowCount = Int(ceil(span / (bounds.height / CGFloat(Self.rows))))
        let tile = (span - gap * CGFloat(rowCount - 1)) / CGFloat(rowCount)
        let step = tile + gap
        let perLoop = Int(ceil(span / step)) + 1        // tiles in one seamless loop segment
        let loopWidth = CGFloat(perLoop) * step

        for row in 0..<rowCount {
            let rowLayer = CALayer()
            rowLayer.anchorPoint = .zero
            rowLayer.bounds = CGRect(x: 0, y: 0, width: loopWidth * 2, height: tile)
            let startX = -CGFloat(row % 3) * step / 3   // stagger the rows
            rowLayer.position = CGPoint(x: startX, y: CGFloat(row) * step)
            for i in 0..<(perLoop * 2) {
                let cover = CALayer()
                // Each row gets its own run of covers, so neighbouring rows never repeat one
                // (with 96 covers there are enough for every row on screen).
                cover.contents = covers[(row * perLoop + i % perLoop) % covers.count]
                cover.contentsGravity = .resizeAspectFill
                cover.contentsScale = scale
                cover.frame = CGRect(x: CGFloat(i) * step, y: 0, width: tile, height: tile)
                cover.cornerRadius = tile * 0.04
                cover.cornerCurve = .continuous
                cover.masksToBounds = true
                rowLayer.addSublayer(cover)
            }
            container.addSublayer(rowLayer)

            // Alternate directions; the second half repeats the first, so the loop is seamless.
            let leftward = row % 2 == 0
            let drift = CABasicAnimation(keyPath: "position.x")
            drift.fromValue = leftward ? startX : startX - loopWidth
            drift.toValue = leftward ? startX - loopWidth : startX
            drift.duration = CFTimeInterval(loopWidth / (Self.speed * unit))
            drift.repeatCount = .infinity
            drift.timeOffset = drift.duration * Double(row) / Double(rowCount)
            drift.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
            rowLayer.add(drift, forKey: "drift")
        }
    }
}
