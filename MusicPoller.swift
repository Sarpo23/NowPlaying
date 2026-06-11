import AppKit
import ImageIO
import WidgetKit
import os.log

private let artLog = Logger(subsystem: "samuel.NowPlaying", category: "artwork")

enum Source: String {
    case music   = "Music"
    case spotify = "Spotify"
}

struct TrackInfo {
    let title: String
    let artist: String
    let album: String
    let isPlaying: Bool
    let source: Source
    /// Spotify hands out a remote artwork URL (Apple Music exposes raw bytes instead, so
    /// this stays nil for Music).
    let artworkURLString: String?
}

@MainActor
class MusicPoller {
    nonisolated static let groupID = "group.samuel.NowPlaying"

    private var timer: Timer?
    private var lastTitle: String?
    private var lastIsPlaying = false
    /// False until the first poll has written its result to the group. The first save must be
    /// unconditional: after a reboot the group still holds the previous session's track, and
    /// "nothing playing now" vs. "nothing playing in memory" looks like no change — which left
    /// the widget showing a song from before shutdown.
    private var didSyncOnce = false
    private var lastArtTitle: String?      // title the current artwork.jpg belongs to
    private var lastSource: Source = .music  // which app the buttons should control
    private var notifyTokens: [Int32] = []

    var artworkURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: Self.groupID)?
            .appendingPathComponent("artwork.jpg")
    }

    func start() {
        listenForCommands()
        poll()
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    // MARK: Darwin notification listener

    private func listenForCommands() {
        // The action is bound to whichever app is currently playing (see `lastSource`), so the
        // same buttons drive Apple Music or Spotify depending on what's running.
        let commands: [(name: String, action: String, isPlayPause: Bool)] = [
            ("com.samuel.nowplaying.playpause", "playpause",      true),
            ("com.samuel.nowplaying.next",      "next track",     false),
            ("com.samuel.nowplaying.previous",  "previous track", false),
        ]
        for (name, action, isPlayPause) in commands {
            var token: Int32 = 0
            notify_register_dispatch(name, &token, DispatchQueue.main) { [weak self] _ in
                guard let self else { return }
                let src = "tell application \"\(self.lastSource.rawValue)\" to \(action)"
                self.executeAppleScript(src, optimisticToggle: isPlayPause)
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
            // Re-check twice: once right away, and again shortly after — on a track change the
            // player sometimes reports the new title/artwork only a beat later, and waiting for
            // the next regular poll would make the widget feel laggy after a button tap.
            try? await Task.sleep(nanoseconds: 100_000_000)
            await MainActor.run { [weak self] in self?.poll() }
            try? await Task.sleep(nanoseconds: 500_000_000)
            await MainActor.run { [weak self] in self?.poll() }
        }
    }

    // MARK: Polling

    private func poll() {
        let artURL = artworkURL
        Task {
            let info = await Task.detached(priority: .userInitiated) {
                MusicPoller.fetch()
            }.value

            // 1. Track metadata first — and reload right away. This must NEVER wait on the
            //    artwork lookup below, which can take seconds when the cover isn't local and
            //    we fall back to the network. Otherwise the widget keeps showing the previous
            //    song/album until the next track change.
            // Keep the playback buttons pointed at whatever app is actually playing.
            if let info { self.lastSource = info.source }

            // Heartbeat: lets the widget tell "the app told me nothing is playing" apart from
            // "the app isn't running at all" (e.g. right after boot) — in the latter case the
            // widget ignores whatever track data is still lying in the group and shows only
            // the clock.
            UserDefaults(suiteName: Self.groupID)?
                .set(Date().timeIntervalSince1970, forKey: "appHeartbeat")

            let titleChanged   = info?.title != self.lastTitle
            let playingChanged = (info?.isPlaying ?? false) != self.lastIsPlaying
            if titleChanged || playingChanged || !self.didSyncOnce {
                self.didSyncOnce   = true
                self.lastTitle     = info?.title
                self.lastIsPlaying = info?.isPlaying ?? false
                Self.saveToGroup(info)
                WidgetCenter.shared.reloadAllTimelines()
            }

            // 2. Then chase the artwork separately. Re-acquire whenever the cover on disk
            //    doesn't belong to the current track yet — streaming tracks often expose
            //    their art a moment after they start. We never delete the previous artwork,
            //    so the widget never flashes to the plain gradient while waiting, and we
            //    reload again once a new cover lands.
            if let info, info.title != self.lastArtTitle, let url = artURL {
                let artSaved = await Task.detached(priority: .userInitiated) {
                    MusicPoller.acquireArtwork(info, to: url)
                }.value
                if artSaved {
                    self.lastArtTitle = info.title
                    WidgetCenter.shared.reloadAllTimelines()
                }
            }
        }
    }

    /// Picks the source to display: whichever app is actively playing, with Apple Music
    /// winning ties. Falls back to a paused app when nothing is playing. Each query is guarded
    /// by `application "X" is running`, which—unlike a bare `tell`—never launches the app.
    private static nonisolated func fetch() -> TrackInfo? {
        let music   = fetch(from: .music)
        let spotify = fetch(from: .spotify)
        if let music,   music.isPlaying   { return music }
        if let spotify, spotify.isPlaying { return spotify }
        return music ?? spotify
    }

    private nonisolated static let bundleIDs: [Source: String] = [
        .music:   "com.apple.Music",
        .spotify: "com.spotify.client",
    ]

    /// True only when the app is actually running, checked via a pure Cocoa API. This must
    /// gate every AppleScript below: naming an app in a `tell` block forces macOS to resolve
    /// (and, if it can't find it, pop a "Where is <App>?" locate dialog) at compile time. By
    /// never compiling a Spotify script unless Spotify is running, a Mac without Spotify
    /// installed never sees that prompt.
    private static nonisolated func isRunning(_ source: Source) -> Bool {
        guard let bundleID = bundleIDs[source] else { return false }
        return NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == bundleID }
    }

    private static nonisolated func fetch(from source: Source) -> TrackInfo? {
        guard isRunning(source) else { return nil }
        // Spotify additionally exposes a remote artwork URL; Music does not, so we only ask
        // for it when querying Spotify.
        let artworkField = source == .spotify ? " & \"|||\" & (artwork url of current track)" : ""
        let src = """
        tell application "\(source.rawValue)"
            if player state is playing or player state is paused then
                return (name of current track) & "|||" & (artist of current track) & "|||" & (album of current track) & "|||" & (player state as string)\(artworkField)
            end if
        end tell
        return ""
        """
        var err: NSDictionary?
        guard let result = NSAppleScript(source: src)?.executeAndReturnError(&err),
              err == nil, let out = result.stringValue, !out.isEmpty else { return nil }

        let p = out.components(separatedBy: "|||")
        guard p.count >= 4 else { return nil }
        let artURL = (source == .spotify && p.count >= 5 && !p[4].isEmpty) ? p[4] : nil
        return TrackInfo(title: p[0], artist: p[1], album: p[2],
                         isPlaying: p[3] == "playing", source: source, artworkURLString: artURL)
    }

    /// Minimum byte size for an artwork to be considered "real" (Apple Music hands out
    /// ~220-byte placeholders for streaming tracks that aren't downloaded).
    private nonisolated static let minArtworkBytes = 2000

    /// How many times to re-read the local artwork within a single poll, and how long to
    /// wait between tries. When playback starts from an album, the first track's artwork
    /// asset often isn't loaded for a beat, so a couple of quick retries land the real
    /// cover without having to wait for the next poll or fall back to the network.
    private nonisolated static let localArtworkRetries = 3
    private nonisolated static let localArtworkRetryDelay: useconds_t = 250_000  // 0.25 s

    /// Tries to get a real cover for the track: first the local Apple Music artwork
    /// (retried briefly to absorb album-start load delay), and if that's missing or just a
    /// placeholder, the public iTunes catalog. Returns true only when a real cover was
    /// installed; otherwise the previous file is left untouched, so the widget keeps showing
    /// the last cover instead of falling back to the blank background.
    private static nonisolated func acquireArtwork(_ info: TrackInfo, to url: URL) -> Bool {
        let title = info.title, artist = info.artist, album = info.album
        let tmp = url.deletingLastPathComponent().appendingPathComponent("artwork_tmp.jpg")
        defer { try? FileManager.default.removeItem(at: tmp) }

        switch info.source {
        case .music:
            // 1. Local Apple Music artwork (works for downloaded tracks, no network).
            for attempt in 0..<localArtworkRetries {
                // Only trust the write if the artwork still belongs to the track we were asked
                // about — guards against the current track advancing mid-poll.
                if writeLocalArtwork(to: tmp) == title, isUsableArtwork(at: tmp), install(tmp, to: url) {
                    artLog.debug("local artwork ok for \(title, privacy: .public) (attempt \(attempt))")
                    return true
                }
                try? FileManager.default.removeItem(at: tmp)
                if attempt < localArtworkRetries - 1 { usleep(localArtworkRetryDelay) }
            }

        case .spotify:
            // 1. Spotify's own artwork URL — already the exact cover for the track, no matching
            //    needed. (Apple Music has no equivalent, hence the local-bytes path above.)
            if let s = info.artworkURLString, let remote = URL(string: s),
               let data = try? Data(contentsOf: remote),
               (try? data.write(to: tmp)) != nil, isUsableArtwork(at: tmp), install(tmp, to: url) {
                artLog.debug("spotify artwork ok for \(title, privacy: .public)")
                return true
            }
            try? FileManager.default.removeItem(at: tmp)
        }

        // 2. Fallback: the public iTunes catalog — by song first, then by album. The album
        //    lookup is what rescues the first track of a freshly started album: every track
        //    shares the same cover, so it matches even when the song title alone doesn't.
        if let data = fetchITunesArtwork(title: title, artist: artist, album: album),
           (try? data.write(to: tmp)) != nil, isUsableArtwork(at: tmp), install(tmp, to: url) {
            artLog.debug("iTunes artwork ok for \(title, privacy: .public)")
            return true
        }

        artLog.notice("no artwork found for \(title, privacy: .public) by \(artist, privacy: .public) — keeping previous cover")
        return false
    }

    /// True if the file at `url` is a real, decodable image of a sensible size. Guards
    /// against placeholders (~220 bytes) and against the network handing back an error page
    /// instead of a JPEG — writing either of those would blank the widget background.
    private nonisolated static func isUsableArtwork(at url: URL) -> Bool {
        guard let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int,
              size >= minArtworkBytes,
              NSImage(contentsOf: url) != nil else { return false }
        return true
    }

    /// Longest edge the stored artwork is allowed to have. The widget only ever shows the
    /// cover as a small blurred background, so anything beyond this is wasted bytes that the
    /// widget then has to decode and blur for every timeline entry — the main thing that made
    /// updates feel slow. Local Apple Music covers can be 3000×3000 / several MB.
    private nonisolated static let maxArtworkEdge = 800

    /// Re-encodes the image at `url` in place as a JPEG no larger than `maxEdge` per side.
    /// Uses ImageIO's thumbnailing, which decodes directly at the target size (fast, low
    /// memory) and applies EXIF rotation. Leaves the file untouched on any failure.
    private nonisolated static func shrinkInPlace(_ url: URL, maxEdge: Int) {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
              let jpeg = NSBitmapImageRep(cgImage: cg)
                  .representation(using: .jpeg, properties: [.compressionFactor: 0.85])
        else { return }
        try? jpeg.write(to: url)
    }

    /// Atomically swaps the freshly written `tmp` file in as the live artwork. The previous
    /// cover is only replaced once a valid new one exists and never removed beforehand, so
    /// the widget never momentarily loses its background.
    private nonisolated static func install(_ tmp: URL, to url: URL) -> Bool {
        shrinkInPlace(tmp, maxEdge: maxArtworkEdge)
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: url)
            }
            return true
        } catch {
            artLog.error("artwork install failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// Writes the current track's local artwork to `url`. Returns the current track's name
    /// when artwork data was actually written, or nil if there was none / on error. The
    /// caller compares the returned name to the track it expected, so a stale write (track
    /// advanced mid-poll) is never accepted.
    private static nonisolated func writeLocalArtwork(to url: URL) -> String? {
        let src = """
        tell application "Music"
            if player state is playing or player state is paused then
                set trackName to name of current track
                try
                    set artRaw to raw data of artwork 1 of current track
                    set fh to open for access POSIX file "\(url.path)" with write permission
                    set eof fh to 0
                    write artRaw to fh
                    close access fh
                    return trackName & "|||ok"
                on error
                    try
                        close access fh
                    end try
                    return trackName & "|||none"
                end try
            end if
        end tell
        return "|||none"
        """
        var err: NSDictionary?
        guard let out = NSAppleScript(source: src)?.executeAndReturnError(&err).stringValue else { return nil }
        let p = out.components(separatedBy: "|||")
        guard p.count == 2, p[1] == "ok" else { return nil }
        return p[0]
    }

    /// Looks up the cover art in the public iTunes Search API. Tries the song first, then
    /// the album (by artist + album name), since album playback is exactly the case where a
    /// song match can miss while the album match still lands the right cover. Both lookups
    /// require the result's artist to match, so we never show a same-titled different
    /// artist's cover — when nothing matches we return nil and the previous cover stays.
    private static nonisolated func fetchITunesArtwork(title: String, artist: String, album: String) -> Data? {
        if let data = fetchITunesArtwork(term: "\(artist) \(title)", entity: "song", artist: artist, album: album) { return data }
        if !album.isEmpty, let data = fetchITunesArtwork(term: "\(artist) \(album)", entity: "album", artist: artist, album: album) { return data }
        return nil
    }

    private static nonisolated func fetchITunesArtwork(term: String, entity: String, artist: String, album: String) -> Data? {
        guard let q = term.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let searchURL = URL(string: "https://itunes.apple.com/search?term=\(q)&entity=\(entity)&limit=10"),
              let json = try? Data(contentsOf: searchURL),
              let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let results = obj["results"] as? [[String: Any]] else { return nil }

        // Keep only results by the right artist — iTunes happily ranks a different artist's
        // same-titled song first otherwise. Then, since we want the *album* cover, prefer a
        // result from the album that's playing; fall back to the first artist match.
        let byArtist = results.filter { artistMatches($0["artistName"] as? String, artist) }
        let chosen = byArtist.first(where: { textMatches($0["collectionName"] as? String, album) }) ?? byArtist.first
        guard let art100 = chosen?["artworkUrl100"] as? String else { return nil }

        // Request a larger version than the default 100×100 thumbnail.
        let big = art100.replacingOccurrences(of: "100x100bb", with: "600x600bb")
        guard let artURL = URL(string: big),
              let data = try? Data(contentsOf: artURL), data.count >= minArtworkBytes else { return nil }
        return data
    }

    private static nonisolated func artistMatches(_ candidate: String?, _ wanted: String) -> Bool {
        textMatches(candidate, wanted)
    }

    /// Lenient comparison: diacritic- and case-insensitive, matching when either string
    /// contains the other — so "Mora" matches "Mora & Friends" but not "Someone Else".
    private static nonisolated func textMatches(_ candidate: String?, _ wanted: String) -> Bool {
        guard let candidate else { return false }
        func norm(_ s: String) -> String {
            s.folding(options: .diacriticInsensitive, locale: nil).lowercased().trimmingCharacters(in: .whitespaces)
        }
        let a = norm(candidate), b = norm(wanted)
        guard !a.isEmpty, !b.isEmpty else { return false }
        return a.contains(b) || b.contains(a)
    }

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
