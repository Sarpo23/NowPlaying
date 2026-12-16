import WidgetKit
import SwiftUI
import AppIntents
import CoreImage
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

    /// Colour management off so `kCIInputBrightnessKey: -0.38` operates in display/sRGB space,
    /// matching SwiftUI's `.brightness(-0.38)` in SettingsView instead of crushing dark covers.
    private static let backdropContext = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        let now = Date()
        var face = loadShared(at: now, family: context.family)
        if WidgetFaceModel.songIsIdle(at: now, in: UserDefaults(suiteName: groupID)) {
            face.title = ""
            face.artist = ""
            face.cover = nil
            face.isGolden = false
            face.showsTrophy = false
        }
        completion(NowPlayingEntry(face: face))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        let now = Date()
        let minuteStart = Calendar.current.dateInterval(of: .minute, for: now)!.start
        // Read defaults and pre-bake the backdrop ONCE, then stamp each minute's date onto
        // that shared model.
        let shared = loadShared(at: minuteStart, family: context.family)
        let defaults = UserDefaults(suiteName: groupID)
        let isPlaying = defaults?.bool(forKey: "isPlaying") ?? false
        let pausedSince = defaults?.double(forKey: "pausedSince") ?? 0
        let idleSeconds = Double({ let m = defaults?.integer(forKey: "idleMinutes") ?? 0; return m > 0 ? m : 30 }()) * 60
        let runwayMinutes = 30
        let entries = (0..<runwayMinutes).map { min in
            var face = shared
            face.date = Calendar.current.date(byAdding: .minute, value: min, to: minuteStart)!
            // Checked per minute, so a song paused long enough leaves the widget (and the
            // clocks grow) right on time, without the app having to say so.
            if !isPlaying, pausedSince > 0, face.date.timeIntervalSince1970 - pausedSince >= idleSeconds {
                face.title = ""
                face.artist = ""
                face.cover = nil
                face.isGolden = false
                face.showsTrophy = false
            }
            return NowPlayingEntry(face: face)
        }
        let reload = Calendar.current.date(byAdding: .minute, value: runwayMinutes - 10, to: minuteStart)!
        completion(Timeline(entries: entries, policy: .after(reload)))
    }

    /// Decodes the image at `url` at no more than `maxEdge` pixels per side.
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

    private func familyPointSize(_ family: WidgetFamily) -> CGSize {
        switch family {
        case .systemSmall: return CGSize(width: 170, height: 170)
        case .systemLarge: return CGSize(width: 344, height: 354)
        default:           return CGSize(width: 344, height: 164)
        }
    }

    /// Pre-bakes the cropped, positioned, blurred, darkened, saturated backdrop once per
    /// timeline rebuild so WidgetKit archives a flat image instead of 30 live `.blur` trees.
    private func bakeBackdrop(from url: URL, isCustom: Bool, family: WidgetFamily,
                              blur: Double, posX: Double, posY: Double) -> NSImage? {
        guard let source = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]),
              source.extent.width > 0, source.extent.height > 0 else { return nil }
        let points = familyPointSize(family)
        let pixelScale: CGFloat = blur >= 10 ? 1.0 : 2.0
        let targetW = (points.width * pixelScale).rounded()
        let targetH = (points.height * pixelScale).rounded()
        let imgW = source.extent.width
        let imgH = source.extent.height
        let zoom: CGFloat = isCustom ? 1.15 : 1.2
        let scale = max(targetW / imgW, targetH / imgH) * zoom
        let scaledW = imgW * scale
        let scaledH = imgH * scale

        let offsetX: CGFloat
        let offsetY: CGFloat
        if isCustom {
            let margin: CGFloat = 60 * pixelScale
            func axisOffset(span: CGFloat, pos: Double) -> CGFloat {
                guard span > 0 else { return 0 }
                let usable = span - 2 * margin
                if usable <= 0 { return -span / 2 }
                return -(margin + usable * CGFloat(pos))
            }
            offsetX = axisOffset(span: scaledW - targetW, pos: posX)
            // Core Image y=0 is bottom, while SwiftUI posY=0 is top.
            offsetY = axisOffset(span: scaledH - targetH, pos: 1 - posY)
        } else {
            offsetX = -(scaledW - targetW) / 2
            offsetY = -(scaledH - targetH) / 2
        }

        let targetRect = CGRect(x: 0, y: 0, width: targetW, height: targetH)
        var img = source
            .transformed(by: CGAffineTransform(translationX: -source.extent.minX, y: -source.extent.minY)
                .concatenating(CGAffineTransform(scaleX: scale, y: scale))
                .concatenating(CGAffineTransform(translationX: offsetX, y: offsetY)))
        if blur > 0 {
            img = img.clampedToExtent().applyingGaussianBlur(sigma: blur * pixelScale)
        }
        img = img.applyingFilter("CIColorControls", parameters: [
            kCIInputBrightnessKey: -0.38,
            kCIInputSaturationKey: 1.5,
        ])
        guard let cg = Self.backdropContext.createCGImage(img, from: targetRect) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: points.width, height: points.height))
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
        let title = appAlive ? (d?.string(forKey: "trackTitle") ?? "") : ""
        let artist = appAlive ? (d?.string(forKey: "trackArtist") ?? "") : ""
        let isPlaying = appAlive && (d?.bool(forKey: "isPlaying") ?? false)
        let alreadyIdle = WidgetFaceModel.songIsIdle(at: date, in: d)
        let largeFullCover = d?.bool(forKey: WidgetFaceModel.largeFullCoverKey) ?? false
        let blur = (d?.object(forKey: "backgroundBlur") as? Double) ?? 30
        let posX = (d?.object(forKey: "backgroundPosX") as? Double) ?? 0.5
        let posY = (d?.object(forKey: "backgroundPosY") as? Double) ?? 0.5
        let bgURL = container?.appendingPathComponent("background.jpg")
        let artURL = container?.appendingPathComponent("artwork.jpg")
        // Only the large face shows the sharp cover, and only when a song is actually active.
        let cover: NSImage? = (family == .systemLarge && !title.isEmpty && !alreadyIdle)
            ? artURL.flatMap { decodeSmall($0, maxEdge: 640) } : nil
        // Pre-bake the backdrop once (custom picture wins over album cover). Skip when the large
        // full-cover layout is playing: every entry in the timeline uses `cover` directly.
        let skipBackdrop = family == .systemLarge && largeFullCover && isPlaying && cover != nil
        let bakedBackdrop: NSImage?
        if skipBackdrop {
            bakedBackdrop = nil
        } else if let bgURL, FileManager.default.fileExists(atPath: bgURL.path),
           let baked = bakeBackdrop(from: bgURL, isCustom: true, family: family, blur: blur, posX: posX, posY: posY) {
            bakedBackdrop = baked
        } else if let artURL, FileManager.default.fileExists(atPath: artURL.path),
                  let baked = bakeBackdrop(from: artURL, isCustom: false, family: family, blur: blur, posX: posX, posY: posY) {
            bakedBackdrop = baked
        } else {
            bakedBackdrop = nil
        }
        let size = d?.double(forKey: "clockFontSize") ?? 0
        return WidgetFaceModel(
            date: date,
            title: title,
            artist: artist,
            isPlaying: isPlaying,
            artwork: nil, cover: cover, customBackground: nil,
            bakedBackdrop: bakedBackdrop,
            backgroundBlur: blur,
            backgroundPosX: posX,
            backgroundPosY: posY,
            fontSize:   size == 0 ? 46 : size,
            fontWeight: d?.string(forKey: "clockFontWeight") ?? "light",
            city1Label: d?.string(forKey: "city1Label") ?? "BER",
            city1Zone:  d?.string(forKey: "city1Zone")  ?? "Europe/Berlin",
            city2Label: d?.string(forKey: "city2Label") ?? "MDE",
            city2Zone:  d?.string(forKey: "city2Zone")  ?? "America/Bogota",
            growsWhenIdle: (d?.object(forKey: WidgetFaceModel.growsWhenIdleKey) as? Bool) ?? true,
            uses12Hour: d?.bool(forKey: WidgetFaceModel.uses12HourKey) ?? false,
            // Gold whenever the song is on the widget, playing or paused (the user asked for it
            // paused too).
            isGolden: !title.isEmpty && (d?.bool(forKey: "trackGolden") ?? false),
            showsTrophy: d?.bool(forKey: "trackTrophy") ?? false,
            isRed: !title.isEmpty && (d?.bool(forKey: "trackRed") ?? false),
            largeFullCover: d?.bool(forKey: WidgetFaceModel.largeFullCoverKey) ?? false)
    }
}

// MARK: - View

/// The face for the widget's size (WidgetFace.swift) with working buttons, over its backdrop.
/// A click on the clocks opens the app's Settings; one on the song brings up the player it's
/// playing in. (The small size takes one destination for the whole widget: Settings.)
struct NowPlayingWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetContentMargins) private var margins
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.showsWidgetContainerBackground) private var showsBackground
    let entry: NowPlayingEntry

    private static let settings = URL(string: "nowplaying://settings")
    private static let player = URL(string: "nowplaying://player")

    var body: some View {
        face
            .padding(margins)
            // The gold glow lives in the container background, so it fades out with it when
            // macOS makes desktop widgets see-through (an app in front) — the user doesn't want
            // it then — and shows while the desktop is in front. The backdrop is laid over a
            // widget-sized `Color.clear`, so a cover filling past the edges can't make the
            // glow's frame bigger than the widget (that left it thinner at the top and bottom).
            .containerBackground(for: .widget) {
                Color.clear
                    .overlay {
                        if family == .systemLarge, entry.face.largeFullCover, entry.face.hasSong,
                           let cover = entry.face.cover {
                            WidgetLargeCoverBackdrop(cover: cover)
                        } else {
                            WidgetFaceBackdrop(model: entry.face)
                                .overlay {
                                    if family == .systemLarge, entry.face.hasSong { WidgetLargeClockShade() }
                                }
                        }
                    }
                    .clipped()
                    .overlay {
                        if entry.face.isGolden { WidgetGoldEdge(red: entry.face.isRed) }
                    }
            }
    }

    @ViewBuilder
    private var face: some View {
        switch family {
        case .systemSmall:
            WidgetFaceSmall(model: entry.face, control: control)
                .widgetURL(Self.settings)
        case .systemLarge:
            WidgetFaceLarge(model: entry.face, clocksLink: Self.settings, songLink: Self.player,
                            seeThrough: renderingMode != .fullColor || !showsBackground, control: control)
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
        // The view puts the usual margins back itself (`NowPlayingWidgetView`), so the gold
        // glow can span the whole widget.
        .contentMarginsDisabled()
    }
}
