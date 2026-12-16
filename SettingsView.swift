import Combine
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
    private static let groupID = WidgetFaceModel.groupID
    private static let store = UserDefaults(suiteName: groupID) ?? .standard

    private static func containerFile(_ name: String) -> URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: groupID)?
            .appendingPathComponent(name)
    }
    /// File in the shared App Group container where the chosen background picture lives.
    private static var backgroundURL: URL? { containerFile("background.jpg") }
    /// The current song's cover, as the widget reads it.
    private static var artworkURL: URL? { containerFile("artwork.jpg") }

    static let width: CGFloat = 384
    /// Told how tall the open tab is, so the window can be sized to it.
    var onHeightChange: (CGFloat) -> Void = { _ in }

    private enum Tab: String, CaseIterable {
        case widget = "Widget"
        case lockScreen = "Lock Screen"
        case screenSaver = "Screen Saver"
    }

    @State private var tab = Tab.widget
    /// Heights for fitting the window to the open tab: the tab's own, the space the scroll
    /// view has, and the whole view (tab bar + scroll view + footer).
    @State private var tabHeight: CGFloat = 0
    @State private var viewportHeight: CGFloat = 0
    @State private var totalHeight: CGFloat = 0
    /// Set on opening and on switching tabs: the next measured tab height resizes the window
    /// once. In between, the window keeps whatever height the user gave it.
    @State private var fitPending = false

    @State private var fontSize: Double
    @State private var fontWeight: String
    @State private var growsWhenIdle: Bool
    @State private var uses12Hour: Bool
    @State private var largeFullCover: Bool
    @State private var idleMinutes: Int
    @State private var city1Label: String
    @State private var city1Zone: String
    @State private var city2Label: String
    @State private var city2Zone: String
    @State private var backgroundBlur: Double
    @State private var backgroundImage: NSImage?
    @State private var backgroundPosX: Double
    @State private var backgroundPosY: Double
    @State private var coverStyle: String
    @State private var goldForFavorites: Bool
    @State private var lockScreenPlayer: Bool
    @State private var saverMotion: Bool
    @State private var wallPlaylist: String
    @State private var wallSource: String
    @State private var saverInstallState: SaverInstallState = .installed
    @ObservedObject private var updater = AppUpdater.shared

    private enum SaverInstallState: Sendable {
        case notInstalled
        case updateAvailable
        case installed
        case missingBundle

        nonisolated static func check() -> SaverInstallState {
            guard let bundled = Bundle.main.url(forResource: "NowPlaying", withExtension: "saver") else {
                return .missingBundle
            }
            let installed = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Screen Savers/NowPlaying.saver")
            guard FileManager.default.fileExists(atPath: installed.path) else {
                return .notInstalled
            }
            let bundledBin = bundled.appendingPathComponent("Contents/MacOS/NowPlayingSaver")
            let installedBin = installed.appendingPathComponent("Contents/MacOS/NowPlayingSaver")
            let sizeA = try? bundledBin.resourceValues(forKeys: [.fileSizeKey]).fileSize
            let sizeB = try? installedBin.resourceValues(forKeys: [.fileSizeKey]).fileSize
            if let sizeA, let sizeB, sizeA != sizeB {
                return .updateAvailable
            }
            if let a = try? Data(contentsOf: bundledBin),
               let b = try? Data(contentsOf: installedBin),
               a == b {
                return .installed
            }
            return .updateAvailable
        }
    }

    // What the preview shows besides the settings: the time and the song, as the widget has them.
    @State private var now = Date()
    @State private var trackTitle = ""
    @State private var trackArtist = ""
    @State private var trackIsPlaying = false
    @State private var trackIsFavorite = false
    @State private var artwork: NSImage?
    @State private var artworkStamp: Date?
    @State private var pendingWidgetReload: Task<Void, Never>?
    private let previewClock = Timer.publish(every: 2, tolerance: 0.5, on: .main, in: .common).autoconnect()

    init(onHeightChange: @escaping (CGFloat) -> Void = { _ in }) {
        self.onHeightChange = onHeightChange
        let d = SettingsView.store
        let size = d.double(forKey: "clockFontSize")
        _fontSize   = State(wrappedValue: size == 0 ? 46 : size)
        _fontWeight = State(wrappedValue: d.string(forKey: "clockFontWeight") ?? "light")
        _growsWhenIdle = State(wrappedValue: (d.object(forKey: WidgetFaceModel.growsWhenIdleKey) as? Bool) ?? true)
        _uses12Hour = State(wrappedValue: d.bool(forKey: WidgetFaceModel.uses12HourKey))
        _largeFullCover = State(wrappedValue: d.bool(forKey: WidgetFaceModel.largeFullCoverKey))
        _idleMinutes = State(wrappedValue: Int(MusicPoller.idleAfter / 60))
        _city1Label = State(wrappedValue: d.string(forKey: "city1Label") ?? "BER")
        _city1Zone  = State(wrappedValue: d.string(forKey: "city1Zone")  ?? "Europe/Berlin")
        _city2Label = State(wrappedValue: d.string(forKey: "city2Label") ?? "MDE")
        _city2Zone  = State(wrappedValue: d.string(forKey: "city2Zone")  ?? "America/Bogota")
        _backgroundBlur = State(wrappedValue: (d.object(forKey: "backgroundBlur") as? Double) ?? 30)
        _backgroundImage = State(wrappedValue: SettingsView.backgroundURL.flatMap { NSImage(contentsOf: $0) })
        _backgroundPosX = State(wrappedValue: (d.object(forKey: "backgroundPosX") as? Double) ?? 0.5)
        _backgroundPosY = State(wrappedValue: (d.object(forKey: "backgroundPosY") as? Double) ?? 0.5)
        _coverStyle = State(wrappedValue: d.string(forKey: MusicPoller.coverStyleKey) ?? "song")
        _goldForFavorites = State(wrappedValue: MusicPoller.goldForFavorites)
        _lockScreenPlayer = State(wrappedValue: (d.object(forKey: LockScreenPlayer.enabledKey) as? Bool) ?? true)
        _saverMotion = State(wrappedValue: ScreenSaverBridge.motionEnabled)
        _wallPlaylist = State(wrappedValue: ScreenSaverBridge.wallPlaylist)
        _wallSource = State(wrappedValue: ScreenSaverBridge.wallSource.rawValue)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 6)

            // The tab scrolls when the window is shorter than it: the window can be resized
            // (in height), and on opening or switching tabs it fits the tab, up to the screen.
            ScrollView(.vertical) {
                Group {
                    switch tab {
                    case .widget:      widgetTab
                    case .lockScreen:  lockScreenTab
                    case .screenSaver: screenSaverTab
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    tabHeight = height
                    fitWindowIfPending()
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                viewportHeight = height
                fitWindowIfPending()
            }

            Divider()
            VStack(spacing: 6) {
                HStack {
                    Button("Quit NowPlaying") { NSApplication.shared.terminate(nil) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    updateFooterButton
                }
                // Latin Grammy edition: made as a gift for Vibarco.
                HStack(spacing: 4) {
                    Image(systemName: "trophy.fill")
                    Text("Edición especial para Vibarco")
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(LinearGradient(colors: [WidgetFaceModel.goldLight, WidgetFaceModel.goldDeep],
                                                startPoint: .top, endPoint: .bottom))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
        .frame(width: Self.width)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            totalHeight = height
            fitWindowIfPending()
        }
        .onAppear {
            fitPending = true
            fitWindowIfPending()
            refreshPreview()
        }
        .onChange(of: tab) { _, newTab in
            fitPending = true
            if newTab == .widget { refreshPreview() }
            if newTab == .screenSaver { refreshSaverInstallState() }
        }
        .onDisappear {
            if pendingWidgetReload != nil {
                pendingWidgetReload?.cancel()
                pendingWidgetReload = nil
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
        .onReceive(previewClock) { _ in refreshPreview() }
    }

    // MARK: Tabs

    @ViewBuilder
    private var updateFooterButton: some View {
        switch updater.status {
        case .idle:
            Button("Check for Updates") { updater.checkForUpdates(userInitiated: true) }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .checking:
            Text("Checking for updates…")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .upToDate:
            Button("Up to date (v\(updater.currentVersion))") { updater.checkForUpdates(userInitiated: true) }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .available(let release):
            Button("Update to v\(release.version)") { updater.install(release) }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.accentColor)
        case .downloading:
            Text("Downloading update…")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .installing:
            Text("Installing update…")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .error(let message):
            Button(message) { updater.checkForUpdates(userInitiated: true) }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    private var widgetTab: some View {
        VStack(spacing: 0) {
            preview
                .padding(.top, 10)
                .padding(.bottom, 2)

            settingsForm {
                Section("Clocks") {
                    HStack {
                        Text("Size")
                        Slider(value: $fontSize, in: 28...60, step: 1)
                            .labelsHidden()
                            .onChange(of: fontSize) { _, _ in save() }
                        Text("\(Int(fontSize)) pt")
                            .foregroundStyle(.secondary)
                            .frame(width: 42, alignment: .trailing)
                            .monospacedDigit()
                    }

                    Picker("Weight", selection: $fontWeight) {
                        Text("Thin").tag("thin")
                        Text("Light").tag("light")
                        Text("Regular").tag("regular")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: fontWeight) { _, _ in save() }

                    Toggle("Larger when nothing is playing", isOn: $growsWhenIdle)
                        .onChange(of: growsWhenIdle) { _, _ in save() }

                    Toggle("12-hour time", isOn: $uses12Hour)
                        .onChange(of: uses12Hour) { _, _ in save() }
                }

                Section {
                    Picker("Large widget", selection: $largeFullCover) {
                        Text("Card").tag(false)
                        Text("Full").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: largeFullCover) { _, _ in save(immediateReload: true) }
                } footer: {
                    Text(largeFullCover
                         ? "The cover fills the whole large widget, with the clocks and the song over it."
                         : "The clocks on top and the cover as a card below, with the song over it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Cities") {
                    cityRow(label: $city1Label, zone: $city1Zone)
                    cityRow(label: $city2Label, zone: $city2Zone)
                }

                Section {
                    Picker("Cover", selection: $coverStyle) {
                        Text("Song").tag("song")
                        Text("Album").tag("album")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: coverStyle) { _, _ in saveCoverStyle() }
                } footer: {
                    Text(coverStyle == "song"
                         ? "The song's own cover, as the player shows it. Used by the widget, the screen saver and the Lock Screen."
                         : "The album's cover from your library, even for singles that have their own. Used by the widget, the screen saver and the Lock Screen.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Toggle("Gold for Grammy & Latin Grammy winners", isOn: $goldForFavorites)
                        .onChange(of: goldForFavorites) { _, _ in saveGoldForFavorites() }
                } footer: {
                    Text("Songs by Vibarco, or whose main artist has won a Grammy or a Latin Grammy, show in gold, with a trophy on the widget: the title and edge, and the glow, bar and halo of the screen saver and the Lock Screen.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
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
                            .labelsHidden()
                            .onChange(of: backgroundBlur) { _, _ in save() }
                        Text("\(Int(backgroundBlur))")
                            .foregroundStyle(.secondary)
                            .frame(width: 42, alignment: .trailing)
                            .monospacedDigit()
                    }

                    if backgroundImage != nil {
                        HStack {
                            Text("Up · Down")
                            Slider(value: $backgroundPosY, in: 0...1)
                                .labelsHidden()
                                .onChange(of: backgroundPosY) { _, _ in save() }
                        }
                        HStack {
                            Text("Left · Right")
                            Slider(value: $backgroundPosX, in: 0...1)
                                .labelsHidden()
                                .onChange(of: backgroundPosX) { _, _ in save() }
                        }
                    }
                }
            }
        }
    }

    private var lockScreenTab: some View {
        settingsForm {
            Section {
                Toggle("Show player on the Lock Screen", isOn: $lockScreenPlayer)
                    .onChange(of: lockScreenPlayer) { _, _ in saveLockScreenSettings() }
            } footer: {
                Text("While a song is up, the Lock Screen shows its cover, its progress and the playback buttons, over your own desktop picture.")
            }
        }
    }

    private var screenSaverTab: some View {
        VStack(spacing: 0) {
            settingsForm {
                Section {
                    Toggle("Gentle motion", isOn: $saverMotion)
                        .onChange(of: saverMotion) { _, _ in saveSaverMotion() }
                } header: {
                    Text("While a Song Is Up")
                } footer: {
                    Text("The colours behind the cover drift slowly. Turn it off for a still picture.")
                }

                Section {
                    Picker("Show the cover wall after", selection: $idleMinutes) {
                        ForEach([5, 15, 30, 60], id: \.self) { minutes in
                            Text(minutes == 60 ? "1 hour" : "\(minutes) minutes").tag(minutes)
                        }
                    }
                    .onChange(of: idleMinutes) { _, _ in saveIdleMinutes() }
                } header: {
                    Text("While Paused")
                } footer: {
                    Text("A song paused for this long is no longer shown: not here, not on the Lock Screen, and not on the widget, whose clocks then grow.")
                }

                Section {
                    Picker("Covers from", selection: $wallSource) {
                        Text("Apple Music playlist").tag(ScreenSaverBridge.WallSource.playlist.rawValue)
                        Text("Albums I've played").tag(ScreenSaverBridge.WallSource.played.rawValue)
                    }
                    .onChange(of: wallSource) { _, _ in saveWallSource() }
                    if wallSource == ScreenSaverBridge.WallSource.playlist.rawValue {
                        TextField("Playlist", text: $wallPlaylist, prompt: Text("Playlist name"))
                            .onSubmit { saveWallPlaylist() }
                    }
                } header: {
                    Text("Cover Wall")
                } footer: {
                    Text(wallSource == ScreenSaverBridge.WallSource.played.rawValue
                         ? "Covers of the albums you play in Apple Music or Spotify fill the screen saver when nothing is playing. It fills up as you listen."
                         : "Apple Music playlist whose covers fill the screen saver when nothing is playing. Press Return to apply.")
                }

                if saverInstallState != .missingBundle {
                    Section {
                        HStack {
                            switch saverInstallState {
                            case .notInstalled:
                                Text("Not installed yet")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Install Screen Saver") { installScreenSaver() }
                            case .updateAvailable:
                                Text("Update available")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Update Screen Saver") { installScreenSaver() }
                            case .installed:
                                Label("Installed", systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Screen Saver Settings…") { openScreenSaverSettings() }
                            case .missingBundle:
                                EmptyView()
                            }
                        }
                    } header: {
                        Text("Installation")
                    } footer: {
                        Text("Installs NowPlaying.saver into your Screen Savers folder so you can select it in System Settings.")
                    }
                }
            }

            Button {
                startScreenSaver()
            } label: {
                Label("Start Screen Saver", systemImage: "sparkles.tv")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(saverInstallState == .notInstalled)
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
    }

    /// A grouped form exactly as tall as its rows, so the window can size itself to the tab
    /// instead of scrolling.
    /// Asks the window to fit the open tab (tab bar + whole tab + footer), once.
    private func fitWindowIfPending() {
        guard fitPending, tabHeight > 0, viewportHeight > 0, totalHeight > 0 else { return }
        fitPending = false
        let wanted = totalHeight - viewportHeight + tabHeight
        // After this layout pass, not during it.
        DispatchQueue.main.async { onHeightChange(wanted) }
    }

    private func refreshSaverInstallState() {
        Task {
            let state = await Task.detached(priority: .utility) { SaverInstallState.check() }.value
            saverInstallState = state
        }
    }

    private func settingsForm<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        Form(content: content)
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Preview

    /// The widget itself (WidgetFace.swift, the very view the widget extension draws), at its
    /// real size, with the settings above applied as they change. Its buttons are just icons
    /// here.
    private var preview: some View {
        let isGolden = !trackTitle.isEmpty && trackIsFavorite && goldForFavorites
        let model = WidgetFaceModel(
            date: now, title: trackTitle, artist: trackArtist, isPlaying: trackIsPlaying,
            artwork: backgroundImage == nil ? artwork : nil, cover: nil, customBackground: backgroundImage,
            backgroundBlur: backgroundBlur, backgroundPosX: backgroundPosX, backgroundPosY: backgroundPosY,
            fontSize: fontSize, fontWeight: fontWeight,
            city1Label: city1Label, city1Zone: city1Zone, city2Label: city2Label, city2Zone: city2Zone,
            growsWhenIdle: growsWhenIdle, uses12Hour: uses12Hour,
            isGolden: isGolden)
        let size = WidgetFace<WidgetControlIcon>.size
        let shape = RoundedRectangle(cornerRadius: WidgetFace<WidgetControlIcon>.cornerRadius, style: .continuous)
        return WidgetFace(model: model) { _, icon in icon }
            .padding(WidgetFace<WidgetControlIcon>.contentMargin)
            .frame(width: size.width, height: size.height)
            .background {
                Color.clear
                    .overlay { WidgetFaceBackdrop(model: model) }
                    .clipped()
                    .overlay {
                        if model.isGolden { WidgetGoldEdge(shape: shape) }
                    }
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(0.12), lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
            .environment(\.colorScheme, .dark)
            // Only a picture. Without this the blurred cover, which overflows the preview and
            // is clipped only for drawing, swallowed the clicks meant for the tabs above it
            // and the rows below.
            .allowsHitTesting(false)
    }

    /// Reads the time and the song the way the widget does.
    private func refreshPreview() {
        guard tab == .widget else { return }
        let current = Date()
        // Only bump `now` when the minute actually ticks, avoiding 30×/min blurred redraws.
        if Int(current.timeIntervalSince1970 / 60) != Int(now.timeIntervalSince1970 / 60) {
            now = current
        }
        let d = SettingsView.store
        // A song paused past the idle time is off the widget, so it's off the preview too.
        let idle = WidgetFaceModel.songIsIdle(at: current, in: d)
        let title = idle ? "" : d.string(forKey: "trackTitle") ?? ""
        if title != trackTitle { trackTitle = title }
        let artist = idle ? "" : d.string(forKey: "trackArtist") ?? ""
        if artist != trackArtist { trackArtist = artist }
        let playing = d.bool(forKey: "isPlaying")
        if playing != trackIsPlaying { trackIsPlaying = playing }
        let favorite = !idle && (d.object(forKey: "trackFavorite") as? Bool ?? d.bool(forKey: "trackGolden"))
        if favorite != trackIsFavorite { trackIsFavorite = favorite }
        guard let url = SettingsView.artworkURL,
              let stamp = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              stamp != artworkStamp else { return }
        artworkStamp = stamp
        artwork = NSImage(contentsOf: url)
    }

    // MARK: Rows

    /// The short label shown under the clock, and the city whose time it tells.
    private func cityRow(label: Binding<String>, zone: Binding<String>) -> some View {
        HStack(alignment: .center, spacing: 10) {
            TextField("Label", text: label)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .frame(width: 60)
                .onChange(of: label.wrappedValue) { _, _ in save() }
            Spacer()
            Picker("City", selection: zone) {
                ForEach(cityOptions) { city in
                    Text(city.name).tag(city.zone)
                }
            }
            .labelsHidden()
            .fixedSize()
            .onChange(of: zone.wrappedValue) { _, _ in save() }
        }
    }

    // MARK: Saving

    private func saveIdleMinutes() {
        SettingsView.store.set(idleMinutes, forKey: MusicPoller.idleMinutesKey)
        NotificationCenter.default.post(name: ScreenSaverBridge.saverSettingsDidChange, object: nil)
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// Stores which cover to use (the song's or the album's) and fetches the current one again.
    private func saveCoverStyle() {
        SettingsView.store.set(coverStyle, forKey: MusicPoller.coverStyleKey)
        NotificationCenter.default.post(name: MusicPoller.coverStyleDidChange, object: nil)
    }

    /// Stores the gold switch and redraws everything with or without gold.
    private func saveGoldForFavorites() {
        SettingsView.store.set(goldForFavorites, forKey: MusicPoller.goldForFavoritesKey)
        NotificationCenter.default.post(name: MusicPoller.goldSettingDidChange, object: nil)
    }

    private func saveSaverMotion() {
        SettingsView.store.set(saverMotion, forKey: ScreenSaverBridge.motionKey)
        NotificationCenter.default.post(name: ScreenSaverBridge.saverSettingsDidChange, object: nil)
    }

    /// Stores where the cover wall's covers come from and resyncs the wall.
    private func saveWallSource() {
        SettingsView.store.set(wallSource, forKey: ScreenSaverBridge.wallSourceKey)
        NotificationCenter.default.post(name: ScreenSaverBridge.wallPlaylistDidChange, object: nil)
    }

    /// Stores the cover-wall playlist and resyncs the wall. Only on Return, so a half-typed
    /// name never triggers a sync.
    private func saveWallPlaylist() {
        let name = wallPlaylist.trimmingCharacters(in: .whitespacesAndNewlines)
        SettingsView.store.set(name, forKey: ScreenSaverBridge.wallPlaylistKey)
        wallPlaylist = name.isEmpty ? ScreenSaverBridge.defaultWallPlaylist : name
        NotificationCenter.default.post(name: ScreenSaverBridge.wallPlaylistDidChange, object: nil)
    }

    private func saveLockScreenSettings() {
        let d = SettingsView.store
        d.set(lockScreenPlayer, forKey: LockScreenPlayer.enabledKey)
        NotificationCenter.default.post(name: ScreenSaverBridge.saverSettingsDidChange, object: nil)
    }

    private func save(immediateReload: Bool = false) {
        let d = SettingsView.store
        d.set(fontSize,       forKey: "clockFontSize")
        d.set(fontWeight,     forKey: "clockFontWeight")
        d.set(growsWhenIdle,  forKey: WidgetFaceModel.growsWhenIdleKey)
        d.set(uses12Hour,     forKey: WidgetFaceModel.uses12HourKey)
        d.set(largeFullCover, forKey: WidgetFaceModel.largeFullCoverKey)
        d.set(city1Label,     forKey: "city1Label")
        d.set(city1Zone,      forKey: "city1Zone")
        d.set(city2Label,     forKey: "city2Label")
        d.set(city2Zone,      forKey: "city2Zone")
        d.set(backgroundBlur, forKey: "backgroundBlur")
        d.set(backgroundPosX, forKey: "backgroundPosX")
        d.set(backgroundPosY, forKey: "backgroundPosY")
        pendingWidgetReload?.cancel()
        if immediateReload {
            pendingWidgetReload = nil
            WidgetCenter.shared.reloadAllTimelines()
        } else {
            // Debounce slider/text-field changes so the local preview stays instant without
            // flooding WidgetKit at 60–120 Hz.
            pendingWidgetReload = Task {
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
                pendingWidgetReload = nil
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }

    /// Installs or updates NowPlaying.saver from the app bundle into ~/Library/Screen Savers.
    private func installScreenSaver() {
        guard let bundled = Bundle.main.url(forResource: "NowPlaying", withExtension: "saver") else { return }
        let fm = FileManager.default
        let folder = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Screen Savers", isDirectory: true)
        let dest = folder.appendingPathComponent("NowPlaying.saver")
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) {
                try fm.removeItem(at: dest)
            }
            try fm.copyItem(at: bundled, to: dest)
            // Restart the screen-saver host so it picks up the newly installed bundle.
            let kill = Process()
            kill.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            kill.arguments = ["legacyScreenSaver"]
            try? kill.run()
            refreshSaverInstallState()
        } catch {
            NSSound.beep()
        }
    }

    private func openScreenSaverSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.ScreenSaver-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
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

        // Re-encode to a JPEG capped at 1600 px off the main thread so large photos never stall
        // the Settings UI and the widget always reads one predictable, widget-sized file.
        Task {
            let result: CGImage? = await Task.detached(priority: .userInitiated) {
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1600,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                ]
                guard let isrc = CGImageSourceCreateWithURL(src as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(isrc, 0, opts as CFDictionary),
                      let jpeg = NSBitmapImageRep(cgImage: cg)
                          .representation(using: .jpeg, properties: [.compressionFactor: 0.9])
                else { return nil }
                do {
                    try jpeg.write(to: dest, options: .atomic)
                    return cg
                } catch {
                    return nil
                }
            }.value
            guard let cg = result else {
                NSSound.beep()
                return
            }
            backgroundImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            save(immediateReload: true)
        }
    }

    /// Remove the custom picture; the widget falls back to the album cover.
    private func removeBackground() {
        if let dest = SettingsView.backgroundURL {
            try? FileManager.default.removeItem(at: dest)
        }
        backgroundImage = nil
        save(immediateReload: true)
    }
}
