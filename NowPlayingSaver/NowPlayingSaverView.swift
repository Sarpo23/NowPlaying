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
        let host = NSHostingView(rootView: SaverRootView(model: model, state: state))
        host.frame = bounds
        host.autoresizingMask = [.width, .height]
        addSubview(host)
        reload()

        // The host often never calls stopAnimation() and keeps old instances alive, so also
        // stop on the system's own "saver is going away" notice.
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screensaver.willstop"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.model.isShown = false
                self?.wall.setRunning(false)
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func startAnimation() {
        super.startAnimation()
        model.isShown = true
        reload()
    }

    override func stopAnimation() {
        super.stopAnimation()
        model.isShown = false
        wall.setRunning(false)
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
        withAnimation(.easeInOut(duration: 0.5)) {
            state.hasTrack   = hasTrack
            model.title      = json["title"] as? String ?? ""
            model.artist     = json["artist"] as? String ?? ""
            model.isPlaying  = json["isPlaying"] as? Bool ?? false
        }
        model.source       = (json["source"] as? String).flatMap(Source.init(rawValue:)) ?? .music
        model.isFavorite   = json["favorite"] as? Bool
        model.outputSymbol = json["output"] as? String ?? "laptopcomputer"
        model.position     = json["position"] as? Double ?? 0
        model.duration     = json["duration"] as? Double ?? 0
        model.positionDate = (json["sampledAt"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
        // Once the Mac is locked the app's lock-screen panel draws the player at this exact
        // spot, on top of the saver — drawing it here too showed a second, stale copy behind
        // it. So the saver keeps only the backdrop then (the settings thumbnail always shows it).
        // The panel lives on the built-in display only, so other displays keep their card.
        state.showsCard = isThumbnail || !(json["locked"] as? Bool ?? false) || !state.isPrimaryScreen

        if let name = json["cover"] as? String, name != coverName {
            let url = Self.folder.appendingPathComponent(name)
            guard let image = NSImage(contentsOf: url) else { return }
            coverName = name
            let backdrop = Self.backdrop(cover: url, screen: state.screen)
            withAnimation(.easeInOut(duration: 0.8)) {
                model.artwork = image
                state.backdrop = backdrop
            }
        }
    }

    /// The same full-screen cover the lock screen gets as its wallpaper, rendered once per
    /// cover at this display's pixel size.
    private static func backdrop(cover: URL, screen: NSScreen?) -> NSImage? {
        let screen = screen ?? NSScreen.screens.first
        let scale = screen?.backingScaleFactor ?? 2
        let points = screen?.frame.size ?? CGSize(width: 1728, height: 1117)
        let size = CGSize(width: points.width * scale, height: points.height * scale)
        guard let image = CoverBackdrop.image(cover: cover, size: size),
              let cg = CIContext().createCGImage(image, from: CGRect(origin: .zero, size: size)) else { return nil }
        return NSImage(cgImage: cg, size: points)
    }
}

@MainActor @Observable
final class SaverState {
    var hasTrack = false
    var backdrop: NSImage?
    var showsCard = false
    /// The display this saver instance covers; nil until it's on screen.
    var screen: NSScreen?

    var isPrimaryScreen: Bool { screen == nil || screen == NSScreen.screens.first }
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
            ZStack {
                // Clear without a track, so the cover wall underneath shows through.
                if state.hasTrack { Color.black.transition(.opacity) }
                if state.hasTrack {
                    if let backdrop = state.backdrop {
                        Image(nsImage: backdrop)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                            .transition(.opacity)
                    }
                    if state.showsCard {
                        LockScreenPlayerView(model: model, showsControls: false) { _ in }
                            .scaleEffect(scale)
                            // Same spot as the lock-screen panel (see LockScreenPlayer.positionPanel).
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
    private let shade = CAGradientLayer()
    /// Extra darkness behind the player card, so it reads clearly against busy covers.
    private let spot = CAGradientLayer()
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
        // Darker at the top for the clock, lighter through the middle, dark again at the foot.
        shade.colors = [NSColor(white: 0, alpha: 0.75).cgColor, NSColor(white: 0, alpha: 0.45).cgColor,
                        NSColor(white: 0, alpha: 0.5).cgColor, NSColor(white: 0, alpha: 0.75).cgColor]
        shade.locations = [0, 0.35, 0.7, 1]
        shade.startPoint = CGPoint(x: 0.5, y: 1)
        shade.endPoint = CGPoint(x: 0.5, y: 0)
        spot.type = .radial
        spot.colors = [NSColor(white: 0, alpha: 0.55).cgColor, NSColor(white: 0, alpha: 0).cgColor]
        // Centred where the lock screen draws the card; the end point sets the ellipse's radii.
        let cardY = LockScreenPlayerView.centerFromBottom
        spot.startPoint = CGPoint(x: 0.5, y: cardY)
        spot.endPoint = CGPoint(x: 0.5 + 0.32, y: cardY + 0.5)
        // The real screen-saver host never calls layout() on this view, which left these
        // overlays sized to zero (an undimmed wall); autoresizing keeps them full-screen.
        for overlay in [shade, spot] {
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
        spot.frame = bounds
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
        spot.frame = bounds
        defer { CATransaction.commit() }
        guard !covers.isEmpty, bounds.width > 0 else { return }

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
        let scale = window?.backingScaleFactor ?? 2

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
