import SwiftUI

// The face of the desktop widget — two world clocks, and under them the song with its
// buttons while there is one. Compiled into both the widget extension, which draws it on the
// desktop, and the app, whose Settings window shows the very same view as its preview, so
// what Settings shows is exactly what the widget will look like.

/// Everything the face shows.
struct WidgetFaceModel {
    var date: Date
    var title: String
    var artist: String
    var isPlaying: Bool
    /// The album cover, used as the background unless a custom picture is set.
    var artwork: NSImage?
    var customBackground: NSImage?
    var backgroundBlur: Double
    var backgroundPosX: Double   // 0 = left, 0.5 = center, 1 = right
    var backgroundPosY: Double   // 0 = top,  0.5 = center, 1 = bottom
    var fontSize: Double
    var fontWeight: String
    var city1Label: String
    var city1Zone: String
    var city2Label: String
    var city2Zone: String
    /// Whether the clocks grow into the song row's space while no song is up.
    var growsWhenIdle: Bool
    /// 12-hour time with AM/PM beside the city, instead of 24-hour.
    var uses12Hour: Bool

    static let groupID = "88C626N4HN.samuel.NowPlaying"
    /// Group-defaults key for `growsWhenIdle` (on unless set otherwise).
    static let growsWhenIdleKey = "clockGrowsWhenIdle"
    /// Group-defaults key for `uses12Hour` (off unless set otherwise).
    static let uses12HourKey = "clock12Hour"
}

enum WidgetControl { case previous, playPause, next }

/// One playback button's icon, in a generous target around the glyph.
struct WidgetControlIcon: View {
    let symbol: String
    let size: CGFloat
    let opacity: Double

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size))
            .foregroundColor(.white.opacity(opacity))
            .frame(width: 34, height: 30)
            .contentShape(Rectangle())
    }
}

struct WidgetFace<Control: View>: View {
    /// The widget's size on the desktop (systemMedium on macOS), its corner radius, and the
    /// margin the system keeps around its content — for showing the face outside a widget.
    static var size: CGSize { CGSize(width: 344, height: 164) }
    static var cornerRadius: CGFloat { 28 }
    static var contentMargin: CGFloat { 16 }

    let model: WidgetFaceModel
    /// Where a click on the clocks leads; nil leaves them inert.
    var clocksLink: URL?
    /// Where a click on the song's title leads; nil leaves it inert.
    var songLink: URL?
    /// Turns each button's icon into whatever makes it work where the face is shown: an
    /// App Intent button in the widget, the bare icon in the preview.
    @ViewBuilder let control: (WidgetControl, WidgetControlIcon) -> Control

    private var hasSong: Bool { !model.title.isEmpty }

    /// The clocks take the room the song row leaves free: with no song up they grow, so the
    /// time reads from further away; with one, they go back to the size set in Settings.
    private var clockSize: CGFloat {
        guard !hasSong, model.growsWhenIdle else { return model.fontSize }
        // 55 is the largest at which two clocks still sit side by side (the width is the limit).
        return max(model.fontSize, min(model.fontSize * 1.28, 55))
    }

    private var grown: Bool { clockSize > model.fontSize }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            clocks
            Spacer()

            if hasSong {
                HStack(alignment: .center) {
                    song
                    Spacer()
                    HStack(spacing: 4) {
                        control(.previous, WidgetControlIcon(symbol: "backward.fill", size: 13, opacity: 0.85))
                        control(.playPause, WidgetControlIcon(symbol: model.isPlaying ? "pause.fill" : "play.fill",
                                                              size: 18, opacity: 1))
                        control(.next, WidgetControlIcon(symbol: "forward.fill", size: 13, opacity: 0.85))
                    }
                }
                .padding(.leading, 18)
                .padding(.trailing, 8)
                .padding(.bottom, 9)
            } else {
                Spacer().frame(height: 14)
            }
        }
        .padding(.top, 16)
    }

    @ViewBuilder
    private var song: some View {
        let text = VStack(alignment: .leading, spacing: 2) {
            Text(model.title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(1)
            if !model.artist.isEmpty {
                Text(model.artist)
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.66))
                    .lineLimit(1)
            }
        }
        if let songLink {
            Link(destination: songLink) { text }
        } else {
            text
        }
    }

    @ViewBuilder
    private var clocks: some View {
        let row = HStack(spacing: 0) {
            Spacer()
            clockBlock(zone: model.city1Zone, city: model.city1Label)
            Spacer()
            divider
            Spacer()
            clockBlock(zone: model.city2Zone, city: model.city2Label)
            Spacer()
        }
        // The larger clocks borrow a little of the side margins.
        .padding(.horizontal, grown ? -12 : 0)

        if let clocksLink {
            Link(destination: clocksLink) { row }
        } else {
            row
        }
    }

    /// The divider between the two clocks. Deliberately static: it used to be a live-filling
    /// seconds indicator (ProgressView(timerInterval:)), but that made NotificationCenter and
    /// WindowServer redraw the widget continuously and drained the battery.
    private var divider: some View {
        Capsule()
            .fill(Color.white.opacity(0.25))
            .frame(width: 1.5, height: clockSize * 1.15)
    }

    private func clockBlock(zone: String, city: String) -> some View {
        VStack(spacing: 3) {
            Text(time(zone: zone))
                .font(.system(size: clockSize, weight: clockWeight))
                // Every digit the same width, so the time doesn't shift as the minutes change.
                .monospacedDigit()
                // Never squeezed by the spacers around it (which a scalable text would be).
                .fixedSize()
                .foregroundColor(.white)
                .contentTransition(.identity)
            Text(label(city: city, zone: zone))
                .font(.system(size: grown ? 11 : 10, weight: .semibold))
                .foregroundColor(.white.opacity(0.6))
                .tracking(3)
        }
        // A city where it's night sits back.
        .opacity(isDaytime(zone: zone) ? 1.0 : 0.55)
    }

    private var clockWeight: Font.Weight {
        switch model.fontWeight {
        case "thin":    return .thin
        case "regular": return .regular
        default:        return .light
        }
    }

    private func time(zone: String) -> String {
        formatted(model.uses12Hour ? "h:mm" : "HH:mm", zone: zone)
    }

    /// The city's short name; in 12-hour time, with AM or PM after it.
    private func label(city: String, zone: String) -> String {
        model.uses12Hour ? "\(city.uppercased()) · \(formatted("a", zone: zone))" : city.uppercased()
    }

    private func formatted(_ format: String, zone: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")   // "AM"/"PM" whatever the Mac's language
        f.dateFormat = format
        f.timeZone = TimeZone(identifier: zone)
        return f.string(from: model.date)
    }

    /// True when it's daytime (07:00–18:59) in the given zone.
    private func isDaytime(zone: String) -> Bool {
        var cal = Calendar.current
        cal.timeZone = TimeZone(identifier: zone) ?? .current
        let hour = cal.component(.hour, from: model.date)
        return hour >= 7 && hour < 19
    }
}

/// What lies behind the face: the custom picture (if chosen in Settings), which wins and can
/// be panned to show the part you want; otherwise the album cover, centered; otherwise a
/// dark gradient.
struct WidgetFaceBackdrop: View {
    let model: WidgetFaceModel

    var body: some View {
        if let bg = model.customBackground {
            PositionedImage(image: bg, posX: model.backgroundPosX, posY: model.backgroundPosY)
                .blur(radius: model.backgroundBlur)
                .brightness(-0.38)
                .saturation(1.5)
        } else if let art = model.artwork {
            Image(nsImage: art)
                .resizable()
                .scaledToFill()
                .scaleEffect(1.2)
                .blur(radius: model.backgroundBlur)
                .brightness(-0.38)
                .saturation(1.5)
        } else {
            LinearGradient(
                colors: [Color(red: 0.08, green: 0.08, blue: 0.12),
                         Color(red: 0.04, green: 0.04, blue: 0.08)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}

/// Fills the available space with `image` (like scaledToFill) but lets the visible crop be
/// panned via `posX`/`posY` in 0...1 (0.5 = centered). A small margin is always kept beyond the
/// shown edges so the background blur never reveals a transparent border.
struct PositionedImage: View {
    let image: NSImage
    let posX: Double
    let posY: Double
    /// Slight zoom so even the non-overflowing axis has a little pan room and blur margin.
    private let zoom: CGFloat = 1.15
    private let edgeMargin: CGFloat = 60   // covers the largest blur radius we allow

    var body: some View {
        GeometryReader { geo in
            let imgW = max(image.size.width, 1)
            let imgH = max(image.size.height, 1)
            let scale = max(geo.size.width / imgW, geo.size.height / imgH) * zoom
            let scaledW = imgW * scale
            let scaledH = imgH * scale
            Image(nsImage: image)
                .resizable()
                .frame(width: scaledW, height: scaledH)
                .offset(x: offset(span: scaledW - geo.size.width, pos: posX),
                        y: offset(span: scaledH - geo.size.height, pos: posY))
        }
    }

    /// Maps a 0...1 position to an offset within `span` of overflow, reserving `edgeMargin` on
    /// each shown side. Falls back to centering when there isn't enough overflow to pan safely.
    private func offset(span: CGFloat, pos: Double) -> CGFloat {
        guard span > 0 else { return 0 }
        let usable = span - 2 * edgeMargin
        if usable <= 0 { return -span / 2 }            // not enough room: center it
        return -(edgeMargin + usable * CGFloat(pos))
    }
}
