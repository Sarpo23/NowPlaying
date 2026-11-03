import SwiftUI
import WidgetKit
import AppKit
import ImageIO
import UniformTypeIdentifiers

private struct CityOption: Identifiable {
    let id: String
    let name: String
    let zone: String
}

private let cityOptions: [CityOption] = [
    CityOption(id: "amsterdam",    name: "Amsterdam",     zone: "Europe/Amsterdam"),
    CityOption(id: "athens",       name: "Athens",        zone: "Europe/Athens"),
    CityOption(id: "bangkok",      name: "Bangkok",       zone: "Asia/Bangkok"),
    CityOption(id: "berlin",       name: "Berlin",        zone: "Europe/Berlin"),
    CityOption(id: "bogota",       name: "Bogotá",        zone: "America/Bogota"),
    CityOption(id: "buenosaires",  name: "Buenos Aires",  zone: "America/Argentina/Buenos_Aires"),
    CityOption(id: "cairo",        name: "Cairo",         zone: "Africa/Cairo"),
    CityOption(id: "chicago",      name: "Chicago",       zone: "America/Chicago"),
    CityOption(id: "delhi",        name: "Delhi",         zone: "Asia/Kolkata"),
    CityOption(id: "dubai",        name: "Dubai",         zone: "Asia/Dubai"),
    CityOption(id: "dublin",       name: "Dublin",        zone: "Europe/Dublin"),
    CityOption(id: "hongkong",     name: "Hong Kong",     zone: "Asia/Hong_Kong"),
    CityOption(id: "istanbul",     name: "Istanbul",      zone: "Europe/Istanbul"),
    CityOption(id: "jakarta",      name: "Jakarta",       zone: "Asia/Jakarta"),
    CityOption(id: "johannesburg", name: "Johannesburg",  zone: "Africa/Johannesburg"),
    CityOption(id: "lagos",        name: "Lagos",         zone: "Africa/Lagos"),
    CityOption(id: "lima",         name: "Lima",          zone: "America/Lima"),
    CityOption(id: "lisbon",       name: "Lisbon",        zone: "Europe/Lisbon"),
    CityOption(id: "london",       name: "London",        zone: "Europe/London"),
    CityOption(id: "losangeles",   name: "Los Angeles",   zone: "America/Los_Angeles"),
    CityOption(id: "madrid",       name: "Madrid",        zone: "Europe/Madrid"),
    CityOption(id: "mexicocity",   name: "Mexico City",   zone: "America/Mexico_City"),
    CityOption(id: "moscow",       name: "Moscow",        zone: "Europe/Moscow"),
    CityOption(id: "nairobi",      name: "Nairobi",       zone: "Africa/Nairobi"),
    CityOption(id: "newyork",      name: "New York",      zone: "America/New_York"),
    CityOption(id: "paris",        name: "Paris",         zone: "Europe/Paris"),
    CityOption(id: "rome",         name: "Rome",          zone: "Europe/Rome"),
    CityOption(id: "santiago",     name: "Santiago",      zone: "America/Santiago"),
    CityOption(id: "saopaulo",     name: "São Paulo",     zone: "America/Sao_Paulo"),
    CityOption(id: "seoul",        name: "Seoul",         zone: "Asia/Seoul"),
    CityOption(id: "shanghai",     name: "Shanghai",      zone: "Asia/Shanghai"),
    CityOption(id: "singapore",    name: "Singapore",     zone: "Asia/Singapore"),
    CityOption(id: "stockholm",    name: "Stockholm",     zone: "Europe/Stockholm"),
    CityOption(id: "sydney",       name: "Sydney",        zone: "Australia/Sydney"),
    CityOption(id: "taipei",       name: "Taipei",        zone: "Asia/Taipei"),
    CityOption(id: "tokyo",        name: "Tokyo",         zone: "Asia/Tokyo"),
    CityOption(id: "toronto",      name: "Toronto",       zone: "America/Toronto"),
    CityOption(id: "warsaw",       name: "Warsaw",        zone: "Europe/Warsaw"),
    CityOption(id: "zurich",       name: "Zurich",        zone: "Europe/Zurich"),
]

struct SettingsView: View {
    private static let groupID = "88C626N4HN.samuel.NowPlaying"
    private static let store = UserDefaults(suiteName: groupID)!

    /// File in the shared App Group container where the chosen background picture lives.
    private static var backgroundURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: groupID)?
            .appendingPathComponent("background.jpg")
    }

    @State private var fontSize: Double
    @State private var fontWeight: String
    @State private var city1Label: String
    @State private var city1Zone: String
    @State private var city2Label: String
    @State private var city2Zone: String
    @State private var backgroundBlur: Double
    @State private var backgroundImage: NSImage?
    @State private var backgroundPosX: Double
    @State private var backgroundPosY: Double
    @State private var lockScreenPlayer: Bool
    @State private var lockScreenWallpaper: Bool
    @State private var wallPlaylist: String
    @State private var wallSource: String

    init() {
        let d = SettingsView.store
        let size = d.double(forKey: "clockFontSize")
        _fontSize   = State(wrappedValue: size == 0 ? 46 : size)
        _fontWeight = State(wrappedValue: d.string(forKey: "clockFontWeight") ?? "light")
        _city1Label = State(wrappedValue: d.string(forKey: "city1Label") ?? "BER")
        _city1Zone  = State(wrappedValue: d.string(forKey: "city1Zone")  ?? "Europe/Berlin")
        _city2Label = State(wrappedValue: d.string(forKey: "city2Label") ?? "MDE")
        _city2Zone  = State(wrappedValue: d.string(forKey: "city2Zone")  ?? "America/Bogota")
        _backgroundBlur = State(wrappedValue: (d.object(forKey: "backgroundBlur") as? Double) ?? 30)
        _backgroundImage = State(wrappedValue: SettingsView.backgroundURL.flatMap { NSImage(contentsOf: $0) })
        _backgroundPosX = State(wrappedValue: (d.object(forKey: "backgroundPosX") as? Double) ?? 0.5)
        _backgroundPosY = State(wrappedValue: (d.object(forKey: "backgroundPosY") as? Double) ?? 0.5)
        _lockScreenPlayer = State(wrappedValue: (d.object(forKey: LockScreenPlayer.enabledKey) as? Bool) ?? true)
        _lockScreenWallpaper = State(wrappedValue: (d.object(forKey: LockScreenPlayer.wallpaperEnabledKey) as? Bool) ?? true)
        _wallPlaylist = State(wrappedValue: ScreenSaverBridge.wallPlaylist)
        _wallSource = State(wrappedValue: ScreenSaverBridge.wallSource.rawValue)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Live preview
            TimelineView(.periodic(from: .now, by: 30)) { ctx in
                HStack(spacing: 0) {
                    Spacer()
                    clockBlock(time: formatted(ctx.date, zone: city1Zone), label: city1Label,
                               day: isDaytime(ctx.date, zone: city1Zone))
                    Spacer()
                    secondsLine(height: 38)
                    Spacer()
                    clockBlock(time: formatted(ctx.date, zone: city2Zone), label: city2Label,
                               day: isDaytime(ctx.date, zone: city2Zone))
                    Spacer()
                }
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
                .background {
                    if let bg = backgroundImage {
                        PositionedImage(image: bg, posX: backgroundPosX, posY: backgroundPosY)
                            .blur(radius: backgroundBlur)
                            .brightness(-0.38)
                            .saturation(1.5)
                    } else {
                        Rectangle().fill(.ultraThinMaterial)
                    }
                }
                .clipped()
            }

            Divider()

            Form {
                Section("Font") {
                    HStack {
                        Slider(value: $fontSize, in: 28...60, step: 1)
                            .onChange(of: fontSize) { _, _ in save() }
                        Text("\(Int(fontSize)) pt")
                            .foregroundStyle(.secondary)
                            .frame(width: 46, alignment: .trailing)
                            .monospacedDigit()
                    }

                    Picker("Weight", selection: $fontWeight) {
                        Text("Thin").tag("thin")
                        Text("Light").tag("light")
                        Text("Regular").tag("regular")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: fontWeight) { _, _ in save() }
                }

                Section("Cities") {
                    cityRow(label: $city1Label, zone: $city1Zone)
                    cityRow(label: $city2Label, zone: $city2Zone)
                }

                Section("Background") {
                    if backgroundImage != nil {
                        HStack {
                            Text("Custom picture")
                            Spacer()
                            Button("Change…") { chooseBackground() }
                            Button(role: .destructive) { removeBackground() } label: {
                                Text("Remove")
                            }
                        }
                    } else {
                        HStack {
                            Text("Using the album cover")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Choose Picture…") { chooseBackground() }
                        }
                    }

                    HStack {
                        Text("Blur")
                        Slider(value: $backgroundBlur, in: 0...60, step: 1)
                            .onChange(of: backgroundBlur) { _, _ in save() }
                        Text("\(Int(backgroundBlur))")
                            .foregroundStyle(.secondary)
                            .frame(width: 30, alignment: .trailing)
                            .monospacedDigit()
                    }

                    if backgroundImage != nil {
                        HStack {
                            Text("Up · Down")
                            Slider(value: $backgroundPosY, in: 0...1)
                                .onChange(of: backgroundPosY) { _, _ in save() }
                        }
                        HStack {
                            Text("Left · Right")
                            Slider(value: $backgroundPosX, in: 0...1)
                                .onChange(of: backgroundPosX) { _, _ in save() }
                        }
                    }
                }

                Section("Lock Screen") {
                    Toggle("Show player on the Lock Screen", isOn: $lockScreenPlayer)
                        .onChange(of: lockScreenPlayer) { _, _ in save() }
                    Toggle("Album cover as Lock Screen background", isOn: $lockScreenWallpaper)
                        .onChange(of: lockScreenWallpaper) { _, _ in save() }
                        .disabled(!lockScreenPlayer)
                }

                Section {
                    Picker("Covers from", selection: $wallSource) {
                        Text("Apple Music playlist").tag(ScreenSaverBridge.WallSource.playlist.rawValue)
                        Text("Albums I've played").tag(ScreenSaverBridge.WallSource.played.rawValue)
                    }
                    .onChange(of: wallSource) { _, _ in saveWallSource() }
                    if wallSource == ScreenSaverBridge.WallSource.playlist.rawValue {
                        TextField("Playlist", text: $wallPlaylist, prompt: Text(ScreenSaverBridge.defaultWallPlaylist))
                            .onSubmit { saveWallPlaylist() }
                    }
                } header: {
                    Text("Screen Saver Cover Wall")
                } footer: {
                    Text(wallSource == ScreenSaverBridge.WallSource.played.rawValue
                         ? "Covers of the albums you play in Apple Music or Spotify fill the screen saver when nothing is playing. It fills up as you listen."
                         : "Apple Music playlist whose covers fill the screen saver when nothing is playing. Press Return to apply.")
                }
            }
            .formStyle(.grouped)

            Button {
                startScreenSaver()
            } label: {
                Label("Start Screen Saver", systemImage: "sparkles.tv")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            Button(role: .destructive) {
                NSApplication.shared.terminate(nil)
            } label: {
                Text("Quit NowPlaying")
                    .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .frame(width: 340)
    }

    /// Mirror of the widget's static divider, so the preview matches what's on screen.
    private func secondsLine(height: CGFloat) -> some View {
        Capsule()
            .fill(Color.primary.opacity(0.25))
            .frame(width: 1.5, height: height)
    }

    private func clockBlock(time: String, label: String, day: Bool) -> some View {
        VStack(spacing: 2) {
            Text(time)
                .font(.system(size: fontSize * 0.52, weight: weight()))
                .monospacedDigit()
            Text(label.uppercased())
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
                .tracking(2)
        }
        .opacity(day ? 1.0 : 0.55)
    }

    private func isDaytime(_ date: Date, zone: String) -> Bool {
        var cal = Calendar.current
        cal.timeZone = TimeZone(identifier: zone) ?? .current
        let hour = cal.component(.hour, from: date)
        return hour >= 7 && hour < 19
    }

    private func cityRow(label: Binding<String>, zone: Binding<String>) -> some View {
        HStack(spacing: 8) {
            TextField("", text: label)
                .textFieldStyle(.roundedBorder)
                .frame(width: 54)
                .onChange(of: label.wrappedValue) { _, _ in save() }
            Picker("", selection: zone) {
                ForEach(cityOptions) { city in
                    Text(city.name).tag(city.zone)
                }
            }
            .onChange(of: zone.wrappedValue) { _, _ in save() }
        }
    }

    private func formatted(_ date: Date, zone: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        f.timeZone = TimeZone(identifier: zone) ?? .current
        return f.string(from: date)
    }

    private func weight() -> Font.Weight {
        switch fontWeight {
        case "thin":    return .thin
        case "regular": return .regular
        default:        return .light
        }
    }

    /// Stores the cover-wall playlist and resyncs the wall. Only on Return, so a half-typed
    /// name never triggers a sync.
    private func saveWallSource() {
        SettingsView.store.set(wallSource, forKey: ScreenSaverBridge.wallSourceKey)
        NotificationCenter.default.post(name: ScreenSaverBridge.wallPlaylistDidChange, object: nil)
    }

    private func saveWallPlaylist() {
        let name = wallPlaylist.trimmingCharacters(in: .whitespacesAndNewlines)
        SettingsView.store.set(name, forKey: ScreenSaverBridge.wallPlaylistKey)
        wallPlaylist = name.isEmpty ? ScreenSaverBridge.defaultWallPlaylist : name
        NotificationCenter.default.post(name: ScreenSaverBridge.wallPlaylistDidChange, object: nil)
    }

    private func save() {
        let d = SettingsView.store
        d.set(fontSize,       forKey: "clockFontSize")
        d.set(fontWeight,     forKey: "clockFontWeight")
        d.set(city1Label,     forKey: "city1Label")
        d.set(city1Zone,      forKey: "city1Zone")
        d.set(city2Label,     forKey: "city2Label")
        d.set(city2Zone,      forKey: "city2Zone")
        d.set(backgroundBlur, forKey: "backgroundBlur")
        d.set(backgroundPosX, forKey: "backgroundPosX")
        d.set(backgroundPosY, forKey: "backgroundPosY")
        d.set(lockScreenPlayer, forKey: LockScreenPlayer.enabledKey)
        d.set(lockScreenWallpaper, forKey: LockScreenPlayer.wallpaperEnabledKey)
        d.synchronize()
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// Closes this window and starts the screen saver right away. The short pause lets the
    /// window finish closing first, so the saver isn't dismissed by the click that started it.
    private func startScreenSaver() {
        NSApp.keyWindow?.close()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            let engine = URL(fileURLWithPath: "/System/Library/CoreServices/ScreenSaverEngine.app")
            NSWorkspace.shared.openApplication(at: engine, configuration: .init())
        }
    }

    /// Let the user pick an image, then copy it as JPEG into the shared container.
    private func chooseBackground() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        guard panel.runModal() == .OK,
              let src = panel.url,
              let dest = SettingsView.backgroundURL else { return }

        // Re-encode to a JPEG capped at 1600 px so the widget always reads one predictable,
        // widget-sized file. A full-resolution photo (often 10+ MB) would have to be decoded
        // and blurred by the widget for every timeline entry — slow, and close to the memory
        // limit that blanks the widget. ImageIO decodes straight at the target size and
        // applies EXIF rotation, so sideways phone photos come out upright.
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let isrc = CGImageSourceCreateWithURL(src as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(isrc, 0, opts as CFDictionary),
              let jpeg = NSBitmapImageRep(cgImage: cg)
                  .representation(using: .jpeg, properties: [.compressionFactor: 0.9])
        else { return }
        try? jpeg.write(to: dest)
        backgroundImage = NSImage(contentsOf: dest)
        save()
    }

    /// Remove the custom picture; the widget falls back to the album cover.
    private func removeBackground() {
        if let dest = SettingsView.backgroundURL {
            try? FileManager.default.removeItem(at: dest)
        }
        backgroundImage = nil
        save()
    }
}

/// Fills the available space with `image` (like scaledToFill) but lets the visible crop be
/// panned via `posX`/`posY` in 0...1 (0.5 = centered). Mirrors the widget's PositionedImage so
/// the preview matches what's on screen. A margin is kept beyond the shown edges so the blur
/// never reveals a transparent border.
struct PositionedImage: View {
    let image: NSImage
    let posX: Double
    let posY: Double
    private let zoom: CGFloat = 1.15
    private let edgeMargin: CGFloat = 60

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

    private func offset(span: CGFloat, pos: Double) -> CGFloat {
        guard span > 0 else { return 0 }
        let usable = span - 2 * edgeMargin
        if usable <= 0 { return -span / 2 }
        return -(edgeMargin + usable * CGFloat(pos))
    }
}
