import AppKit
import CoreImage
import ImageIO
import SwiftUI

// The player card shared by the lock screen (LockScreenPlayer.swift) and the screen saver
// (NowPlayingSaver/), which compiles this file too — so both always look the same.

enum Source: String, Sendable {
    case music   = "Music"
    case spotify = "Spotify"
}

/// Pre-decoded cover + blurred transition frames + ambient glow, built once off the main thread
/// so cover changes never block UI or duplicate Core Image blurs across displays.
nonisolated struct CoverAssets: @unchecked Sendable {
    let artwork: NSImage
    let sharpCG: CGImage
    let glow: NSImage?
    /// The same glow in gold, for highlighted songs (`LockScreenModel.isGolden`).
    let goldGlow: NSImage?
    /// The same glow in red, for Mar Mejía's songs (`LockScreenModel.isRed`).
    let redGlow: NSImage?
    let blurredSoft: CGImage?
    let blurredDeep: CGImage?

    static func make(from url: URL, maxPixelSize: Int = 880) -> CoverAssets? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        else { return nil }
        return make(from: cg)
    }

    static func make(from image: NSImage) -> CoverAssets? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return make(from: cg, image: image)
    }

    private static func make(from cg: CGImage, image: NSImage? = nil) -> CoverAssets {
        let art = image ?? NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        let glow = CoverGlow.image(for: cg, side: LockScreenPlayerView.artworkSize)
        let goldGlow = glow.flatMap(CoverGlow.gilded)
        let redGlow = glow.flatMap(CoverGlow.reddened)
        let soft = CoverTransitionView.blurred(cg, by: CoverTransitionView.softness[0], side: 256)
        let deep = CoverTransitionView.blurred(cg, by: CoverTransitionView.softness[1], side: 128)
        return CoverAssets(artwork: art, sharpCG: cg, glow: glow, goldGlow: goldGlow, redGlow: redGlow,
                           blurredSoft: soft, blurredDeep: deep)
    }
}

// MARK: - Model

@MainActor @Observable
final class LockScreenModel {
    var title = ""
    var artist = ""
    var isPlaying = false
    var source: Source = .music
    var album = ""
    /// Precomputed cover + blurs + glow, set via `setCover(_:)` or `setArtwork(_:)`.
    private(set) var coverAssets: CoverAssets?
    var artwork: NSImage? { coverAssets?.artwork }
    /// The cover's colours blurred outwards, drawn behind it (see `CoverGlow`).
    var glow: NSImage? { coverAssets?.glow }
    /// nil until known, and for Spotify, which doesn't expose favourites.
    var isFavorite: Bool?
    /// A highlighted song — one you've starred in Apple Music (in the Latin Grammy edition, also
    /// a winner's song): the glow and progress bar turn gold.
    var isGolden = false
    /// A song by (or featuring) Mar Mejía: the same highlight, in red instead of gold.
    var isRed = false
    /// A gold credit line shown instead of the album ("Escrita por Vibarco"), or nil.
    var credit: String?
    /// SF Symbol for where the sound is going (AirPods, the Mac's speakers, AirPlay…).
    var outputSymbol = "laptopcomputer"
    /// The output list over the cover: open or not, and what's in it (filled by the app when
    /// it opens — the saver never shows it).
    var showsOutputs = false
    var outputs: [AudioOutputChoice] = []
    /// Current volume (0…1) shown in the audio sheet's slider.
    var volume: Double = 0.5
    /// The Up Next queue over the cover: open or not, and the upcoming songs.
    var showsUpNext = false
    /// The hidden verse is up on a card (`BibleVerses.swift`): like the sheets, a click anywhere
    /// on the screen outside the cover turns it back (the controller's click catchers).
    var showsVerse = false
    var upNext: UpNextState = .loading
    /// The playlist or album the queue comes from ("From …"), when the player says.
    var upNextFrom: String?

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

    func setCover(_ assets: CoverAssets) {
        coverAssets = assets
    }

    func setArtwork(_ image: NSImage) {
        if let assets = CoverAssets.make(from: image) {
            coverAssets = assets
        }
    }

    func elapsed(at date: Date) -> Double {
        guard isPlaying else { return max(position, 0) }
        let delta = max(date.timeIntervalSince(positionDate), 0)
        return min(max(position, 0) + delta, max(duration, 0))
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
    /// way Core Animation blends the saver's layers, so both come out the same. Intermediate
    /// caching is off so Metal scratch surfaces are released immediately between songs.
    nonisolated static let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    /// The colour field is rendered at this fraction of the screen and scaled up: it is pure
    /// heavy blur with no detail to lose, and 0.125× cuts GPU blur work ~8× vs 0.25×.
    nonisolated static let fieldScale: CGFloat = 0.125

    /// The cover's colours filling a screen of `size`, at `fieldScale` of that size.
    nonisolated static func field(cover: URL, size: CGSize) -> CIImage? {
        guard let source = CIImage(contentsOf: cover, options: [.applyOrientationProperty: true]),
              source.extent.width > 0, source.extent.height > 0,
              size.width > 0, size.height > 0
        else { return nil }
        let small = CGSize(width: max((size.width * fieldScale).rounded(.up), 32),
                           height: max((size.height * fieldScale).rounded(.up), 32))
        let scale = max(small.width / source.extent.width, small.height / source.extent.height)
        let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let full = scaled.extent
        let crop = CGRect(x: full.midX - small.width / 2, y: full.midY - small.height / 2,
                          width: small.width, height: small.height)
        let colorParams: [String: Any] = [
            kCIInputSaturationKey: 1.2, kCIInputBrightnessKey: -0.04, kCIInputContrastKey: 1.05,
        ]
        // Measure average brightness on a tiny unblurred 64×64 crop (mathematically equivalent
        // to the blurred field's average) so the expensive Gaussian blur runs only once.
        let sampleScale = 64 / max(crop.width, crop.height)
        let sample = scaled.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY)
                .concatenating(CGAffineTransform(scaleX: sampleScale, y: sampleScale)))
            .applyingFilter("CIColorControls", parameters: colorParams)
        let dim = min(1, max(dimFloor, readableBrightness / max(brightness(of: sample), 0.01)))

        let blurred = scaled
            .clampedToExtent()
            .applyingGaussianBlur(sigma: max(small.width, small.height) * 0.035)
            .applyingFilter("CIColorControls", parameters: colorParams)
        let field = blurred.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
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
        guard let field = field(cover: cover, size: size),
              field.extent.width > 0, field.extent.height > 0 else { return nil }
        let colours = field.transformed(by: CGAffineTransform(
            scaleX: size.width / field.extent.width, y: size.height / field.extent.height))
        return shading(size: size).composited(over: colours).cropped(to: CGRect(origin: .zero, size: size))
    }
}

// MARK: - Glow

/// The cover's own colours spilling out from behind it, as if it lit the backdrop. Rendered
/// once per cover into a picture: a live blur would be redone on every frame the waveform
/// bars animate.
enum CoverGlow {
    /// How far the glow reaches beyond the cover, in points.
    nonisolated static let reach: CGFloat = 90

    /// A picture `side + 2 * reach` points square, with the glow of a `side`-point cover in
    /// its middle.
    nonisolated static func image(for art: NSImage, side: CGFloat) -> NSImage? {
        guard let cg = art.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return image(for: cg, side: side)
    }

    nonisolated static func image(for cg: CGImage, side: CGFloat) -> NSImage? {
        guard cg.width > 0, cg.height > 0 else { return nil }
        let px: CGFloat = 0.25                          // pixels per point: pure wide blur
        let cover = CIImage(cgImage: cg).transformed(by: CGAffineTransform(
            scaleX: side * px / CGFloat(cg.width), y: side * px / CGFloat(cg.height)))
        let glow = cover
            .applyingGaussianBlur(sigma: reach * px / 3)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.35])
        let rect = cover.extent.insetBy(dx: -reach * px, dy: -reach * px)
        guard let out = CoverBackdrop.context.createCGImage(glow, from: rect) else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: side + reach * 2, height: side + reach * 2))
    }

    /// Warm gold used for highlighted songs (glow and progress bar).
    nonisolated static let gold = (red: 0.96, green: 0.76, blue: 0.33)

    /// `glow` recoloured to gold: its light and shape kept (so it still follows the cover), its
    /// colours replaced by a warm gold, a little brighter so it reads as gold, not brown.
    nonisolated static func gilded(_ glow: NSImage) -> NSImage? { tinted(glow, gold) }

    /// Deep warm red for Mar Mejía's songs (glow and progress bar).
    nonisolated static let red = (red: 0.93, green: 0.22, blue: 0.30)

    /// `glow` recoloured to red, the same way as `gilded`.
    nonisolated static func reddened(_ glow: NSImage) -> NSImage? { tinted(glow, red) }

    private nonisolated static func tinted(_ glow: NSImage, _ color: (red: Double, green: Double, blue: Double)) -> NSImage? {
        guard let cg = glow.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let tinted = CIImage(cgImage: cg)
            .applyingFilter("CIColorMonochrome", parameters: [
                kCIInputColorKey: CIColor(red: color.red, green: color.green, blue: color.blue),
                kCIInputIntensityKey: 1.0,
            ])
            .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: 0.08, kCIInputSaturationKey: 1.25])
        guard let out = CoverBackdrop.context.createCGImage(tinted, from: CIImage(cgImage: cg).extent) else { return nil }
        return NSImage(cgImage: out, size: glow.size)
    }
}

// MARK: - View

enum LockScreenCommand: Equatable {
    case playPause, next, previous, favorite
    /// Jumps to this position (seconds) in the current song.
    case seek(Double)
    /// Opens or closes the list of sound outputs (the icon at the end of the controls).
    case toggleOutputs
    /// Sends the sound to this output (an `AudioOutputChoice.id`).
    case selectOutput(String)
    /// Sets the active output's volume (0…1).
    case setVolume(Double)
    /// Opens or closes the Up Next queue over the cover.
    case toggleUpNext
    /// Plays an upcoming song from the Up Next queue.
    case playUpcoming(UpcomingTrack)
    /// Turns the player's shuffle on or off (from the Up Next sheet).
    case setShuffle(Bool)
    /// The hidden verse turned up (true) or back (false).
    case setShowsVerse(Bool)
}

/// What the Up Next sheet can honestly say about what comes next.
enum UpNextState: Equatable, Sendable {
    /// Still asking the player.
    case loading
    /// The songs that really come next. Empty only when the player says nothing follows.
    case tracks([UpcomingTrack])
    /// Shuffle is on: the order isn't known ahead, so no list is shown.
    case shuffle
    /// The player wouldn't say (or another app holds the system's Now Playing).
    case unavailable
}

/// One song queued after the current one, for the cover's Up Next sheet.
struct UpcomingTrack: Identifiable, Equatable, Sendable {
    let id: String
    let contentItemID: String?
    let playlistIndex: Int?
    let offset: Int
    let title: String
    let artist: String
    let duration: Double
    /// Small cover (JPEG), when the system's queue has one.
    var artwork: Data? = nil
}

/// A place the sound can go, for the card's output list: one of the Mac's audio devices
/// (id "ca:<CoreAudio ID>") or an AirPlay/Bluetooth device from Music's own picker
/// (id "ap:<persistent ID>").
struct AudioOutputChoice: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    /// A second line when names repeat ("Apple TV", "HomePod"), or nil.
    var detail: String? = nil
    let symbol: String
    let isCurrent: Bool
}

/// The cover on its own, large, with a compact glass control bar underneath — the layout of
/// iOS's lock-screen player, sized for a Mac display.
struct LockScreenPlayerView: View {
    nonisolated static let artworkSize: CGFloat = 440
    private static var barWidth: CGFloat { artworkSize }
    private static let spacing: CGFloat = 18
    private static let barHeight: CGFloat = 132
    /// Bar height without the buttons row (screen saver).
    private static let compactBarHeight: CGFloat = 90
    /// Room around the card for its shadow and the cover's glow.
    private static var shadowRoom: CGFloat { CoverGlow.reach }
    /// The free band between the system clock (above) and the user picture (below), as
    /// fractions of the screen height from the bottom. Measured off photos of the MacBook
    /// (1117 pt high) and the ASUS (~1080 pt): at 0.42 the control bar covered the user picture.
    private nonisolated static let bandTop: CGFloat = 0.72
    private nonisolated static let bandBottom: CGFloat = 0.19
    private static let bandMargin: CGFloat = 16
    /// Where the player's centre sits, as a fraction of the screen height from the bottom:
    /// the middle of that band.
    nonisolated static let centerFromBottom: CGFloat = (bandTop + bandBottom) / 2
    /// Shrinks the card (never grows it) so it fits the band on a screen this many points high.
    static func fitScale(screenHeight: CGFloat) -> CGFloat {
        guard screenHeight > 0 else { return 1 }
        let room = (bandTop - bandBottom) * screenHeight - bandMargin * 2
        return max(0.6, min(1, room / (artworkSize + spacing + barHeight)))
    }
    static var windowSize: CGSize {
        CGSize(width: artworkSize + shadowRoom * 2,
               height: artworkSize + spacing + barHeight + shadowRoom * 2)
    }

    let model: LockScreenModel
    /// False on the screen saver: any input dismisses it, so buttons there would only be
    /// decoration. The bar then shows just the track and how far into it the music is.
    var showsControls = true
    /// From `fitScale(screenHeight:)` for the display the card is on.
    var scale: CGFloat = 1
    let send: (LockScreenCommand) -> Void

    private var controlsVisible: Bool { showsControls && !model.hidesControls }
    private var hasOverlay: Bool { model.showsOutputs || model.showsUpNext }

    // Hidden verse (hold the cover 5 s): see `BibleVerses.swift`.
    @State private var verse: BibleVerse?
    @State private var flipAngle: Double = 0
    /// True while the card is turning: the glow and shadow behind the cover are faded out.
    @State private var isTurning = false
    @State private var holdProgress: CGFloat = 0
    @State private var holdTask: Task<Void, Never>?
    @State private var turnBackTask: Task<Void, Never>?
    @State private var revealedAt = Date.distantPast

    private func holdChanged(_ pressing: Bool) {
        holdTask?.cancel()
        guard pressing, verse == nil, controlsVisible, !hasOverlay else {
            withAnimation(.easeOut(duration: 0.2)) { holdProgress = 0 }
            return
        }
        // Nothing for the first 1.5 s, so an ordinary click never hints at the secret.
        holdTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            withAnimation(.linear(duration: 3.5)) { holdProgress = 1 }
        }
    }

    private func revealVerse() {
        guard verse == nil, controlsVisible, !hasOverlay else { return }
        holdTask?.cancel()
        let shown = BibleVerses.random()
        revealedAt = Date()
        TrackpadHaptic.tap()
        verse = shown
        send(.setShowsVerse(true))
        isTurning = true
        withAnimation(.easeOut(duration: 0.2)) { holdProgress = 0 }
        withAnimation(.spring(duration: 0.95, bounce: 0.18)) {
            flipAngle = 180
        } completion: {
            isTurning = false
        }
        turnBackTask?.cancel()
        turnBackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(shown.readingTime))
            guard !Task.isCancelled else { return }
            turnBack()
        }
    }

    private func turnBack() {
        guard verse != nil, flipAngle != 0 else { return }
        turnBackTask?.cancel()
        if model.showsVerse { send(.setShowsVerse(false)) }
        isTurning = true
        withAnimation(.spring(duration: 0.85, bounce: 0.12)) {
            flipAngle = 0
        } completion: {
            verse = nil
            isTurning = false
        }
    }

    var body: some View {
        VStack(spacing: Self.spacing) {
            artwork
            controlBar
                // With an overlay open on the cover, a click on the bar (or anywhere else in
                // the card outside the sheet) just closes it: it falls through to the catcher.
                // Same while the verse shows: a click outside the cover falls through to the
                // controller's full-screen catchers, which turn it back.
                .allowsHitTesting(!hasOverlay && verse == nil)
                .overlay {
                    if verse != nil {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { turnBack() }
                    }
                }
        }
        .background {
            if hasOverlay {
                // Not fully clear: macOS lets clicks through pixels it considers transparent,
                // and at 0.1 % some clicks went to the lock screen instead. ~1 % still reads as
                // nothing to the eye.
                Color.black.opacity(0.012)
                    .frame(width: Self.windowSize.width, height: Self.windowSize.height)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if verse != nil { turnBack() }
                        else if model.showsOutputs { send(.toggleOutputs) }
                        else if model.showsUpNext { send(.toggleUpNext) }
                    }
            }
        }
        // Keeps the cover at exactly the lock screen's spot when the bar is shorter.
        .padding(.bottom, controlsVisible ? 0 : Self.barHeight - Self.compactBarHeight)
        .environment(\.colorScheme, .dark)
        .opacity(model.isShown ? 1 : 0)
        .scaleEffect((model.isShown ? 1 : 0.94) * scale)
        .frame(width: Self.windowSize.width, height: Self.windowSize.height)
    }

    private var artwork: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return ZStack {
            if let assets = model.coverAssets {
                if verse == nil {
                    TransitioningCover(assets: assets)
                } else {
                    // While the card is turned (or turning), a plain picture of the same cover:
                    // SwiftUI's 3D rotation doesn't reliably reach AppKit-backed views.
                    Image(decorative: assets.sharpCG, scale: 1)
                        .resizable()
                        .scaledToFill()
                }
            } else {
                LinearGradient(colors: [Color(white: 0.32), Color(white: 0.16)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "music.note")
                    .font(.system(size: 72, weight: .regular))
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
        .frame(width: Self.artworkSize, height: Self.artworkSize)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        // Hidden verse: hold the cover 5 s and it turns over (`BibleVerses.swift`).
        .modifier(CardFlip(angle: flipAngle) {
            if let verse {
                VerseFace(verse: verse, backdrop: model.coverAssets?.blurredDeep)
                    .frame(width: Self.artworkSize, height: Self.artworkSize)
                    .clipShape(shape)
                    .overlay {
                        shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
                    }
            }
        })
        // A faint line that runs round the edge during the last seconds of the hold.
        .overlay {
            shape.inset(by: 1.5)
                .trim(from: 0, to: holdProgress)
                .stroke(.white.opacity(0.6), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .opacity(holdProgress > 0 ? 1 : 0)
                .allowsHitTesting(false)
        }
        .contentShape(shape)
        .onTapGesture {
            // The click that ends the 5-s hold isn't a tap.
            guard Date().timeIntervalSince(revealedAt) > 0.5 else { return }
            if verse != nil { turnBack() }
            else if controlsVisible && !hasOverlay { send(.toggleUpNext) }
        }
        .onLongPressGesture(minimumDuration: 5, maximumDistance: 20) {
            revealVerse()
        } onPressingChanged: { pressing in
            holdChanged(pressing)
        }
        .onChange(of: controlsVisible) { _, visible in
            if !visible, verse != nil { turnBack() }
        }
        // A click outside the card (the controller's full-screen catchers) closes it.
        .onChange(of: model.showsVerse) { _, shows in
            if !shows, verse != nil { turnBack() }
        }
        // Overlays (Audio outputs + volume, or Up Next) sit on the blurred cover: a real menu
        // would open on a window level that the lock screen covers.
        .overlay {
            if model.showsOutputs {
                OutputList(
                    outputs: model.outputs,
                    volume: model.volume,
                    backdrop: model.coverAssets?.blurredDeep,
                    select: { send(.selectOutput($0)) },
                    setVolume: { send(.setVolume($0)) },
                    close: { send(.toggleOutputs) }
                )
                .clipShape(shape)
                .transition(.opacity)
            } else if model.showsUpNext {
                UpNextList(
                    state: model.upNext,
                    from: model.upNextFrom,
                    isGolden: model.isGolden,
                    backdrop: model.coverAssets?.blurredDeep,
                    play: { send(.playUpcoming($0)) },
                    setShuffle: { send(.setShuffle($0)) },
                    close: { send(.toggleUpNext) }
                )
                .clipShape(shape)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.22), value: model.showsOutputs)
        .animation(.easeOut(duration: 0.22), value: model.showsUpNext)
        // Shadows sit on a static opaque shape behind the cover so Core Animation never
        // re-rasterises the shadow alpha mask during cover transitions.
        .background {
            // The glow is hidden while the card turns (it doesn't turn with it). The shadow square
            // is hidden the whole time the verse is up: against the verse's light, even back its
            // shadow read as a dark frame round the card (photo, 18 Dec).
            ZStack {
                if let glow = (model.isRed ? model.coverAssets?.redGlow : nil)
                    ?? (model.isGolden ? model.coverAssets?.goldGlow : nil) ?? model.glow {
                    DissolvingImage(image: glow)
                        .frame(width: Self.artworkSize + CoverGlow.reach * 2,
                               height: Self.artworkSize + CoverGlow.reach * 2)
                        .offset(y: 20)
                        .opacity(model.isPlaying ? 0.85 : 0.4)
                        .opacity(isTurning || verse != nil ? 0 : 1)
                        .allowsHitTesting(false)
                }
                // Behind the verse, a soft, even gold light instead of the cover's glow: a dark
                // cover's glow read as a dark border round the light verse.
                shape
                    .fill(Color(red: CoverGlow.gold.red, green: CoverGlow.gold.green, blue: CoverGlow.gold.blue))
                    .frame(width: Self.artworkSize, height: Self.artworkSize)
                    .blur(radius: 46)
                    .opacity(verse != nil && !isTurning ? 0.32 : 0)
                    .allowsHitTesting(false)
                shape
                    .fill(.black)
                    .frame(width: Self.artworkSize - 1, height: Self.artworkSize - 1)
                    .shadow(color: .black.opacity(model.isPlaying ? 0.3 : 0.2), radius: 4, y: 2)
                    .shadow(color: .black.opacity(model.isPlaying ? 0.3 : 0.25), radius: model.isPlaying ? 30 : 16,
                            y: model.isPlaying ? 18 : 10)
                    .allowsHitTesting(false)
                    .opacity(verse == nil ? 1 : 0)
            }
            .animation(.easeInOut(duration: 0.35), value: isTurning)
            .animation(.easeInOut(duration: 0.35), value: verse == nil)
        }
        // Like Music's own player: the cover sits back a little while paused.
        .scaleEffect(model.isPlaying ? 1 : 0.9)
        .animation(.spring(response: 0.5, dampingFraction: 0.72), value: model.isPlaying)
    }

    private var controlBar: some View {
        VStack(spacing: 7) {
            VStack(spacing: 2) {
                Text(model.title)
                    .font(.system(size: 15, weight: .semibold))
                    // Gold for highlighted songs, in the same two tones as the widget's title.
                    .foregroundStyle(model.isRed
                        ? AnyShapeStyle(LinearGradient(colors: [Color(red: 1.0, green: 0.5, blue: 0.5),
                                                                Color(red: 0.82, green: 0.16, blue: 0.24)],
                                                       startPoint: .top, endPoint: .bottom))
                        : model.isGolden
                        ? AnyShapeStyle(LinearGradient(colors: [Color(red: 1.0, green: 0.86, blue: 0.5),
                                                                Color(red: 0.86, green: 0.62, blue: 0.22)],
                                                       startPoint: .top, endPoint: .bottom))
                        : AnyShapeStyle(.white))
                Text(model.artist)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.62))
                if let credit = model.credit {
                    // In the album's place, so the card keeps its size.
                    Text("✍️ " + credit)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(LinearGradient(colors: [Color(red: 1.0, green: 0.86, blue: 0.5),
                                                                 Color(red: 0.86, green: 0.62, blue: 0.22)],
                                                        startPoint: .top, endPoint: .bottom))
                        .padding(.top, 1)
                } else if !model.album.isEmpty, model.album != model.title {
                    Text(model.album)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(.white.opacity(0.4))
                        .padding(.top, 1)
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 8)
            .contentTransition(.opacity)
            .animation(.easeInOut(duration: 0.25), value: model.title)

            ProgressRow(model: model, isInteractive: controlsVisible) { send(.seek($0)) }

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
                    // Where the sound goes; a click lists the other outputs over the cover.
                    ControlButton(symbol: model.outputSymbol, size: 13) { send(.toggleOutputs) }
                        .opacity(model.showsOutputs ? 1 : 0.75)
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
    let assets: CoverAssets

    func makeNSView(context: Context) -> CoverTransitionView { CoverTransitionView() }

    func updateNSView(_ view: CoverTransitionView, context: Context) {
        view.show(assets)
    }
}

/// Plays the cover change in Core Animation — a second and a bit of the render server fading
/// a few layers, with no per-frame work here — as a pull of focus: the old cover goes softly,
/// then deeply out of focus, the new one comes back through the same two steps, and the whole
/// picture swells by a hair at the blurriest point, the way a lens breathes. Every step fades
/// in over the one before, which stays solid underneath, so the cover's square is always
/// covered by a solid picture — never two half-transparent ones with the backdrop showing
/// through both. The blurred pictures are precomputed off the main thread in `CoverAssets` and
/// reused for the outgoing cover, eliminating main-thread GPU stalls on cover change.
final class CoverTransitionView: NSView {
    /// How long the change takes; the glow behind the cover turns over in the same time.
    static let duration: CFTimeInterval = 1.35

    /// The steps between the two sharp covers: how blurred (as a fraction of the cover's
    /// side), and when each fades in (fractions of `duration`).
    nonisolated static let softness: [CGFloat] = [0.022, 0.085]
    private static let oldSteps: [(start: Double, end: Double)] = [(0.00, 0.20), (0.13, 0.40)]
    private static let newSteps: [(start: Double, end: Double)] = [(0.32, 0.62), (0.54, 0.80)]   // deep, then soft
    private static let sharpStep = (start: 0.72, end: 1.0)
    /// How much the picture swells at the blurriest point.
    private static let swell: CGFloat = 1.035

    private var shown: CoverAssets?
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

    /// Display-only: let clicks pass straight to the hosting view so tapping the cover works
    /// on the first click even while the Lock Screen owns keyboard focus.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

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

    func show(_ assets: CoverAssets) {
        guard assets.artwork !== shown?.artwork else { return }
        let previous = shown
        shown = assets

        // A change still under way is cut short: its new cover becomes the old one of this.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        leaving.forEach { $0.removeFromSuperlayer() }
        leaving = []
        current?.removeAllAnimations()
        stage.removeAllAnimations()
        let incoming = pictureLayer(assets.sharpCG)
        stage.addSublayer(incoming)
        CATransaction.commit()

        guard let previous, let outgoing = current, bounds.width > 0 else {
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
        // Out of focus: reuse the outgoing cover's already-computed blurs (0 GPU work here).
        addStep(previous.blurredSoft, below: incoming, Self.oldSteps[0])
        addStep(previous.blurredDeep, below: incoming, Self.oldSteps[1])
        // …and back: the new one, deeply then softly blurred, then sharp.
        addStep(assets.blurredDeep, below: incoming, Self.newSteps[0])
        addStep(assets.blurredSoft, below: incoming, Self.newSteps[1])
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
        layer.isOpaque = true
        if picture.width > 900 || picture.height > 900 {
            layer.minificationFilter = .trilinear
        }
        layer.masksToBounds = true
        return layer
    }

    nonisolated static func blurred(_ picture: CGImage, by softness: CGFloat, side: CGFloat = 256) -> CGImage? {
        guard picture.width > 0, picture.height > 0 else { return nil }
        let small = CIImage(cgImage: picture).transformed(by: CGAffineTransform(
            scaleX: side / CGFloat(picture.width), y: side / CGFloat(picture.height)))
        let soft = small.clampedToExtent().applyingGaussianBlur(sigma: side * softness)
        return CoverBackdrop.context.createCGImage(soft, from: small.extent)
    }

    /// Capped at 30 fps like every other animation here, avoiding a 60 fps GPU spike on
    /// cover changes while keeping the focus-pull dissolve smooth.
    private static let frameRate = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)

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

private struct ProgressRow: View {
    let model: LockScreenModel
    var isInteractive = false
    var onSeek: (Double) -> Void = { _ in }
    @State private var scrubPosition: Double?

    var body: some View {
        let pausedTick = scrubPosition != nil || !model.isPlaying || !model.isShown
        TimelineView(.animation(minimumInterval: 1, paused: pausedTick)) { context in
            let elapsed = scrubPosition ?? model.elapsed(at: context.date)
            HStack(spacing: 7) {
                Text(Self.format(elapsed))
                    .frame(width: 32, alignment: .leading)
                SmoothProgressBar(
                    position: model.position,
                    duration: model.duration,
                    positionDate: model.positionDate,
                    isPlaying: model.isPlaying,
                    isShown: model.isShown,
                    isGolden: model.isGolden,
                    isRed: model.isRed,
                    isInteractive: isInteractive,
                    onScrub: { scrubPosition = $0 },
                    onSeek: onSeek
                )
                // 12 pt tall to grab, but laid out as the old 3 pt bar so the card (and the saver's
                // copy of it) keeps its exact size and spacing.
                .frame(height: 12)
                .frame(height: 3)
                Text(model.duration > 0 ? "-" + Self.format(model.duration - elapsed) : "")
                    .frame(width: 36, alignment: .trailing)
            }
        }
        .font(.system(size: 10, weight: .semibold, design: .rounded))
        .monospacedDigit()
        .foregroundStyle(.white.opacity(scrubPosition != nil ? 0.85 : 0.55))
    }

    private static func format(_ seconds: Double) -> String {
        let s = max(Int(seconds.rounded(.down)), 0)
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Drives the progress fill with a single linear Core Animation transform so the bar glides
/// uniformly instead of stepping once per second, without SwiftUI per-frame layout work.
/// On the Lock Screen (`isInteractive`), clicking or dragging scrubs directly through the song.
private struct SmoothProgressBar: NSViewRepresentable {
    let position: Double
    let duration: Double
    let positionDate: Date
    let isPlaying: Bool
    let isShown: Bool
    var isGolden = false
    var isRed = false
    var isInteractive = false
    var onScrub: (Double?) -> Void = { _ in }
    var onSeek: (Double) -> Void = { _ in }

    func makeNSView(context: Context) -> SmoothProgressBarView { SmoothProgressBarView() }

    func updateNSView(_ view: SmoothProgressBarView, context: Context) {
        view.onScrub = onScrub
        view.onSeek = onSeek
        view.setInteractive(isInteractive)
        view.update(position: position, duration: duration, positionDate: positionDate,
                    isPlaying: isPlaying, isShown: isShown)
        view.setGolden(isGolden, red: isRed)
    }
}

final class SmoothProgressBarView: NSView {
    private static let updatesPerSecond: Double = 6
    private static let restingHeight: CGFloat = 3
    private static let activeHeight: CGFloat = 5.5

    private let trackLayer = CALayer()
    private let fillLayer = CALayer()

    private var position: Double = 0
    private var duration: Double = 0
    private var positionDate = Date()
    private var isPlaying = false
    private var isShown = false
    private var isInteractive = false
    private var isHovered = false
    private var scrubPosition: Double?
    private var lastWidth: CGFloat = 0
    private var tracking: NSTrackingArea?
    private nonisolated(unsafe) var ticker: Timer?

    var onScrub: ((Double?) -> Void)?
    var onSeek: ((Double) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        trackLayer.backgroundColor = NSColor.white.withAlphaComponent(0.22).cgColor
        trackLayer.masksToBounds = true
        fillLayer.backgroundColor = NSColor.white.withAlphaComponent(0.9).cgColor
        trackLayer.addSublayer(fillLayer)
        layer?.addSublayer(trackLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        ticker?.invalidate()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isInteractive && duration > 0 }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isInteractive, duration > 0, let superview else { return nil }
        let local = convert(point, from: superview)
        return bounds.insetBy(dx: -2, dy: -5).contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        guard isInteractive else {
            tracking = nil
            return
        }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isInteractive, duration > 0 else { return }
        isHovered = true
        layoutTrack(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        if scrubPosition == nil { layoutTrack(animated: true) }
    }

    override func mouseDown(with event: NSEvent) {
        guard isInteractive, duration > 0 else { return }
        let target = targetSeconds(for: event)
        scrubPosition = target
        layoutTrack(animated: true)
        placeFill()
        onScrub?(target)
    }

    override func mouseDragged(with event: NSEvent) {
        guard scrubPosition != nil, duration > 0 else { return }
        let target = targetSeconds(for: event)
        scrubPosition = target
        placeFill()
        onScrub?(target)
    }

    override func mouseUp(with event: NSEvent) {
        guard scrubPosition != nil, duration > 0 else { return }
        let target = targetSeconds(for: event)
        scrubPosition = nil
        position = target
        positionDate = Date()
        layoutTrack(animated: true)
        placeFill()
        onScrub?(nil)
        onSeek?(target)
    }

    private func targetSeconds(for event: NSEvent) -> Double {
        let x = convert(event.locationInWindow, from: nil).x
        let fraction = min(max(Double(x / max(bounds.width, 1)), 0), 1)
        return fraction * duration
    }

    func setInteractive(_ interactive: Bool) {
        guard interactive != isInteractive else { return }
        isInteractive = interactive
        if !interactive {
            isHovered = false
            scrubPosition = nil
        }
        updateTrackingAreas()
        layoutTrack(animated: false)
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else { return }
        layoutTrack(animated: false)
        if bounds.width != lastWidth {
            lastWidth = bounds.width
            placeFill()
        }
    }

    private func layoutTrack(animated: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let expanded = isInteractive && duration > 0 && (isHovered || scrubPosition != nil)
        let barH = expanded ? Self.activeHeight : Self.restingHeight
        let radius = barH / 2
        let trackRect = CGRect(x: 0, y: (bounds.height - barH) / 2, width: bounds.width, height: barH)
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.15)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        trackLayer.frame = trackRect
        trackLayer.cornerRadius = radius
        fillLayer.bounds = CGRect(origin: .zero, size: trackRect.size)
        fillLayer.position = CGPoint(x: trackRect.width / 2, y: barH / 2)
        fillLayer.cornerRadius = radius
        updateFillColor(expanded: expanded)
        CATransaction.commit()
    }

    private var isGolden = false
    private var isRed = false

    /// Gold (or red, for Mar Mejía) fill for highlighted songs, white otherwise.
    func setGolden(_ golden: Bool, red: Bool = false) {
        guard golden != isGolden || red != isRed else { return }
        isGolden = golden
        isRed = red
        let expanded = isInteractive && duration > 0 && (isHovered || scrubPosition != nil)
        updateFillColor(expanded: expanded)
    }

    private func updateFillColor(expanded: Bool) {
        let tone = isRed ? CoverGlow.red : CoverGlow.gold
        fillLayer.backgroundColor = isGolden || isRed
            ? NSColor(srgbRed: tone.red, green: tone.green, blue: tone.blue, alpha: 1).cgColor
            : NSColor.white.withAlphaComponent(expanded ? 1.0 : 0.9).cgColor
    }

    func update(position: Double, duration: Double, positionDate: Date, isPlaying: Bool, isShown: Bool) {
        guard position != self.position || duration != self.duration ||
              positionDate != self.positionDate || isPlaying != self.isPlaying || isShown != self.isShown
        else { return }
        self.position = position
        self.duration = duration
        self.positionDate = positionDate
        self.isPlaying = isPlaying
        self.isShown = isShown
        if scrubPosition == nil { placeFill() }
        updateTicking()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateTicking()
    }

    private func updateTicking() {
        let shouldTick = window != nil && isPlaying && isShown && duration > 0
        if shouldTick {
            guard ticker == nil else { return }
            let timer = Timer(timeInterval: 1 / Self.updatesPerSecond, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.placeFill() }
            }
            timer.tolerance = 0.2 / Self.updatesPerSecond
            RunLoop.main.add(timer, forMode: .common)
            ticker = timer
        } else {
            ticker?.invalidate()
            ticker = nil
        }
    }

    private func placeFill() {
        let width = bounds.width
        guard width > 0 else { return }

        let elapsed: Double
        if let scrubPosition {
            elapsed = scrubPosition
        } else if isPlaying {
            let now = Date()
            elapsed = min(max(position, 0) + max(now.timeIntervalSince(positionDate), 0), max(duration, 0))
        } else {
            elapsed = max(position, 0)
        }
        let fraction = duration > 0 ? min(elapsed / duration, 1) : 0
        let x = -(width - max(width * fraction, 3))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fillLayer.transform = CATransform3DMakeTranslation(x, 0, 0)
        CATransaction.commit()

        if scrubPosition == nil, duration > 0, elapsed >= duration {
            ticker?.invalidate()
            ticker = nil
        }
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


/// The list of sound outputs — plus a smooth volume bar — shown over the cover when the output
/// icon is clicked: the cover melts into its own deep blur (the same picture the cover change
/// uses) and the controls sit on its colours, in the manner of the iPhone's audio picker.
private struct OutputList: View {
    let outputs: [AudioOutputChoice]
    let volume: Double
    /// The cover's deep blur, or nil (then a plain dark field).
    let backdrop: CGImage?
    let select: (String) -> Void
    let setVolume: (Double) -> Void
    let close: () -> Void

    var body: some View {
        ZStack {
            CoverOverlayBackdrop(backdrop: backdrop, onTapBackground: close)
            VStack(alignment: .leading, spacing: 10) {
                CoverOverlayHeader(title: "Audio", close: close)
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 4) {
                        ForEach(outputs) { output in
                            OutputRow(output: output) { select(output.id) }
                        }
                    }
                }
                VolumeRow(volume: volume, setVolume: setVolume)
            }
            .padding(.top, 22)
            .padding(.bottom, 18)
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .environment(\.colorScheme, .dark)
    }
}

private struct CoverOverlayBackdrop: View {
    let backdrop: CGImage?
    let onTapBackground: () -> Void

    var body: some View {
        ZStack {
            if let backdrop {
                Image(decorative: backdrop, scale: 1)
                    .resizable()
                    .scaledToFill()
                    .saturation(1.15)
            } else {
                Color(white: 0.14)
            }
            Color.black.opacity(0.34)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onTapBackground)
    }
}

private struct CoverOverlayHeader<Accessory: View>: View {
    let title: String
    var subtitle: String? = nil
    let close: () -> Void
    /// Optional button(s) left of the close button.
    @ViewBuilder var accessory: () -> Accessory
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            accessory()
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(isHovered ? 0.85 : 0.6))
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(.white.opacity(isHovered ? 0.18 : 0.1)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.12)) { isHovered = hovering }
            }
        }
        .padding(.leading, 8)
    }
}

extension CoverOverlayHeader where Accessory == EmptyView {
    init(title: String, close: @escaping () -> Void) {
        self.init(title: title, close: close) { EmptyView() }
    }
}

/// The Playing Next corner shuffle switch, in Apple Music's style: a rounded tile that turns
/// solid while shuffle is on.
private struct ShuffleToggle: View {
    let isOn: Bool
    let tint: Color
    let toggle: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: toggle) {
            Image(systemName: "shuffle")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isOn ? Color.black.opacity(0.8) : .white.opacity(isHovered ? 0.95 : 0.75))
                .frame(width: 44, height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isOn ? AnyShapeStyle(tint.opacity(isHovered ? 1 : 0.92))
                               : AnyShapeStyle(.white.opacity(isHovered ? 0.18 : 0.1))))
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) { isHovered = hovering }
        }
        .help(isOn ? "Turn shuffle off" : "Shuffle")
    }
}

private struct VolumeRow: View {
    let volume: Double
    let setVolume: (Double) -> Void
    @State private var savedUnmutedVolume: Double = 0.45

    var body: some View {
        HStack(spacing: 11) {
            Button {
                if volume > 0.005 {
                    savedUnmutedVolume = volume
                    setVolume(0)
                } else {
                    setVolume(max(savedUnmutedVolume, 0.2))
                }
            } label: {
                Image(systemName: volume <= 0.005 ? "speaker.slash.fill" : "speaker.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.68))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            VolumeSliderBar(volume: volume, onChange: setVolume)
                .frame(height: 16)

            Button {
                setVolume(min(volume + 0.1, 1))
            } label: {
                Image(systemName: "speaker.wave.3.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.68))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(.white.opacity(0.09)))
    }
}

private struct VolumeSliderBar: NSViewRepresentable {
    let volume: Double
    let onChange: (Double) -> Void

    func makeNSView(context: Context) -> VolumeSliderNSView { VolumeSliderNSView() }

    func updateNSView(_ view: VolumeSliderNSView, context: Context) {
        view.onChange = onChange
        view.setVolume(volume)
    }
}

private final class VolumeSliderNSView: NSView {
    private static let restingHeight: CGFloat = 6
    private static let activeHeight: CGFloat = 9

    private let trackLayer = CALayer()
    private let fillLayer = CALayer()
    private var volume: Double = 0.5
    private var isHovered = false
    private var isDragging = false
    private var tracking: NSTrackingArea?

    var onChange: ((Double) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        trackLayer.backgroundColor = NSColor.white.withAlphaComponent(0.20).cgColor
        trackLayer.masksToBounds = true
        fillLayer.backgroundColor = NSColor.white.withAlphaComponent(0.92).cgColor
        trackLayer.addSublayer(fillLayer)
        layer?.addSublayer(trackLayer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return nil }
        let local = convert(point, from: superview)
        return bounds.insetBy(dx: -4, dy: -6).contains(local) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        layoutBar(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        if !isDragging { layoutBar(animated: true) }
    }

    override func mouseDown(with event: NSEvent) {
        isDragging = true
        layoutBar(animated: true)
        applyEvent(event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        applyEvent(event)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        applyEvent(event)
        layoutBar(animated: true)
    }

    private func applyEvent(_ event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        let next = min(max(Double(x / max(bounds.width, 1)), 0), 1)
        volume = next
        placeFill()
        onChange?(next)
    }

    func setVolume(_ next: Double) {
        guard !isDragging else { return }
        let clamped = min(max(next, 0), 1)
        guard abs(clamped - volume) > 0.001 else { return }
        volume = clamped
        placeFill()
    }

    override func layout() {
        super.layout()
        layoutBar(animated: false)
        placeFill()
    }

    private func layoutBar(animated: Bool) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let expanded = isHovered || isDragging
        let barH = expanded ? Self.activeHeight : Self.restingHeight
        let radius = barH / 2
        let rect = CGRect(x: 0, y: (bounds.height - barH) / 2, width: bounds.width, height: barH)
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.15)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        trackLayer.frame = rect
        trackLayer.cornerRadius = radius
        fillLayer.bounds = CGRect(origin: .zero, size: rect.size)
        fillLayer.position = CGPoint(x: rect.width / 2, y: barH / 2)
        fillLayer.cornerRadius = radius
        fillLayer.backgroundColor = NSColor.white.withAlphaComponent(expanded ? 1.0 : 0.92).cgColor
        CATransaction.commit()
    }

    private func placeFill() {
        let width = bounds.width
        guard width > 0 else { return }
        let filled = volume <= 0.002 ? 0 : max(width * CGFloat(volume), 4)
        let x = -(width - filled)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fillLayer.transform = CATransform3DMakeTranslation(x, 0, 0)
        CATransaction.commit()
    }
}

/// The upcoming songs in the player's queue, shown over the blurred cover when the cover is
/// clicked on the Lock Screen. Clicking a song jumps straight to it.
private struct UpNextList: View {
    let state: UpNextState
    let from: String?
    let isGolden: Bool
    let backdrop: CGImage?
    let play: (UpcomingTrack) -> Void
    let setShuffle: (Bool) -> Void
    let close: () -> Void

    private var accent: Color { isGolden ? Color(red: 1.0, green: 0.84, blue: 0.45) : .white }

    var body: some View {
        ZStack {
            CoverOverlayBackdrop(backdrop: backdrop, onTapBackground: close)
            VStack(alignment: .leading, spacing: 14) {
                CoverOverlayHeader(title: "Playing Next",
                                   subtitle: state == .shuffle ? nil : from.map { "From \($0)" },
                                   close: close) {
                    if state != .loading {
                        ShuffleToggle(isOn: state == .shuffle, tint: accent) { setShuffle(state != .shuffle) }
                    }
                }
                switch state {
                case .tracks(let tracks) where !tracks.isEmpty:
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                                UpNextRow(track: track, showsSeparator: index < tracks.count - 1) {
                                    play(track)
                                }
                            }
                        }
                    }
                case .loading:
                    centered { ProgressView().controlSize(.small) }
                case .shuffle:
                    ShuffleOnNotice()
                case .tracks:
                    message("music.note.list", "Nothing Queued", "Songs you add will appear here.")
                case .unavailable:
                    message("music.note.list", "Not Available", "This player doesn't share what's next.")
                }
            }
            .padding(.top, 20)
            .padding(.bottom, 14)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .environment(\.colorScheme, .dark)
    }
}

private extension UpNextList {
    func centered(@ViewBuilder _ content: () -> some View) -> some View {
        VStack {
            Spacer()
            HStack { Spacer(); content(); Spacer() }
            Spacer()
        }
        .allowsHitTesting(false)
    }

    func message(_ symbol: String, _ title: String, _ detail: String) -> some View {
        centered {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 26, weight: .regular))
                    .foregroundStyle(.white.opacity(0.35))
                    .padding(.bottom, 4)
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Text(detail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.5))
                    .multilineTextAlignment(.center)
            }
        }
    }
}

/// Shown in place of the list while shuffle is on: the order isn't known ahead. Just a sign —
/// the corner switch is what turns shuffle off.
private struct ShuffleOnNotice: View {
    private static let gold = Color(red: 1.0, green: 0.84, blue: 0.45)

    var body: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "shuffle")
                .font(.system(size: 54, weight: .medium))
                .foregroundStyle(Self.gold)
                .shadow(color: Self.gold.opacity(0.35), radius: 14)
            Text("Shuffle Is On")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
    }
}

/// One song in the list, as in Apple Music's Playing Next: small cover, title and artist,
/// hairline separators. Hovering dims the cover under a play sign.
private struct UpNextRow: View {
    let track: UpcomingTrack
    let showsSeparator: Bool
    let action: () -> Void
    @State private var isHovered = false
    @State private var decodedArtwork: NSImage?

    private static let thumb: CGFloat = 42

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                cover
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(.system(size: 14))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if !track.artist.isEmpty {
                        Text(track.artist)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 58)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.white.opacity(isHovered ? 0.08 : 0)))
            .overlay(alignment: .bottom) {
                if showsSeparator {
                    Rectangle()
                        .fill(.white.opacity(0.12))
                        .frame(height: 0.5)
                        .padding(.leading, 8 + Self.thumb + 12)
                        .padding(.trailing, 8)
                        .opacity(isHovered ? 0 : 1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) { isHovered = hovering }
        }
        .task(id: track.artwork) {
            let data = track.artwork
            decodedArtwork = await Task.detached(priority: .userInitiated) {
                data.flatMap(NSImage.init(data:))
            }.value
        }
    }

    private var cover: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return ZStack {
            if let image = decodedArtwork {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            } else {
                // Apple's placeholder: a quiet tile with a note.
                Rectangle().fill(.white.opacity(0.1))
                Image(systemName: "music.note")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white.opacity(0.4))
            }
            if isHovered {
                Color.black.opacity(0.4)
                Image(systemName: "play.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: Self.thumb, height: Self.thumb)
        .clipShape(shape)
        .overlay { shape.strokeBorder(.white.opacity(0.1), lineWidth: 0.5) }
    }
}

private struct OutputRow: View {
    let output: AudioOutputChoice
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(output.isCurrent ? AnyShapeStyle(.white) : AnyShapeStyle(.white.opacity(0.16)))
                    Image(systemName: output.symbol)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(output.isCurrent ? .black : .white)
                }
                .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 1) {
                    Text(output.name)
                        .font(.system(size: 15, weight: output.isCurrent ? .semibold : .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let detail = output.detail {
                        Text(detail)
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 50)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.white.opacity(isHovered ? 0.1 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) { isHovered = hovering }
        }
    }
}
