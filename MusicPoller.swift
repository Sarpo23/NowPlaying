import AppKit
import WidgetKit

struct TrackInfo {
    let title: String
    let artist: String
    let album: String
    let isPlaying: Bool
    let source: String         // "music" or "spotify"
    let spotifyArtURL: String?
}

@MainActor
class MusicPoller {
    static let groupID = "group.samuel.NowPlaying"

    private var timer: Timer?
    private var lastTitle: String?
    private var lastIsPlaying = false
    private var lastSource = "music"
    private var notifyTokens: [Int32] = []

    var artworkURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: Self.groupID)?
            .appendingPathComponent("artwork.jpg")
    }

    func start() {
        listenForCommands()
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    // MARK: Darwin notification listener

    private func listenForCommands() {
        let commands: [(String, String, Bool)] = [
            ("com.samuel.nowplaying.playpause", "playpause", true),
            ("com.samuel.nowplaying.next",      "next track", false),
            ("com.samuel.nowplaying.previous",  "previous track", false),
        ]
        for (name, cmd, isPlayPause) in commands {
            var token: Int32 = 0
            notify_register_dispatch(name, &token, DispatchQueue.main) { [weak self] _ in
                guard let self else { return }
                let app = self.lastSource == "spotify" ? "Spotify" : "Music"
                self.executeAppleScript("tell application \"\(app)\" to \(cmd)", optimisticToggle: isPlayPause)
            }
            notifyTokens.append(token)
        }
    }

    private func executeAppleScript(_ src: String, optimisticToggle: Bool = false) {
        if optimisticToggle {
            lastIsPlaying = !lastIsPlaying
            let d = UserDefaults(suiteName: Self.groupID)
            d?.set(lastIsPlaying, forKey: "isPlaying")
            WidgetCenter.shared.reloadAllTimelines()
        }
        Task.detached(priority: .userInitiated) {
            var err: NSDictionary?
            NSAppleScript(source: src)?.executeAndReturnError(&err)
            try? await Task.sleep(nanoseconds: 100_000_000)
            await MainActor.run { [weak self] in self?.poll() }
        }
    }

    // MARK: Polling

    private func poll() {
        let artURL = artworkURL
        let lastTitle = self.lastTitle
        Task {
            let info = await Task.detached(priority: .userInitiated) {
                MusicPoller.fetch(artworkURL: artURL, previousTitle: lastTitle)
            }.value

            let titleChanged   = info?.title    != self.lastTitle
            let playingChanged = (info?.isPlaying ?? false) != self.lastIsPlaying
            let sourceChanged  = info?.source   != self.lastSource

            if titleChanged || playingChanged || sourceChanged {
                self.lastTitle     = info?.title
                self.lastIsPlaying = info?.isPlaying ?? false
                self.lastSource    = info?.source ?? "music"
                Self.saveToGroup(info)
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }

    // MARK: Fetch (Apple Music first, Spotify as fallback)

    private static nonisolated func fetch(artworkURL: URL?, previousTitle: String?) -> TrackInfo? {
        if let info = fetchMusic(artworkURL: artworkURL, previousTitle: previousTitle) { return info }
        return fetchSpotify(artworkURL: artworkURL, previousTitle: previousTitle)
    }

    private static nonisolated func fetchMusic(artworkURL: URL?, previousTitle: String?) -> TrackInfo? {
        let src = """
        if application "Music" is running then
            tell application "Music"
                if player state is playing or player state is paused then
                    return (name of current track) & "|||" & (artist of current track) & "|||" & (album of current track) & "|||" & (player state as string)
                end if
            end tell
        end if
        return ""
        """
        var err: NSDictionary?
        guard let result = NSAppleScript(source: src)?.executeAndReturnError(&err),
              err == nil, let out = result.stringValue, !out.isEmpty else { return nil }
        let p = out.components(separatedBy: "|||")
        guard p.count == 4 else { return nil }
        let info = TrackInfo(title: p[0], artist: p[1], album: p[2],
                             isPlaying: p[3] == "playing", source: "music", spotifyArtURL: nil)
        if info.title != previousTitle, let url = artworkURL { saveMusicArtwork(to: url) }
        return info
    }

    private static nonisolated func fetchSpotify(artworkURL: URL?, previousTitle: String?) -> TrackInfo? {
        let src = """
        if application "Spotify" is running then
            tell application "Spotify"
                if player state is playing or player state is paused then
                    set t to current track
                    return (name of t) & "|||" & (artist of t) & "|||" & (album of t) & "|||" & (player state as string) & "|||" & (artwork url of t)
                end if
            end tell
        end if
        return ""
        """
        var err: NSDictionary?
        guard let result = NSAppleScript(source: src)?.executeAndReturnError(&err),
              err == nil, let out = result.stringValue, !out.isEmpty else { return nil }
        let p = out.components(separatedBy: "|||")
        guard p.count == 5 else { return nil }
        let info = TrackInfo(title: p[0], artist: p[1], album: p[2],
                             isPlaying: p[3] == "playing", source: "spotify", spotifyArtURL: p[4])
        if info.title != previousTitle, let url = artworkURL { saveSpotifyArtwork(from: p[4], to: url) }
        return info
    }

    // MARK: Artwork

    private static nonisolated func saveMusicArtwork(to url: URL) {
        let src = """
        tell application "Music"
            if player state is playing or player state is paused then
                try
                    set artRaw to raw data of artwork 1 of current track
                    set fh to open for access POSIX file "\(url.path)" with write permission
                    set eof fh to 0
                    write artRaw to fh
                    close access fh
                end try
            end if
        end tell
        """
        var err: NSDictionary?
        NSAppleScript(source: src)?.executeAndReturnError(&err)
    }

    private static nonisolated func saveSpotifyArtwork(from urlString: String, to destination: URL) {
        guard let url = URL(string: urlString),
              let data = try? Data(contentsOf: url) else { return }
        try? data.write(to: destination)
    }

    // MARK: Persist to App Group

    private static nonisolated func saveToGroup(_ info: TrackInfo?) {
        let d = UserDefaults(suiteName: groupID)
        if let info {
            d?.set(info.title,     forKey: "trackTitle")
            d?.set(info.artist,    forKey: "trackArtist")
            d?.set(info.album,     forKey: "trackAlbum")
            d?.set(info.isPlaying, forKey: "isPlaying")
        } else {
            ["trackTitle", "trackArtist", "trackAlbum"].forEach { d?.removeObject(forKey: $0) }
            d?.set(false, forKey: "isPlaying")
        }
    }
}
