import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Constants

private let groupID    = "group.samuel.NowPlaying"
private let darwinNote = "com.samuel.nowplaying.command"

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
    func perform() async throws -> some IntentResult { postNotification("com.samuel.nowplaying.playpause"); return .result() }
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
                        fontSize: 46, fontWeight: "light",
                        city1Label: "BER", city1Zone: "Europe/Berlin",
                        city2Label: "MDE", city2Zone: "America/Bogota")
    }

    func getSnapshot(in context: Context, completion: @escaping (NowPlayingEntry) -> Void) {
        completion(makeEntry(for: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NowPlayingEntry>) -> Void) {
        let now = Date()
        let minuteStart = Calendar.current.dateInterval(of: .minute, for: now)!.start
        let entries = (0..<62).map { min in
            makeEntry(for: Calendar.current.date(byAdding: .minute, value: min, to: minuteStart)!)
        }
        let reload = Calendar.current.date(byAdding: .hour, value: 1, to: now)!
        completion(Timeline(entries: entries, policy: .after(reload)))
    }

    private func makeEntry(for date: Date) -> NowPlayingEntry {
        let d = UserDefaults(suiteName: groupID)
        let title   = d?.string(forKey: "trackTitle")  ?? ""
        let artist  = d?.string(forKey: "trackArtist") ?? ""
        let album   = d?.string(forKey: "trackAlbum")  ?? ""
        let playing = d?.bool(forKey:   "isPlaying")   ?? false
        let artwork: NSImage? = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: groupID)
            .flatMap { NSImage(contentsOf: $0.appendingPathComponent("artwork.jpg")) }
        let size = d?.double(forKey: "clockFontSize") ?? 0
        return NowPlayingEntry(
            date: date, title: title, artist: artist, album: album,
            isPlaying: playing, artwork: artwork,
            fontSize:   size == 0 ? 46 : size,
            fontWeight: d?.string(forKey: "clockFontWeight") ?? "light",
            city1Label: d?.string(forKey: "city1Label") ?? "BER",
            city1Zone:  d?.string(forKey: "city1Zone")  ?? "Europe/Berlin",
            city2Label: d?.string(forKey: "city2Label") ?? "MDE",
            city2Zone:  d?.string(forKey: "city2Zone")  ?? "America/Bogota"
        )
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
                    Rectangle()
                        .fill(Color.white.opacity(0.15))
                        .frame(width: 1, height: entry.fontSize * 1.15)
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
            if let art = entry.artwork {
                Image(nsImage: art)
                    .resizable()
                    .scaledToFill()
                    .scaleEffect(1.2)
                    .blur(radius: 30)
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

// MARK: - Widget

struct NowPlayingWidget: Widget {
    let kind = "NowPlayingWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: NowPlayingProvider()) { entry in
            NowPlayingWidgetView(entry: entry)
        }
        .configurationDisplayName("Now Playing")
        .description("Apple Music · BER & MDE")
        .supportedFamilies([.systemMedium])
    }
}
