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
    var artwork: NSImage?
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

    func elapsed(at date: Date) -> Double {
        guard isPlaying else { return position }
        return min(position + date.timeIntervalSince(positionDate), duration)
    }
}

// MARK: - Backdrop

/// The full-screen cover behind the player: the cover filling `size` (cropping the overflow),
/// softened only as much as the upscale needs, with a gentle shade at the top so the system
/// clock stays readable on bright art.
enum CoverBackdrop {
    nonisolated static func image(cover: URL, size: CGSize) -> CIImage? {
        guard let source = CIImage(contentsOf: cover, options: [.applyOrientationProperty: true])
        else { return nil }
        let scale = max(size.width / source.extent.width, size.height / source.extent.height)
        var image = source.applyingFilter("CILanczosScaleTransform",
                                          parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
        if scale > 1.5 {
            image = image.clampedToExtent().applyingGaussianBlur(sigma: (scale - 1) * 1.2)
        }
        let full = source.extent.applying(CGAffineTransform(scaleX: scale, y: scale))
        let crop = CGRect(x: full.midX - size.width / 2, y: full.midY - size.height / 2,
                          width: size.width, height: size.height)
        image = image.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))

        let shade = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: size.height),
            "inputPoint1": CIVector(x: 0, y: size.height * 0.55),
            "inputColor0": CIColor(red: 0, green: 0, blue: 0, alpha: 0.4),
            "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
        ])?.outputImage?.cropped(to: CGRect(origin: .zero, size: size))
        if let shade { image = shade.composited(over: image) }
        return image
    }
}

// MARK: - View

enum LockScreenCommand { case playPause, next, previous, favorite }

/// The cover on its own, large, with a compact glass control bar underneath — the layout of
/// iOS's lock-screen player, sized for a Mac display.
struct LockScreenPlayerView: View {
    private static let artworkSize: CGFloat = 420
    private static var barWidth: CGFloat { artworkSize }
    private static let spacing: CGFloat = 14
    private static let barHeight: CGFloat = 104
    /// Bar height without the buttons row (screen saver).
    private static let compactBarHeight: CGFloat = 62
    private static let shadowRoom: CGFloat = 60
    /// Where the player's centre sits, as a fraction of the screen height from the bottom: a
    /// little below the middle, clear of the system clock above and the user picture below.
    static let centerFromBottom: CGFloat = 0.42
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
                Image(nsImage: art)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                LinearGradient(colors: [Color(white: 0.32), Color(white: 0.16)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "music.note")
                    .font(.system(size: 72, weight: .regular))
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
        .frame(width: Self.artworkSize, height: Self.artworkSize)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.white.opacity(0.1), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(model.isPlaying ? 0.5 : 0.3), radius: model.isPlaying ? 30 : 14,
                y: model.isPlaying ? 18 : 8)
        // Like Music's own player: the cover sits back a little while paused.
        .scaleEffect(model.isPlaying ? 1 : 0.9)
        .animation(.spring(response: 0.5, dampingFraction: 0.72), value: model.isPlaying)
    }

    private var controlBar: some View {
        VStack(spacing: 7) {
            ZStack {
                VStack(spacing: 1) {
                    Text(model.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(model.artist)
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(.white.opacity(0.6))
                }
                .lineLimit(1)
                .padding(.horizontal, 22)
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
                        ControlButton(symbol: model.isFavorite == true ? "heart.fill" : "heart", size: 13) {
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
        .padding(.horizontal, 16)
        .padding(.top, 11)
        .padding(.bottom, controlsVisible ? 6 : 11)
        .frame(width: Self.barWidth, height: controlsVisible ? Self.barHeight : Self.compactBarHeight)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .shadow(color: .black.opacity(0.2), radius: 16, y: 8)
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
                    .frame(width: 28, alignment: .leading)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.22))
                        Capsule().fill(.white.opacity(0.9))
                            .frame(width: max(geo.size.width * fraction, 3))
                    }
                }
                .frame(height: 3)
                Text(model.duration > 0 ? "-" + Self.format(model.duration - elapsed) : "")
                    .frame(width: 32, alignment: .trailing)
            }
            .font(.system(size: 9, weight: .semibold, design: .rounded))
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
