import AppKit
import CoreImage
import SwiftUI

// The player card shared by the lock screen (LockScreenPlayer.swift) and the screen saver
// (NowPlayingSaver/), which compiles this file too — so both always look the same.

enum Source: String {
    case music   = "Music"
    case spotify = "Spotify"
}

// MARK: - Model

@MainActor @Observable
final class LockScreenModel {
    var title = ""
    var artist = ""
    var isPlaying = false
    var source: Source = .music
    var album = ""
    /// Set through `setArtwork`, which keeps the glow in step.
    private(set) var artwork: NSImage?
    /// The cover's colours blurred outwards, drawn behind it (see `CoverGlow`).
    private(set) var glow: NSImage?
    /// nil until known, and for Spotify, which doesn't expose favourites.
    var isFavorite: Bool?
    /// SF Symbol for where the sound is going (AirPods, the Mac's speakers, AirPlay…).
    var outputSymbol = "laptopcomputer"

    /// Playback position as of `positionDate`; the view extrapolates from there while playing,
    /// so the progress bar moves without asking the player every second.
    var position: Double = 0
    var duration: Double = 0
    var positionDate = Date()

    /// Drives the fade/scale in when the screen locks.
    var isShown = false
    /// Hides the buttons row while the screen saver runs: any input ends the saver, so
    /// buttons there could never be pressed.
    var hidesControls = false

    func setArtwork(_ image: NSImage) {
        artwork = image
        glow = CoverGlow.image(for: image, side: LockScreenPlayerView.artworkSize)
    }

    func elapsed(at date: Date) -> Double {
        guard isPlaying else { return position }
        return min(position + date.timeIntervalSince(positionDate), duration)
    }
}

// MARK: - Backdrop

/// The full-screen backdrop behind the player: the cover dissolved into a soft field of its own
/// colours (like Music's full-screen player), so the sharp cover on the card is the one thing
/// in focus. On top of the colours sits a fixed shading — a vignette that deepens towards the
/// edges and the top, keeping the system clock and the card readable on bright covers, and a
/// fine grain that keeps the smooth gradients from banding.
///
/// The lock screen gets both baked into one picture (`image`); the screen saver draws them as
/// separate layers (`field` under `shading`) so the colours can drift under the shading.
enum CoverBackdrop {
    /// Colour management is off on purpose: the shading is then blended in display space, the
    /// way Core Animation blends the saver's layers, so both come out the same.
    nonisolated static let context = CIContext(options: [.workingColorSpace: NSNull()])

    /// The colour field is rendered at this fraction of the screen and scaled up: it has no
    /// detail to lose, and it's a fraction of the work and the memory.
    nonisolated static let fieldScale: CGFloat = 0.25

    /// The cover's colours filling a screen of `size`, at `fieldScale` of that size.
    nonisolated static func field(cover: URL, size: CGSize) -> CIImage? {
        guard let source = CIImage(contentsOf: cover, options: [.applyOrientationProperty: true])
        else { return nil }
        let small = CGSize(width: size.width * fieldScale, height: size.height * fieldScale)
        let scale = max(small.width / source.extent.width, small.height / source.extent.height)
        let blurred = source
            .applyingFilter("CILanczosScaleTransform",
                            parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
            .clampedToExtent()
            .applyingGaussianBlur(sigma: max(small.width, small.height) * 0.035)
            .applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: 1.2, kCIInputBrightnessKey: -0.04, kCIInputContrastKey: 1.05,
            ])
        let full = source.extent.applying(CGAffineTransform(scaleX: scale, y: scale))
        let crop = CGRect(x: full.midX - small.width / 2, y: full.midY - small.height / 2,
                          width: small.width, height: small.height)
        let field = blurred.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        // Light covers are dimmed just enough for the white text and the system clock to
        // stay readable; dark and mid-toned ones are left as bright as they are.
        let dim = min(1, max(dimFloor, readableBrightness / max(brightness(of: field), 0.01)))
        guard dim < 1 else { return field }
        return field.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: dim, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: dim, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: dim, w: 0),
        ])
    }

    /// The brightest a field's average may be (0…1, display values) before it gets dimmed…
    private nonisolated static let readableBrightness: CGFloat = 0.46
    /// …and the most it is ever dimmed by, so even a white cover keeps some glow.
    private nonisolated static let dimFloor: CGFloat = 0.68

    /// Average brightness of `image`, 0…1.
    private nonisolated static func brightness(of image: CIImage) -> CGFloat {
        let average = image.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: image.extent)])
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(average, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: nil)
        return (0.299 * CGFloat(pixel[0]) + 0.587 * CGFloat(pixel[1]) + 0.114 * CGFloat(pixel[2])) / 255
    }

    /// What lies over the colours, transparent elsewhere: vignette, top shade and grain.
    nonisolated static func shading(size: CGSize) -> CIImage {
        let bounds = CGRect(origin: .zero, size: size)
        var image = CIImage.empty()
        // Darker towards the edges, centred on the card.
        if let vignette = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: size.width / 2, y: size.height * LockScreenPlayerView.centerFromBottom),
            "inputRadius0": min(size.width, size.height) * 0.2,
            "inputRadius1": hypot(size.width, size.height) * 0.55,
            "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 0.05),
            "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0.48),
        ])?.outputImage {
            image = vignette.cropped(to: bounds)
        }
        // A little more at the top for the clock.
        if let shade = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: size.height),
            "inputPoint1": CIVector(x: 0, y: size.height * 0.6),
            "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 0.2),
            "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
        ])?.outputImage {
            image = shade.cropped(to: bounds).composited(over: image)
        }
        // Grain: grey noise, one speck per pixel, barely there.
        if let noise = CIFilter(name: "CIRandomGenerator")?.outputImage {
            let luminance = CIVector(x: 1, y: 0, z: 0, w: 0)
            // (The generator's alpha is noise too; fix it first, or un-premultiplying by it makes sparks.)
            let grain = noise.settingAlphaOne(in: bounds).cropped(to: bounds).applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": luminance, "inputGVector": luminance, "inputBVector": luminance,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: grainOpacity),
            ])
            image = grain.composited(over: image)
        }
        return image.cropped(to: bounds)
    }

    private nonisolated static let grainOpacity: CGFloat = 0.055

    /// Colours and shading in one picture of `size`, for the lock screen's wallpaper.
    nonisolated static func image(cover: URL, size: CGSize) -> CIImage? {
        guard let field = field(cover: cover, size: size) else { return nil }
        let colours = field.transformed(by: CGAffineTransform(scaleX: 1 / fieldScale, y: 1 / fieldScale))
        return shading(size: size).composited(over: colours).cropped(to: CGRect(origin: .zero, size: size))
    }
}

// MARK: - Glow

/// The cover's own colours spilling out from behind it, as if it lit the backdrop. Rendered
/// once per cover into a picture: a live blur would be redone on every frame the waveform
/// bars animate.
enum CoverGlow {
    /// How far the glow reaches beyond the cover, in points.
    static let reach: CGFloat = 90

    /// A picture `side + 2 * reach` points square, with the glow of a `side`-point cover in
    /// its middle.
    static func image(for art: NSImage, side: CGFloat) -> NSImage? {
        guard let cg = art.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let px: CGFloat = 0.5                           // pixels per point: it's all blur
        let cover = CIImage(cgImage: cg).transformed(by: CGAffineTransform(
            scaleX: side * px / CGFloat(cg.width), y: side * px / CGFloat(cg.height)))
        let glow = cover
            .applyingGaussianBlur(sigma: reach * px / 3)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.35])
        let rect = cover.extent.insetBy(dx: -reach * px, dy: -reach * px)
        guard let out = CoverBackdrop.context.createCGImage(glow, from: rect) else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: side + reach * 2, height: side + reach * 2))
    }
}

// MARK: - View

enum LockScreenCommand { case playPause, next, previous, favorite }

/// The cover on its own, large, with a compact glass control bar underneath — the layout of
/// iOS's lock-screen player, sized for a Mac display.
struct LockScreenPlayerView: View {
    static let artworkSize: CGFloat = 440
    private static var barWidth: CGFloat { artworkSize }
    private static let spacing: CGFloat = 18
    private static let barHeight: CGFloat = 132
    /// Bar height without the buttons row (screen saver).
    private static let compactBarHeight: CGFloat = 90
    /// Room around the card for its shadow and the cover's glow.
    private static var shadowRoom: CGFloat { CoverGlow.reach }
    /// Where the player's centre sits, as a fraction of the screen height from the bottom: a
    /// little below the middle, clear of the system clock above and the user picture below.
    nonisolated static let centerFromBottom: CGFloat = 0.42
    static var windowSize: CGSize {
        CGSize(width: artworkSize + shadowRoom * 2,
               height: artworkSize + spacing + barHeight + shadowRoom * 2)
    }

    let model: LockScreenModel
    /// False on the screen saver: any input dismisses it, so buttons there would only be
    /// decoration. The bar then shows just the track and how far into it the music is.
    var showsControls = true
    let send: (LockScreenCommand) -> Void

    private var controlsVisible: Bool { showsControls && !model.hidesControls }

    var body: some View {
        VStack(spacing: Self.spacing) {
            artwork
            controlBar
        }
        // Keeps the cover at exactly the lock screen's spot when the bar is shorter.
        .padding(.bottom, controlsVisible ? 0 : Self.barHeight - Self.compactBarHeight)
        .environment(\.colorScheme, .dark)
        .opacity(model.isShown ? 1 : 0)
        .scaleEffect(model.isShown ? 1 : 0.94)
        .blur(radius: model.isShown ? 0 : 12)
        .frame(width: Self.windowSize.width, height: Self.windowSize.height)
    }

    private var artwork: some View {
        ZStack {
            if let art = model.artwork {
                TransitioningCover(image: art)
            } else {
                LinearGradient(colors: [Color(white: 0.32), Color(white: 0.16)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "music.note")
                    .font(.system(size: 72, weight: .regular))
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
        .frame(width: Self.artworkSize, height: Self.artworkSize)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
        }
        // A tight contact shadow plus a wide soft one, so the cover lifts off the backdrop…
        .shadow(color: .black.opacity(model.isPlaying ? 0.3 : 0.2), radius: 4, y: 2)
        .shadow(color: .black.opacity(model.isPlaying ? 0.3 : 0.25), radius: model.isPlaying ? 30 : 16,
                y: model.isPlaying ? 18 : 10)
        // …and its own colours glowing out from behind it, stronger while it plays.
        .background {
            if let glow = model.glow {
                DissolvingImage(image: glow)
                    .frame(width: Self.artworkSize + CoverGlow.reach * 2,
                           height: Self.artworkSize + CoverGlow.reach * 2)
                    .offset(y: 20)
                    .opacity(model.isPlaying ? 0.85 : 0.4)
                    .allowsHitTesting(false)
            }
        }
        // Like Music's own player: the cover sits back a little while paused.
        .scaleEffect(model.isPlaying ? 1 : 0.9)
        .animation(.spring(response: 0.5, dampingFraction: 0.72), value: model.isPlaying)
    }

    private var controlBar: some View {
        VStack(spacing: 7) {
            ZStack {
                VStack(spacing: 2) {
                    Text(model.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(model.artist)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.62))
                    if !model.album.isEmpty, model.album != model.title {
                        Text(model.album)
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(.white.opacity(0.4))
                            .padding(.top, 1)
                    }
                }
                .lineLimit(1)
                .padding(.horizontal, 26)
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.25), value: model.title)

                HStack {
                    Spacer()
                    WaveformBars(isAnimating: model.isPlaying && model.isShown)
                        .frame(width: WaveformBarsView.size.width, height: WaveformBarsView.size.height)
                        .opacity(model.isPlaying ? 0.8 : 0.35)
                        .animation(.easeInOut(duration: 0.3), value: model.isPlaying)
                }
            }

            ProgressRow(model: model)

            if controlsVisible {
                HStack(spacing: 0) {
                    if model.source == .music {
                        ControlButton(symbol: model.isFavorite == true ? "star.fill" : "star", size: 13) {
                            send(.favorite)
                        }
                    } else {
                        Color.clear.frame(width: 28, height: 28)
                    }
                    Spacer()
                    ControlButton(symbol: "backward.fill", size: 15) { send(.previous) }
                    Spacer()
                    ControlButton(symbol: model.isPlaying ? "pause.fill" : "play.fill", size: 21) { send(.playPause) }
                    Spacer()
                    ControlButton(symbol: "forward.fill", size: 15) { send(.next) }
                    Spacer()
                    Image(systemName: model.outputSymbol)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 28, height: 28)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 13)
        .padding(.bottom, controlsVisible ? 7 : 13)
        .frame(width: Self.barWidth, height: controlsVisible ? Self.barHeight : Self.compactBarHeight)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .shadow(color: .black.opacity(0.2), radius: 16, y: 8)
    }
}

// MARK: - Cover change

/// A cover that gives way to the next song's by melting into a blur, out of which the new one
/// sharpens — the way the backdrop behind it is made.
struct TransitioningCover: NSViewRepresentable {
    let image: NSImage

    func makeNSView(context: Context) -> CoverTransitionView { CoverTransitionView() }

    func updateNSView(_ view: CoverTransitionView, context: Context) {
        view.show(image)
    }
}

/// Plays the cover change in Core Animation — a second and a bit of the render server fading
/// a few layers, with no per-frame work here — as a pull of focus: the old cover goes softly,
/// then deeply out of focus, the new one comes back through the same two steps, and the whole
/// picture swells by a hair at the blurriest point, the way a lens breathes. Every step fades
/// in over the one before, which stays solid underneath, so the cover's square is always
/// covered by a solid picture — never two half-transparent ones with the backdrop showing
/// through both. The blurred pictures are made once, up front: a live blur would be redone
/// on every frame.
final class CoverTransitionView: NSView {
    /// How long the change takes; the glow behind the cover turns over in the same time.
    static let duration: CFTimeInterval = 1.35

    /// The steps between the two sharp covers: how blurred (as a fraction of the cover's
    /// side), and when each fades in (fractions of `duration`).
    private static let softness: [CGFloat] = [0.022, 0.085]
    private static let oldSteps: [(start: Double, end: Double)] = [(0.00, 0.20), (0.13, 0.40)]
    private static let newSteps: [(start: Double, end: Double)] = [(0.32, 0.62), (0.54, 0.80)]   // deep, then soft
    private static let sharpStep = (start: 0.72, end: 1.0)
    /// How much the picture swells at the blurriest point.
    private static let swell: CGFloat = 1.035

    private var shown: NSImage?
    /// Holds the pictures, and is what swells.
    private let stage = CALayer()
    private var current: CALayer?
    /// Layers on their way out, removed when the change is over.
    private var leaving: [CALayer] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(stage)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        guard stage.bounds.size != bounds.size else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stage.bounds = bounds
        stage.position = CGPoint(x: bounds.midX, y: bounds.midY)
        stage.sublayers?.forEach { $0.frame = bounds }
        CATransaction.commit()
    }

    func show(_ image: NSImage) {
        guard image !== shown, let picture = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        else { return }
        let isFirst = shown == nil
        shown = image

        // A change still under way is cut short: its new cover becomes the old one of this.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        leaving.forEach { $0.removeFromSuperlayer() }
        leaving = []
        current?.removeAllAnimations()
        stage.removeAllAnimations()
        let incoming = pictureLayer(picture)
        stage.addSublayer(incoming)
        CATransaction.commit()

        guard !isFirst, let outgoing = current, bounds.width > 0 else {
            current?.removeFromSuperlayer()
            current = incoming
            return
        }
        current = incoming
        leaving = [outgoing]

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak incoming] in
            // Unless a newer change has taken over meanwhile.
            guard let self, self.current === incoming else { return }
            self.leaving.forEach { $0.removeFromSuperlayer() }
            self.leaving = []
        }
        // Out of focus: the old cover, softly then deeply blurred…
        if let old = outgoing.contents {
            for (softness, step) in zip(Self.softness, Self.oldSteps) {
                addStep(Self.blurred(old as! CGImage, by: softness), below: incoming, step)
            }
        }
        // …and back: the new one, deeply then softly blurred, then sharp.
        for (softness, step) in zip(Self.softness.reversed(), Self.newSteps) {
            addStep(Self.blurred(picture, by: softness), below: incoming, step)
        }
        fadeIn(incoming, Self.sharpStep)

        let breathe = CAKeyframeAnimation(keyPath: "transform.scale")
        breathe.values = [1, Self.swell, 1]
        breathe.keyTimes = [0, 0.46, 1]
        breathe.timingFunctions = [CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut)]
        breathe.duration = Self.duration
        breathe.preferredFrameRateRange = Self.frameRate
        stage.add(breathe, forKey: "breathe")
        CATransaction.commit()
    }

    private func addStep(_ picture: CGImage?, below incoming: CALayer, _ step: (start: Double, end: Double)) {
        guard let picture else { return }
        let layer = pictureLayer(picture)
        stage.insertSublayer(layer, below: incoming)
        leaving.append(layer)
        fadeIn(layer, step)
    }

    private func pictureLayer(_ picture: CGImage) -> CALayer {
        let layer = CALayer()
        layer.frame = bounds
        layer.contents = picture
        layer.contentsGravity = .resizeAspectFill
        layer.minificationFilter = .trilinear          // covers are far larger than shown
        layer.masksToBounds = true
        return layer
    }

    private static func blurred(_ picture: CGImage, by softness: CGFloat) -> CGImage? {
        let side: CGFloat = 320                         // it's all blur: small is enough
        let small = CIImage(cgImage: picture).transformed(by: CGAffineTransform(
            scaleX: side / CGFloat(picture.width), y: side / CGFloat(picture.height)))
        let soft = small.clampedToExtent().applyingGaussianBlur(sigma: side * softness)
        return CoverBackdrop.context.createCGImage(soft, from: small.extent)
    }

    /// A change this short is worth playing smoothly; everything that runs all the time here
    /// stays at 30 fps or under.
    private static let frameRate = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)

    /// Fades `layer` in over its step; until then it stays invisible.
    private func fadeIn(_ layer: CALayer, _ step: (start: Double, end: Double)) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = (step.end - step.start) * Self.duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        fade.preferredFrameRateRange = Self.frameRate
        if step.start > 0 {
            fade.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + step.start * Self.duration
            fade.fillMode = .backwards
        }
        layer.add(fade, forKey: "opacity")
    }
}

/// A picture that dissolves into its replacement — for the glow behind the cover, which is
/// too soft for anything else to read. Capped at 30 fps.
private struct DissolvingImage: NSViewRepresentable {
    static var duration: CFTimeInterval { CoverTransitionView.duration }

    let image: NSImage

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.contentsGravity = .resizeAspectFill
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard context.coordinator.shown !== image, let layer = view.layer else { return }
        if context.coordinator.shown != nil {
            let dissolve = CATransition()
            dissolve.type = .fade
            dissolve.duration = Self.duration
            dissolve.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            dissolve.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)
            layer.add(dissolve, forKey: "dissolve")
        }
        context.coordinator.shown = image
        layer.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var shown: NSImage?
    }
}

/// Equaliser bars for "now playing". SwiftUI's own symbol effect redraws the view every frame
/// in the app (~13 % CPU for as long as the lock screen was up); these are Core Animation
/// animations, which the render server plays on its own — no per-frame work here. Capped at
/// 30 fps: every frame makes the window server re-blur the glass bar behind them, which cost
/// ~20 % of its CPU at 60 fps and ~5 % at 30, with no visible difference on bars this small.
private struct WaveformBars: NSViewRepresentable {
    let isAnimating: Bool

    func makeNSView(context: Context) -> WaveformBarsView { WaveformBarsView() }

    func updateNSView(_ view: WaveformBarsView, context: Context) {
        view.setAnimating(isAnimating)
    }
}

final class WaveformBarsView: NSView {
    private static let barWidth: CGFloat = 2
    private static let gap: CGFloat = 1.5
    /// Per bar: how long one rise takes and how far into its cycle it starts, so they never
    /// move in step.
    private static let rhythm: [(duration: CFTimeInterval, offset: CFTimeInterval)] = [
        (0.42, 0.00), (0.55, 0.31), (0.36, 0.12), (0.48, 0.40),
    ]
    private static let restingScale: CGFloat = 0.3
    static let size = CGSize(width: CGFloat(rhythm.count) * barWidth + CGFloat(rhythm.count - 1) * gap,
                             height: 11)

    private var bars: [CALayer] = []
    private var isAnimating: Bool?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for _ in Self.rhythm {
            let bar = CALayer()
            bar.backgroundColor = NSColor.white.cgColor
            bar.cornerRadius = Self.barWidth / 2
            bar.transform = CATransform3DMakeScale(1, Self.restingScale, 1)
            layer?.addSublayer(bar)
            bars.append(bar)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize { Self.size }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in bars.enumerated() {
            bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: bounds.height)
            bar.position = CGPoint(x: CGFloat(i) * (Self.barWidth + Self.gap) + Self.barWidth / 2,
                                   y: bounds.midY)
        }
        CATransaction.commit()
    }

    func setAnimating(_ animating: Bool) {
        guard animating != isAnimating else { return }
        isAnimating = animating
        for (bar, rhythm) in zip(bars, Self.rhythm) {
            bar.removeAnimation(forKey: "bounce")
            guard animating else { continue }
            let bounce = CABasicAnimation(keyPath: "transform.scale.y")
            bounce.fromValue = Self.restingScale
            bounce.toValue = 1
            bounce.duration = rhythm.duration
            bounce.timeOffset = rhythm.offset
            bounce.autoreverses = true
            bounce.repeatCount = .infinity
            bounce.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            bounce.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
            bar.add(bounce, forKey: "bounce")
        }
    }
}

private struct ProgressRow: View {
    let model: LockScreenModel

    var body: some View {
        TimelineView(.animation(minimumInterval: 1, paused: !model.isPlaying || !model.isShown)) { context in
            let elapsed = model.elapsed(at: context.date)
            let fraction = model.duration > 0 ? min(elapsed / model.duration, 1) : 0
            HStack(spacing: 7) {
                Text(Self.format(elapsed))
                    .frame(width: 32, alignment: .leading)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.22))
                        Capsule().fill(.white.opacity(0.9))
                            .frame(width: max(geo.size.width * fraction, 3))
                    }
                }
                .frame(height: 3)
                Text(model.duration > 0 ? "-" + Self.format(model.duration - elapsed) : "")
                    .frame(width: 36, alignment: .trailing)
            }
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.55))
        }
    }

    private static func format(_ seconds: Double) -> String {
        let s = max(Int(seconds.rounded(.down)), 0)
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }
}

private struct ControlButton: View {
    let symbol: String
    let size: CGFloat
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .regular))
                .contentTransition(.symbolEffect(.replace))
                .foregroundStyle(.white)
                .frame(width: max(size * 2, 28), height: max(size * 2, 28))
                .background(Circle().fill(.white.opacity(isHovered ? 0.14 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) { isHovered = hovering }
        }
    }
}

private struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.82 : 1)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
    }
}
