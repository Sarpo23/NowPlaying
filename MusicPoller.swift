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
class MusicPoller: NSObject {
    nonisolated static let groupID = "88C626N4HN.samuel.NowPlaying"

    /// Music and Spotify announce every play/pause/track change with a distributed
    /// notification, so the app reacts to those instead of asking the players over and over.
    /// Constant AppleScript polling (it used to run every 1.5 s) kept both this app and the
    /// player awake for the whole song and was the main battery drain. This slow timer is
    /// only a safety net for a missed event, and keeps the widget's heartbeat fresh.
    private static let safetyPollInterval: TimeInterval = 60

    /// Delays before each artwork retry when a track's cover couldn't be found. Streaming
    /// tracks often expose their art a moment after they start, so the first retries come
    /// quickly; after the last one we give up on that track rather than hit the network and
    /// the player for the rest of the song.
    private static let artworkRetryDelays: [TimeInterval] = [2, 5, 15, 60]

    /// How long "nothing playing" must persist, while the player is still open, before the
    /// widget hides the track and buttons. See `apply`.
    private static let stopGracePeriod: TimeInterval = 4

    private var safetyTimer: Timer?
    private var isPolling = false
    private var pollAgain = false          // an event arrived while a poll was in flight
    private var lastTitle: String?
    private var lastIsPlaying = false
    /// False until the first poll has written its result to the group. The first save must be
    /// unconditional: after a reboot the group still holds the previous session's track, and
    /// "nothing playing now" vs. "nothing playing in memory" looks like no change — which left
    /// the widget showing a song from before shutdown.
    private var didSyncOnce = false
    private var lastArtTitle: String?      // title the current artwork.jpg belongs to
    private var artChaseTitle: String?     // track the artwork attempts below belong to
    private var artAttempts = 0
    private var nextArtAttempt = Date.distantPast
    private var isFetchingArt = false
    private var artRetryTask: Task<Void, Never>?
    /// When the player first reported "nothing playing" while still open (see `apply`).
    private var nothingPlayingSince: Date?
    private var lastSource: Source = .music  // which app the buttons should control
    private var notifyTokens: [Int32] = []

    var artworkURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: Self.groupID)?
            .appendingPathComponent("artwork.jpg")
    }

    func start() {
        listenForCommands()
        listenForPlayerChanges()
        poll()
        safetyTimer = Timer.scheduledTimer(withTimeInterval: Self.safetyPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        safetyTimer?.tolerance = 15
    }

    // MARK: Player change events

    private func listenForPlayerChanges() {
        // .deliverImmediately: AppKit otherwise holds distributed notifications back while the
        // app is inactive — and this background app is never active.
        let dnc = DistributedNotificationCenter.default()
        for name in ["com.apple.Music.playerInfo", "com.spotify.client.PlaybackStateChanged"] {
            dnc.addObserver(self, selector: #selector(playerDidChange(_:)),
                            name: Notification.Name(name), object: nil,
                            suspensionBehavior: .deliverImmediately)
        }
        // A player launching or quitting doesn't always post the notification above.
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            ws.addObserver(self, selector: #selector(appsDidChange(_:)), name: name, object: nil)
        }
    }

    @objc private func playerDidChange(_ note: Notification) {
        poll()
    }

    @objc private func appsDidChange(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard let id = app?.bundleIdentifier, Self.bundleIDs.values.contains(id) else { return }
        poll()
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
            // The widget's button has already flipped the shared "isPlaying" and WidgetKit is
            // refreshing for the tap, so just mirror the flip here; reloading again would only
            // queue a second, identical rebuild. The polls below correct it if it was wrong.
            lastIsPlaying = !lastIsPlaying
        }
        Task.detached(priority: .userInitiated) {
            _ = MusicPoller.runAppleScript(src)
            // Re-check twice: once right away, and again shortly after — on a track change the
            // player sometimes reports the new title/artwork only a beat later, and waiting for
            // the next event would make the widget feel laggy after a button tap.
            try? await Task.sleep(nanoseconds: 100_000_000)
            await MainActor.run { [weak self] in self?.poll() }
            try? await Task.sleep(nanoseconds: 500_000_000)
            await MainActor.run { [weak self] in self?.poll() }
        }
    }

    // MARK: Polling

    /// Reads the player state once and pushes any change to the widget. Calls that arrive
    /// while a read is already running are folded into one follow-up read, so a burst of
    /// events never stacks up parallel AppleScript calls.
    private func poll() {
        if isPolling { pollAgain = true; return }
        isPolling = true
        Task {
            let info = await Task.detached(priority: .userInitiated) {
                MusicPoller.fetch()
            }.value
            self.apply(info)
            self.isPolling = false
            if self.pollAgain {
                self.pollAgain = false
                self.poll()
            }
        }
    }

    private func apply(_ info: TrackInfo?) {
        // Keep the playback buttons pointed at whatever app is actually playing.
        if let info { lastSource = info.source }

        // Heartbeat: lets the widget tell "the app told me nothing is playing" apart from
        // "the app isn't running at all" (e.g. right after boot). Polls are rare now, so it's
        // written on each one; the safety timer guarantees at least one a minute.
        UserDefaults(suiteName: Self.groupID)?
            .set(Date().timeIntervalSince1970, forKey: "appHeartbeat")

        // Skipping a song makes the player report "nothing playing" for a split second before
        // the next one starts, and change events land right in that gap. Hiding the track and
        // buttons then would make them flicker on every skip, so while a player is still open
        // "nothing playing" must hold for a few seconds before it's believed. Quitting the
        // player clears it at once.
        if info == nil, lastTitle != nil, Self.isRunning(.music) || Self.isRunning(.spotify) {
            let since = nothingPlayingSince ?? Date()
            if Date().timeIntervalSince(since) < Self.stopGracePeriod {
                if nothingPlayingSince == nil {
                    nothingPlayingSince = since
                    Task { [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64((Self.stopGracePeriod + 0.5) * 1_000_000_000))
                        self?.poll()
                    }
                }
                return
            }
        }
        nothingPlayingSince = nil

        // 1. Track metadata first — and reload right away. This must NEVER wait on the
        //    artwork lookup below, which can take seconds when the cover isn't local and
        //    we fall back to the network. Otherwise the widget keeps showing the previous
        //    song/album until the next track change.
        let isPlaying = info?.isPlaying ?? false
        if info?.title != lastTitle || isPlaying != lastIsPlaying || !didSyncOnce {
            didSyncOnce   = true
            lastTitle     = info?.title
            lastIsPlaying = isPlaying
            Self.saveToGroup(info)
            WidgetCenter.shared.reloadAllTimelines()
        }

        // 2. Then chase the artwork separately.
        if let info { chaseArtwork(for: info) }
    }

    /// Re-acquires the cover whenever the one on disk doesn't belong to the current track yet.
    /// We never delete the previous artwork, so the widget never flashes to the plain gradient
    /// while waiting, and we reload again once a new cover lands. Attempts per track are
    /// capped (see `artworkRetryDelays`), each a single lookup at a time.
    private func chaseArtwork(for info: TrackInfo) {
        guard info.title != lastArtTitle, let url = artworkURL else { return }
        if info.title != artChaseTitle {
            // New track: fresh retry budget.
            artChaseTitle  = info.title
            artAttempts    = 0
            nextArtAttempt = .distantPast
            artRetryTask?.cancel()
        }
        guard !isFetchingArt, Date() >= nextArtAttempt else { return }
        isFetchingArt = true
        artAttempts += 1

        Task {
            let artSaved = await Task.detached(priority: .userInitiated) {
                MusicPoller.acquireArtwork(info, to: url)
            }.value
            self.isFetchingArt = false
            guard info.title == self.artChaseTitle else { return }  // track moved on meanwhile
            if artSaved {
                self.lastArtTitle = info.title
                WidgetCenter.shared.reloadAllTimelines()
            } else if self.artAttempts <= Self.artworkRetryDelays.count {
                let delay = Self.artworkRetryDelays[self.artAttempts - 1]
                self.nextArtAttempt = Date().addingTimeInterval(delay)
                self.artRetryTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    self?.poll()
                }
            } else {
                self.nextArtAttempt = .distantFuture  // out of retries for this track
            }
        }
    }

    // MARK: AppleScript & network helpers

    private nonisolated static let scriptLock = NSLock()

    /// Runs an AppleScript and returns its text result, or nil on error. NSAppleScript isn't
    /// safe to use from several threads at once, and a button tap, a change event and an
    /// artwork lookup can all fire together — so every script goes through this one at a time.
    private nonisolated static func runAppleScript(_ source: String) -> String? {
        scriptLock.lock()
        defer { scriptLock.unlock() }
        var err: NSDictionary?
        guard let result = NSAppleScript(source: source)?.executeAndReturnError(&err), err == nil
        else { return nil }
        return result.stringValue
    }

    /// Session for artwork lookups with hard time limits. `Data(contentsOf:)` has none, and
    /// on a bad connection (or right after waking from sleep) one hung download used to block
    /// every later cover until the app was restarted, since only one lookup runs at a time.
    private nonisolated static let artworkSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest  = 8
        config.timeoutIntervalForResource = 12
        return URLSession(configuration: config)
    }()

    /// Downloads `url` synchronously (callers already run off the main thread). Returns nil on
    /// any error, timeout or non-200 response.
    private nonisolated static func download(_ url: URL) -> Data? {
        let done = DispatchSemaphore(value: 0)
        var result: Data?
        let task = artworkSession.dataTask(with: url) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200 { result = data }
            done.signal()
        }
        task.resume()
        if done.wait(timeout: .now() + 15) == .timedOut {
            task.cancel()
            return nil
        }
        return result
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
        return NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == bundleID && !$0.isTerminated }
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
        guard let out = runAppleScript(src), !out.isEmpty else { return nil }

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
               let data = download(remote),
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
        guard let out = runAppleScript(src) else { return nil }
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
              let json = download(searchURL),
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
              let data = download(artURL), data.count >= minArtworkBytes else { return nil }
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
