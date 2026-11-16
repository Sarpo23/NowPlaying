import WidgetKit
import SwiftUI
import AppIntents
import ImageIO

// MARK: - Constants

private let groupID = WidgetFaceModel.groupID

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
    /// What the widget shows (see WidgetFace.swift); `face.date` is this entry's minute.
    var face: WidgetFaceModel
    var date: Date { face.date }
}

// MARK: - Provider

struct NowPlayingProvider: TimelineProvider {
    func placeholder(in context: Context) -> NowPlayingEntry {
        NowPlayingEntry(face: WidgetFaceModel(
            date: .now, title: "Song Title", artist: "Artist Name", isPlaying: true,
            artwork: nil, cover: nil, customBackground: nil, backgroundBlur: 30,
            backgroundPosX: 0.5, backgroundPosY: 0.5,
            fontSize: 46, fontWeight: "light",
            city1Label: "BER", city1Zone: "Europe/Berlin",
            city2Label: "MDE", city2Zone: "America/Bogota",
            growsWhenIdle: true, uses12Hour: false))
    }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        completion(NowPlayingEntry(face: loadShared(at: .now, family: context.family)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        let now = Date()
        let minuteStart = Calendar.current.dateInterval(of: .minute, for: now)!.start
        // Read defaults and decode the artwork/background images ONCE, then stamp each minute's
        // date onto that shared data. Decoding the (often >1 MB) cover per entry is what made the
        // widget crawl to update; the images don't change across the hours anyway.
        let shared = loadShared(at: minuteStart, family: context.family)
        let defaults = UserDefaults(suiteName: groupID)
        // One per-minute entry for the next half hour. WidgetKit renders and stores every
        // entry (with its background image) on each rebuild, at roughly 10 ms apiece — with
        // 120 entries every song change or button tap took ~1.2 s to show, and back-to-back
        // rebuilds queued behind each other. 30 keeps a rebuild near 0.3 s, and still leaves
        // 10 minutes of runway for the clock if the scheduled rebuild is briefly throttled.
        // Track/cover freshness comes from MusicPoller reloading on song change, which also
        // re-bases the clock to "now".
        let runwayMinutes = 30
        let entries = (0..<runwayMinutes).map { min in
            var face = shared
            face.date = Calendar.current.date(byAdding: .minute, value: min, to: minuteStart)!
            // Checked per minute, so a song paused long enough leaves the widget (and the
            // clocks grow) right on time, without the app having to say so.
            if WidgetFaceModel.songIsIdle(at: face.date, in: defaults) {
                face.title = ""
                face.artist = ""
            }
            return NowPlayingEntry(face: face)
        }
        let reload = Calendar.current.date(byAdding: .minute, value: runwayMinutes - 10, to: minuteStart)!
        completion(Timeline(entries: entries, policy: .after(reload)))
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

    /// Everything the widget needs for one refresh, loaded a single time; the timeline then
    /// varies only the date.
    private func loadShared(at date: Date, family: WidgetFamily) -> WidgetFaceModel {
        let d = UserDefaults(suiteName: groupID)
        let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
        // Trust the saved track only while the main app is alive to keep it honest. The app
        // heartbeats at least once a minute; if the last beat is old — say after a reboot, before
        // the app has launched — the track data in the group is from a previous session, and
        // showing it would mean "now playing" a song that isn't. Clock only, no stale media.
        let heartbeat = d?.double(forKey: "appHeartbeat") ?? 0
        let appAlive = Date().timeIntervalSince1970 - heartbeat < 300
        let blur = (d?.object(forKey: "backgroundBlur") as? Double) ?? 30
        // Under a strong blur a smaller image looks identical, and it's far less work to blur
        // on every redraw. Only a lightly blurred background needs the full-size decode.
        let heavyBlur = blur >= 10
        // Custom background picture chosen in Settings (overrides the album cover when present).
        let customBackground: NSImage? = container
            .flatMap { decodeSmall($0.appendingPathComponent("background.jpg"), maxEdge: heavyBlur ? 400 : 1000) }
        // The cover is only ever shown as the background, so when the custom picture is in
        // use there's no reason to decode it at all. Note it is deliberately NOT tied to the
        // title: the last song's cover should stay as the background even when nothing is
        // playing (including after a reboot) — only the title/buttons row goes away.
        let artwork: NSImage? = customBackground != nil ? nil : container
            .flatMap { decodeSmall($0.appendingPathComponent("artwork.jpg"), maxEdge: heavyBlur ? 400 : 800) }
        // Only the large face shows the cover as a picture; the others never pay for it.
        let cover: NSImage? = family == .systemLarge
            ? container.flatMap { decodeSmall($0.appendingPathComponent("artwork.jpg"), maxEdge: 320) } : nil
        let size = d?.double(forKey: "clockFontSize") ?? 0
        return WidgetFaceModel(
            date: date,
            title:  appAlive ? (d?.string(forKey: "trackTitle") ?? "") : "",
            artist: appAlive ? (d?.string(forKey: "trackArtist") ?? "") : "",
            isPlaying: appAlive && (d?.bool(forKey: "isPlaying") ?? false),
            artwork: artwork, cover: cover, customBackground: customBackground,
            backgroundBlur: blur,
            backgroundPosX: (d?.object(forKey: "backgroundPosX") as? Double) ?? 0.5,
            backgroundPosY: (d?.object(forKey: "backgroundPosY") as? Double) ?? 0.5,
            fontSize:   size == 0 ? 46 : size,
            fontWeight: d?.string(forKey: "clockFontWeight") ?? "light",
            city1Label: d?.string(forKey: "city1Label") ?? "BER",
            city1Zone:  d?.string(forKey: "city1Zone")  ?? "Europe/Berlin",
            city2Label: d?.string(forKey: "city2Label") ?? "MDE",
            city2Zone:  d?.string(forKey: "city2Zone")  ?? "America/Bogota",
            growsWhenIdle: (d?.object(forKey: WidgetFaceModel.growsWhenIdleKey) as? Bool) ?? true,
            uses12Hour: d?.bool(forKey: WidgetFaceModel.uses12HourKey) ?? false)
    }
}

// MARK: - View

/// The face for the widget's size (WidgetFace.swift) with working buttons, over its backdrop.
/// A click on the clocks opens the app's Settings; one on the song brings up the player it's
/// playing in. (The small size takes one destination for the whole widget: Settings.)
struct NowPlayingWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: NowPlayingEntry

    private static let settings = URL(string: "nowplaying://settings")
    private static let player = URL(string: "nowplaying://player")

    var body: some View {
        face
            .containerBackground(for: .widget) {
                WidgetFaceBackdrop(model: entry.face)
            }
    }

    @ViewBuilder
    private var face: some View {
        switch family {
        case .systemSmall:
            WidgetFaceSmall(model: entry.face, control: control)
                .widgetURL(Self.settings)
        case .systemLarge:
            WidgetFaceLarge(model: entry.face, clocksLink: Self.settings, songLink: Self.player, control: control)
        default:
            WidgetFace(model: entry.face, clocksLink: Self.settings, songLink: Self.player, control: control)
        }
    }

    @ViewBuilder
    private func control(_ kind: WidgetControl, _ icon: WidgetControlIcon) -> some View {
        switch kind {
        case .previous:  Button(intent: PreviousTrackIntent()) { icon }.buttonStyle(.plain)
        case .playPause: Button(intent: TogglePlayPauseIntent()) { icon }.buttonStyle(.plain)
        case .next:      Button(intent: NextTrackIntent()) { icon }.buttonStyle(.plain)
        }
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
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}
