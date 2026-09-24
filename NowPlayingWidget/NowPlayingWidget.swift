import WidgetKit
import SwiftUI
import AppIntents
import ImageIO

// MARK: - Constants

private let groupID    = "88C626N4HN.samuel.NowPlaying"

// MARK: - Playback button intents

private func postNotification(_ name: String) {
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        CFNotificationName(name as CFString),
        nil, nil, true
    )
}

struct TogglePlayPauseIntent: AppIntent {
    static var title: LocalizedStringResource = "Toggle Play/Pause"
    func perform() async throws -> some IntentResult {
        // Flip the icon right here: WidgetKit refreshes the widget as soon as this returns,
        // well before the app has heard about the tap, so without this that refresh would
        // still show the old icon. The app confirms against the real player state after.
        if let d = UserDefaults(suiteName: groupID) {
            d.set(!d.bool(forKey: "isPlaying"), forKey: "isPlaying")
        }
        postNotification("com.samuel.nowplaying.playpause")
        return .result()
    }
}

struct NextTrackIntent: AppIntent {
    static var title: LocalizedStringResource = "Next Track"
    func perform() async throws -> some IntentResult { postNotification("com.samuel.nowplaying.next"); return .result() }
}

struct PreviousTrackIntent: AppIntent {
    static var title: LocalizedStringResource = "Previous Track"
    func perform() async throws -> some IntentResult { postNotification("com.samuel.nowplaying.previous"); return .result() }
}

// MARK: - Entry

struct NowPlayingEntry: TimelineEntry {
    let date: Date
    let title: String
    let artist: String
    let album: String
    let isPlaying: Bool
    let artwork: NSImage?
    let customBackground: NSImage?
    let backgroundBlur: Double
    let backgroundPosX: Double   // 0 = left, 0.5 = center, 1 = right
    let backgroundPosY: Double   // 0 = top,  0.5 = center, 1 = bottom
    let fontSize: Double
    let fontWeight: String
    let city1Label: String
    let city1Zone: String
    let city2Label: String
    let city2Zone: String
}

// MARK: - Provider

struct NowPlayingProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingEntry {
        NowPlayingEntry(date: .now, title: "Song Title", artist: "Artist Name", album: "Album",
                        isPlaying: true, artwork: nil,
                        customBackground: nil, backgroundBlur: 30,
                        backgroundPosX: 0.5, backgroundPosY: 0.5,
                        fontSize: 46, fontWeight: "light",
                        city1Label: "BER", city1Zone: "Europe/Berlin",
                        city2Label: "MDE", city2Zone: "America/Bogota")
    }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        completion(loadShared().entry(for: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        let now = Date()
        let minuteStart = Calendar.current.dateInterval(of: .minute, for: now)!.start
        // Read defaults and decode the artwork/background images ONCE, then stamp each minute's
        // date onto that shared data. Decoding the (often >1 MB) cover per entry is what made the
        // widget crawl to update; the images don't change across the hours anyway.
        let shared = loadShared()
        // One per-minute entry for the next half hour. WidgetKit renders and stores every
        // entry (with its background image) on each rebuild, at roughly 10 ms apiece — with
        // 120 entries every song change or button tap took ~1.2 s to show, and back-to-back
        // rebuilds queued behind each other. 30 keeps a rebuild near 0.3 s, and still leaves
        // 10 minutes of runway for the clock if the scheduled rebuild is briefly throttled.
        // Track/cover freshness comes from MusicPoller reloading on song change, which also
        // re-bases the clock to "now".
        let runwayMinutes = 30
        let entries = (0..<runwayMinutes).map { min in
            shared.entry(for: Calendar.current.date(byAdding: .minute, value: min, to: minuteStart)!)
        }
        let reload = Calendar.current.date(byAdding: .minute, value: runwayMinutes - 10, to: minuteStart)!
        completion(Timeline(entries: entries, policy: .after(reload)))
    }

    /// Everything the widget needs for one refresh, loaded a single time. `entry(for:)` then
    /// produces a per-minute entry by varying only the date.
    private struct SharedState {
        let title, artist, album: String
        let isPlaying: Bool
        let artwork, customBackground: NSImage?
        let backgroundBlur, backgroundPosX, backgroundPosY, fontSize: Double
        let fontWeight, city1Label, city1Zone, city2Label, city2Zone: String

        func entry(for date: Date) -> NowPlayingEntry {
            NowPlayingEntry(
                date: date, title: title, artist: artist, album: album,
                isPlaying: isPlaying, artwork: artwork,
                customBackground: customBackground, backgroundBlur: backgroundBlur,
                backgroundPosX: backgroundPosX, backgroundPosY: backgroundPosY,
                fontSize: fontSize, fontWeight: fontWeight,
                city1Label: city1Label, city1Zone: city1Zone,
                city2Label: city2Label, city2Zone: city2Zone)
        }
    }

    /// Decodes the image at `url` at no more than `maxEdge` pixels per side. ImageIO decodes
    /// straight to the target size instead of inflating the full image first — the widget only
    /// shows these as a small blurred background, and blurring a full-size photo for every
    /// timeline entry is what made refreshes slow (and risked the memory limit).
    private func decodeSmall(_ url: URL, maxEdge: Int) -> NSImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private func loadShared() -> SharedState {
        let d = UserDefaults(suiteName: groupID)
        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
        // Trust the saved track only while the main app is alive to keep it honest. The app
        // heartbeats at least once a minute; if the last beat is old — say after a reboot, before
        // the app has launched — the track data in the group is from a previous session, and
        // showing it would mean "now playing" a song that isn't. Clock only, no stale media.
        let heartbeat = d?.double(forKey: "appHeartbeat") ?? 0
        let appAlive = Date().timeIntervalSince1970 - heartbeat < 300
        let title = appAlive ? (d?.string(forKey: "trackTitle") ?? "") : ""
        let blur = (d?.object(forKey: "backgroundBlur") as? Double) ?? 30
        // Under a strong blur a smaller image looks identical, and it's far less work to blur
        // on every redraw. Only a lightly blurred background needs the full-size decode.
        let heavyBlur = blur >= 10
        // Custom background picture chosen in Settings (overrides the album cover when present).
        let customBackground: NSImage? = container
            .flatMap { decodeSmall($0.appendingPathComponent("background.jpg"), maxEdge: heavyBlur ? 400 : 1000) }
        // The cover is only ever shown as the background, so when the custom picture is in
        // use there's no reason to decode it at all. Note it is deliberately NOT tied to
        // `title`: the last song's cover should stay as the background even when nothing is
        // playing (including after a reboot) — only the title/buttons row goes away.
        let artwork: NSImage? = customBackground != nil ? nil : container
            .flatMap { decodeSmall($0.appendingPathComponent("artwork.jpg"), maxEdge: heavyBlur ? 400 : 800) }
        let size = d?.double(forKey: "clockFontSize") ?? 0
        return SharedState(
            title:   title,
            artist:  appAlive ? (d?.string(forKey: "trackArtist") ?? "") : "",
            album:   appAlive ? (d?.string(forKey: "trackAlbum")  ?? "") : "",
            isPlaying: appAlive && (d?.bool(forKey: "isPlaying") ?? false),
            artwork: artwork, customBackground: customBackground,
            backgroundBlur: blur,
            backgroundPosX: (d?.object(forKey: "backgroundPosX") as? Double) ?? 0.5,
            backgroundPosY: (d?.object(forKey: "backgroundPosY") as? Double) ?? 0.5,
            fontSize:   size == 0 ? 46 : size,
            fontWeight: d?.string(forKey: "clockFontWeight") ?? "light",
            city1Label: d?.string(forKey: "city1Label") ?? "BER",
            city1Zone:  d?.string(forKey: "city1Zone")  ?? "Europe/Berlin",
            city2Label: d?.string(forKey: "city2Label") ?? "MDE",
            city2Zone:  d?.string(forKey: "city2Zone")  ?? "America/Bogota")
    }
}

// MARK: - View

struct NowPlayingWidgetView: View {
    let entry: NowPlayingEntry

    private func time(zone: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        f.timeZone = TimeZone(identifier: zone)
        return f.string(from: entry.date)
    }

    private var isPlaying: Bool { !entry.title.isEmpty }

    private func clockWeight() -> Font.Weight {
        switch entry.fontWeight {
        case "thin":    return .thin
        case "regular": return .regular
        default:        return .light
        }
    }

    /// True when it's daytime (07:00–18:59) in the given zone for this entry.
    private func isDaytime(zone: String) -> Bool {
        var cal = Calendar.current
        cal.timeZone = TimeZone(identifier: zone) ?? .current
        let hour = cal.component(.hour, from: entry.date)
        return hour >= 7 && hour < 19
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Link(destination: URL(string: "nowplaying://settings")!) {
                HStack(spacing: 0) {
                    Spacer()
                    clockBlock(time: time(zone: entry.city1Zone), city: entry.city1Label,
                               day: isDaytime(zone: entry.city1Zone))
                    Spacer()
                    secondsLine
                    Spacer()
                    clockBlock(time: time(zone: entry.city2Zone), city: entry.city2Label,
                               day: isDaytime(zone: entry.city2Zone))
                    Spacer()
                }
            }
            Spacer()

            if isPlaying {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        if !entry.artist.isEmpty {
                            Text(entry.artist)
                                .font(.system(size: 10))
                                .foregroundColor(.white.opacity(0.5))
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    HStack(spacing: 20) {
                        Button(intent: PreviousTrackIntent()) {
                            Image(systemName: "backward.fill")
                                .font(.system(size: 11))
                                .foregroundColor(.white.opacity(0.8))
                        }
                        .buttonStyle(.plain)
                        Button(intent: TogglePlayPauseIntent()) {
                            Image(systemName: entry.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 15))
                                .foregroundColor(.white)
                        }
                        .buttonStyle(.plain)
                        Button(intent: NextTrackIntent()) {
                            Image(systemName: "forward.fill")
                                .font(.system(size: 11))
                                .foregroundColor(.white.opacity(0.8))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 14)
            } else {
                Spacer().frame(height: 14)
            }
        }
        .padding(.top, 16)
        .containerBackground(for: .widget) {
            backgroundView
        }
    }

    @ViewBuilder
    private var backgroundView: some View {
        // Custom picture (if chosen in Settings) wins, and can be panned to show the part you
        // want; otherwise the album cover, centered as before.
        if let bg = entry.customBackground {
            PositionedImage(image: bg, posX: entry.backgroundPosX, posY: entry.backgroundPosY)
                .blur(radius: entry.backgroundBlur)
                .brightness(-0.38)
                .saturation(1.5)
        } else if let art = entry.artwork {
            Image(nsImage: art)
                .resizable()
                .scaledToFill()
                .scaleEffect(1.2)
                .blur(radius: entry.backgroundBlur)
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

    /// The divider between the two clocks. Deliberately static: it used to be a live-filling
    /// seconds indicator (ProgressView(timerInterval:)), but that made NotificationCenter and
    /// WindowServer redraw the widget continuously and drained the battery.
    private var secondsLine: some View {
        Capsule()
            .fill(Color.white.opacity(0.25))
            .frame(width: 1.5, height: entry.fontSize * 1.15)
    }

    private func clockBlock(time: String, city: String, day: Bool) -> some View {
        VStack(spacing: 3) {
            Text(time)
                .font(.system(size: entry.fontSize, weight: clockWeight()))
                .foregroundColor(.white)
                .contentTransition(.identity)
            Text(city.uppercased())
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(.white.opacity(0.4))
                .tracking(3)
        }
        .opacity(day ? 1.0 : 0.55)
    }
}

// MARK: - Positioned background image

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

// MARK: - Widget

struct NowPlayingWidget: Widget {
    let kind = "NowPlayingWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(entry: entry)
        }
        .configurationDisplayName("Now Playing")
        .description("What's playing in Apple Music or Spotify, with two world clocks")
        .supportedFamilies([.systemMedium])
    }
}
