import SwiftUI
import os

// The faces of the desktop widget, one per size — world clocks, and the song with its buttons
// while there is one. Compiled into both the widget extension, which draws them on the
// desktop, and the app, whose Settings window shows the medium one (the very same view) as
// its preview, so what Settings shows is exactly what the widget will look like.

/// Everything a face shows.
struct WidgetFaceModel {
    var date: Date
    var title: String
    var artist: String
    var isPlaying: Bool
    /// The album cover, used (blurred) as the background unless a custom picture is set.
    var artwork: NSImage?
    /// The album cover again, sharp, for the large face, which shows it as a picture.
    var cover: NSImage?
    var customBackground: NSImage?
    /// Pre-baked (cropped, blurred, darkened, saturated) backdrop image for the widget
    /// extension, avoiding live SwiftUI `.blur` evaluation across all 30 timeline entries.
    /// Nil in SettingsView so sliders stay interactive in real time.
    var bakedBackdrop: NSImage? = nil
    var backgroundBlur: Double
    var backgroundPosX: Double   // 0 = left, 0.5 = center, 1 = right
    var backgroundPosY: Double   // 0 = top,  0.5 = center, 1 = bottom
    var fontSize: Double
    var fontWeight: String
    var city1Label: String
    var city1Zone: String
    var city2Label: String
    var city2Zone: String
    /// Whether the clocks grow into the song's space while no song is up.
    var growsWhenIdle: Bool
    /// 12-hour time with AM/PM beside the city, instead of 24-hour.
    var uses12Hour: Bool
    /// A highlighted song is up (one you've starred in Apple Music): the title turns gold and the
    /// widget gets a fine gold edge (see `WidgetGoldEdge`).
    var isGolden: Bool = false
    /// Adds a small trophy before the gold title (the Latin Grammy edition only).
    var showsTrophy: Bool = false
    /// A song by (or featuring) Mar Mejía: the highlight in red, without the trophy (gift
    /// edition — Vibarco is marrying her).
    var isRed: Bool = false
    static let redLight = Color(red: 1.0, green: 0.5, blue: 0.5)
    static let redDeep = Color(red: 0.82, green: 0.16, blue: 0.24)
    /// The large face shows the cover filling the whole widget (its background) instead of as
    /// a card under the clocks. Chosen in Settings.
    var largeFullCover: Bool = false

    /// The gold of the lock screen and saver (`CoverGlow.gold`), in two tones for a sheen.
    static let goldLight = Color(red: 1.0, green: 0.86, blue: 0.5)
    static let goldDeep = Color(red: 0.86, green: 0.62, blue: 0.22)

    var hasSong: Bool { !title.isEmpty }

    static let groupID = "88C626N4HN.samuel.NowPlaying"
    /// Group-defaults key for `growsWhenIdle` (on unless set otherwise).
    static let growsWhenIdleKey = "clockGrowsWhenIdle"
    /// Group-defaults key for `uses12Hour` (off unless set otherwise).
    static let uses12HourKey = "clock12Hour"
    /// Group-defaults key for `largeFullCover` (off: the cover card).
    static let largeFullCoverKey = "largeWidgetFullCover"

    /// A song paused for longer than the idle time chosen in Settings isn't "now playing" any
    /// more: the faces drop it and give its room to the clocks, as the screen saver and the
    /// lock screen do (`MusicPoller.idleAfter`). Never while it plays, however long.
    /// `pausedSince` and the idle minutes are what the app keeps in the group defaults.
    static func songIsIdle(at date: Date, in defaults: UserDefaults?) -> Bool {
        guard let defaults, !defaults.bool(forKey: "isPlaying") else { return false }
        let pausedSince = defaults.double(forKey: "pausedSince")
        guard pausedSince > 0 else { return false }
        let minutes = defaults.integer(forKey: "idleMinutes")
        return date.timeIntervalSince1970 - pausedSince >= Double(minutes > 0 ? minutes : 30) * 60
    }
}

enum WidgetControl { case previous, playPause, next }

/// One playback button's icon, in a generous target around the glyph.
struct WidgetControlIcon: View {
    let symbol: String
    let size: CGFloat
    let opacity: Double
    var width: CGFloat = 34
    var height: CGFloat = 30

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size))
            .foregroundColor(.white.opacity(opacity))
            .frame(width: width, height: height)
            .contentShape(Rectangle())
    }
}

// MARK: - Medium

/// Two clocks side by side, and under them the song with its buttons.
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

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            WidgetClocksRow(model: model, link: clocksLink)
            Spacer()

            if model.hasSong {
                HStack(alignment: .center) {
                    WidgetSongText(model: model, link: songLink)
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
}

// MARK: - Large

/// The two clocks on top, and under them the album cover as a wide card with the song and its
/// buttons over its lower edge — or, with `largeFullCover`, the cover filling the whole widget
/// (drawn by `WidgetLargeCoverBackdrop` as the widget's background) with the clocks at the top
/// and the song at the bottom. While macOS shows desktop widgets see-through (an app in
/// front), pictures turn into flat grey blocks, so the cover goes and the clocks grow, one
/// above the other, to fill its place; the song and its buttons stay at the bottom.
struct WidgetFaceLarge<Control: View>: View {
    let model: WidgetFaceModel
    var clocksLink: URL?
    var songLink: URL?
    /// The widget is shown see-through (no background, pictures in grey).
    var seeThrough = false
    @ViewBuilder let control: (WidgetControl, WidgetControlIcon) -> Control

    var body: some View {
        VStack(spacing: 0) {
            if model.hasSong, seeThrough {
                Spacer(minLength: 0)
                stackedClocks(size: 66, gap: 10)
                Spacer(minLength: 8)
                songRow
                    .padding(.horizontal, 6)
                    .padding(.bottom, 2)
            } else if model.hasSong, model.largeFullCover {
                WidgetClocksRow(model: model, link: clocksLink)
                    .padding(.top, 4)
                // The cover behind is the background: a click on it brings up the player.
                Group {
                    if let songLink {
                        Link(destination: songLink) { Color.clear.contentShape(Rectangle()) }
                    } else {
                        Color.clear
                    }
                }
                songRow
                    .padding(.leading, 6)
                    .padding(.bottom, 2)
            } else if model.hasSong {
                WidgetClocksRow(model: model, link: clocksLink)
                    .padding(.top, 6)
                    .padding(.bottom, 12)
                coverCard
            } else if model.growsWhenIdle {
                // No song: the clocks take the whole face, one above the other, far larger
                // than they could ever be side by side.
                Spacer()
                stackedClocks(size: 84, gap: 14)
                Spacer()
            } else {
                Spacer()
                WidgetClocksRow(model: model, link: clocksLink)
                Spacer()
            }
        }
    }

    /// The title and artist, with the three buttons beside them.
    private var songRow: some View {
        HStack(alignment: .center, spacing: 6) {
            WidgetSongText(model: model, link: songLink, titleSize: 14, artistSize: 11)
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                control(.previous, WidgetControlIcon(symbol: "backward.fill", size: 13, opacity: 0.85))
                control(.playPause, WidgetControlIcon(symbol: model.isPlaying ? "pause.fill" : "play.fill",
                                                      size: 18, opacity: 1))
                control(.next, WidgetControlIcon(symbol: "forward.fill", size: 13, opacity: 0.85))
            }
        }
    }

    /// The cover filling the width, darkened toward the bottom where the song sits on it.
    @ViewBuilder
    private var coverCard: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        ZStack(alignment: .bottom) {
            if let picture = model.cover {
                let image = Color.clear
                    .overlay {
                        Image(nsImage: picture)
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                    }
                    .clipped()
                if let songLink {
                    Link(destination: songLink) { image }
                } else {
                    image
                }
            }
            LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom)
                .allowsHitTesting(false)
            songRow
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .padding(.bottom, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(shape)
        .overlay { shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.35), radius: 10, y: 5)
    }

    @ViewBuilder
    private func stackedClocks(size: CGFloat, gap: CGFloat) -> some View {
        let clocks = VStack(spacing: gap) {
            WidgetClock(model: model, zone: model.city1Zone, city: model.city1Label, size: size, labelSize: 12)
            Capsule()
                .fill(model.isRed ? WidgetFaceModel.redDeep.opacity(0.6)
                      : model.isGolden ? WidgetFaceModel.goldDeep.opacity(0.6) : Color.white.opacity(0.25))
                .frame(width: 120, height: 1.5)
            WidgetClock(model: model, zone: model.city2Zone, city: model.city2Label, size: size, labelSize: 12)
        }
        if let clocksLink {
            Link(destination: clocksLink) { clocks }
        } else {
            clocks
        }
    }
}

/// The large face's full-cover background: the cover, sharp, filling the widget, darkened at
/// the top and bottom so the clocks and the song read over it. As the widget's container
/// background, macOS drops it on its own when it shows widgets see-through.
struct WidgetLargeCoverBackdrop: View {
    let cover: NSImage

    var body: some View {
        Color.clear
            .overlay {
                Image(nsImage: cover)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            }
            .clipped()
            .overlay {
                VStack(spacing: 0) {
                    WidgetLargeClockShade(strength: 0.8)
                    Spacer(minLength: 0)
                    LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                        .frame(height: 130)
                }
            }
    }
}

/// A soft dark fade behind the large face's clocks, so they read over a light cover.
struct WidgetLargeClockShade: View {
    var strength: Double = 0.65

    var body: some View {
        // Even behind the whole clock row (time and city), then fading out below it.
        LinearGradient(stops: [.init(color: .black.opacity(strength), location: 0),
                               .init(color: .black.opacity(strength * 0.85), location: 0.45),
                               .init(color: .black.opacity(strength * 0.4), location: 0.7),
                               .init(color: .clear, location: 1)],
                       startPoint: .top, endPoint: .bottom)
            .frame(height: 200)
            .frame(maxHeight: .infinity, alignment: .top)
            .allowsHitTesting(false)
    }
}

// MARK: - Small

/// One large clock with the second city's time beside its name, and the song with a
/// play/pause button.
struct WidgetFaceSmall<Control: View>: View {
    let model: WidgetFaceModel
    @ViewBuilder let control: (WidgetControl, WidgetControlIcon) -> Control

    /// Sized for the narrow face rather than from Settings, and a little larger with no song.
    private var clockSize: CGFloat {
        !model.hasSong && model.growsWhenIdle ? 46 : 40
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            WidgetClock(model: model, zone: model.city1Zone, city: model.city1Label,
                        size: clockSize, labelSize: 10)
            // The second city, small: its name and its time on one line.
            Text("\(model.city2Label.uppercased())  \(WidgetClock.time(model.uses12Hour ? "h:mm a" : "HH:mm", zone: model.city2Zone, at: model.date))")
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(.white.opacity(WidgetClock.isDaytime(zone: model.city2Zone, at: model.date) ? 0.6 : 0.36))
                .tracking(1.5)
                .lineLimit(1)
                .padding(.top, 5)
            Spacer(minLength: 0)

            if model.hasSong {
                HStack(alignment: .center, spacing: 2) {
                    WidgetSongText(model: model, link: nil)
                    Spacer(minLength: 0)
                    control(.playPause, WidgetControlIcon(symbol: model.isPlaying ? "pause.fill" : "play.fill",
                                                          size: 16, opacity: 1, width: 28))
                }
                .padding(.trailing, -6)
            }
        }
    }
}

// MARK: - Parts

/// The two clocks side by side with a divider between them. They take the room the song
/// leaves free: with no song up they grow, so the time reads from further away; with one,
/// they go back to the size set in Settings.
struct WidgetClocksRow: View {
    let model: WidgetFaceModel
    /// Where a click on the clocks leads; nil leaves them inert.
    var link: URL?

    private var clockSize: CGFloat {
        guard !model.hasSong, model.growsWhenIdle else { return model.fontSize }
        // 55 is the largest at which two clocks still sit side by side (the width is the limit).
        return max(model.fontSize, min(model.fontSize * 1.28, 55))
    }

    private var grown: Bool { clockSize > model.fontSize }

    var body: some View {
        let row = HStack(spacing: 0) {
            Spacer()
            WidgetClock(model: model, zone: model.city1Zone, city: model.city1Label,
                        size: clockSize, labelSize: grown ? 11 : 10)
            Spacer()
            // Deliberately static: it used to be a live-filling seconds indicator
            // (ProgressView(timerInterval:)), but that made NotificationCenter and WindowServer
            // redraw the widget continuously and drained the battery.
            Capsule()
                .fill(model.isRed ? WidgetFaceModel.redDeep.opacity(0.6)
                      : model.isGolden ? WidgetFaceModel.goldDeep.opacity(0.6) : Color.white.opacity(0.25))
                .frame(width: 1.5, height: clockSize * 1.15)
            Spacer()
            WidgetClock(model: model, zone: model.city2Zone, city: model.city2Label,
                        size: clockSize, labelSize: grown ? 11 : 10)
            Spacer()
        }
        // The larger clocks borrow a little of the side margins.
        .padding(.horizontal, grown ? -12 : 0)

        if let link {
            Link(destination: link) { row }
        } else {
            row
        }
    }
}

/// One city's time over its short name. A city where it's night sits back.
struct WidgetClock: View {
    let model: WidgetFaceModel
    let zone: String
    let city: String
    let size: CGFloat
    let labelSize: CGFloat

    var body: some View {
        VStack(spacing: 3) {
            Text(Self.time(model.uses12Hour ? "h:mm" : "HH:mm", zone: zone, at: model.date))
                .font(.system(size: size, weight: weight))
                // Every digit the same width, so the time doesn't shift as the minutes change.
                .monospacedDigit()
                // Never squeezed by the spacers around it (which a scalable text would be).
                .fixedSize()
                .foregroundColor(.white)
                .contentTransition(.identity)
            // In 12-hour time, AM or PM goes here: there's no room for it beside the digits.
            Text(model.uses12Hour ? "\(city.uppercased()) · \(Self.time("a", zone: zone, at: model.date))" : city.uppercased())
                .font(.system(size: labelSize, weight: .semibold))
                .foregroundColor(.white.opacity(0.6))
                .tracking(3)
        }
        .opacity(Self.isDaytime(zone: zone, at: model.date) ? 1.0 : 0.55)
    }

    private var weight: Font.Weight {
        switch model.fontWeight {
        case "thin":    return .thin
        case "regular": return .regular
        default:        return .light
        }
    }

    private static let formatterCache = OSAllocatedUnfairLock<[String: DateFormatter]>(initialState: [:])

    static func time(_ format: String, zone: String, at date: Date) -> String {
        let key = "\(format)|\(zone)"
        return formatterCache.withLock { cache in
            let f: DateFormatter
            if let existing = cache[key] {
                f = existing
            } else {
                f = DateFormatter()
                f.locale = Locale(identifier: "en_US_POSIX")   // "AM"/"PM" whatever the Mac's language
                f.dateFormat = format
                f.timeZone = TimeZone(identifier: zone)
                cache[key] = f
            }
            return f.string(from: date)
        }
    }

    /// True when it's daytime (07:00–18:59) in the given zone.
    static func isDaytime(zone: String, at date: Date) -> Bool {
        var cal = Calendar.current
        cal.timeZone = TimeZone(identifier: zone) ?? .current
        let hour = cal.component(.hour, from: date)
        return hour >= 7 && hour < 19
    }
}

/// The song's title over its artist.
struct WidgetSongText: View {
    let model: WidgetFaceModel
    /// Where a click leads; nil leaves the text inert.
    var link: URL?
    var alignment: HorizontalAlignment = .leading
    var titleSize: CGFloat = 11
    var artistSize: CGFloat = 10

    var body: some View {
        let text = VStack(alignment: alignment, spacing: 2) {
            if model.isGolden {
                HStack(spacing: 4) {
                    if model.showsTrophy, !model.isRed {   // Mar Mejía's songs: just the red, no icon
                        Image(systemName: "trophy.fill")
                            .font(.system(size: titleSize - 1, weight: .semibold))
                    }
                    Text(model.title)
                        .font(.system(size: titleSize, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(LinearGradient(colors: model.isRed
                                                    ? [WidgetFaceModel.redLight, WidgetFaceModel.redDeep]
                                                    : [WidgetFaceModel.goldLight, WidgetFaceModel.goldDeep],
                                                startPoint: .top, endPoint: .bottom))
            } else {
                Text(model.title)
                    .font(.system(size: titleSize, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
            }
            if !model.artist.isEmpty {
                Text(model.artist)
                    .font(.system(size: artistSize))
                    .foregroundColor(.white.opacity(0.66))
                    .lineLimit(1)
            }
        }
        if let link {
            Link(destination: link) { text }
        } else {
            text
        }
    }
}

/// What lies behind a face: the custom picture (if chosen in Settings), which wins and can
/// be panned to show the part you want; otherwise the album cover, centered; otherwise a
/// dark gradient.
struct WidgetFaceBackdrop: View {
    let model: WidgetFaceModel

    var body: some View {
        if let baked = model.bakedBackdrop {
            Image(nsImage: baked)
                .resizable()
                .scaledToFill()
        } else if let bg = model.customBackground {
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


/// A soft gold light coming in from the widget's edges for a highlighted song — no hard line,
/// the same idea as the screen saver's `GoldHaloView`: a wide amber glow with a paler, tighter
/// glow right at the edge for the shine. (The shape is a parameter only so previews outside a
/// widget, where `ContainerRelativeShape` is a plain rectangle, can pass the real corners.)
struct WidgetGoldEdge<S: InsettableShape>: View {
    var shape: S
    /// Red instead of gold (Mar Mejía's songs).
    var red = false

    private var amber: Color { red ? Color(red: 0.90, green: 0.18, blue: 0.26) : Color(red: 0.95, green: 0.65, blue: 0.22) }
    private var pale: Color { red ? Color(red: 1.0, green: 0.62, blue: 0.62) : Color(red: 1.0, green: 0.88, blue: 0.6) }

    var body: some View {
        ZStack {
            shape.strokeBorder(amber, lineWidth: 9)
                .blur(radius: 9)
                .opacity(0.6)
            shape.strokeBorder(pale, lineWidth: 2.5)
                .blur(radius: 3)
                .opacity(0.45)
        }
        .clipShape(shape)
        .allowsHitTesting(false)
    }
}

extension WidgetGoldEdge where S == ContainerRelativeShape {
    init(red: Bool = false) { self.init(shape: ContainerRelativeShape(), red: red) }
}
