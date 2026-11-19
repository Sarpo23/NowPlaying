import AppKit
import ImageIO
import os.log

private let saverLog = Logger(subsystem: "samuel.NowPlaying", category: "screensaver")

/// Hands the current track to the NowPlaying screen saver (see NowPlayingSaver/). Screen savers
/// run inside macOS's sandboxed host, which can read files but can't run AppleScript, and
/// opening this app's group container from there would raise a privacy prompt nobody can
/// answer while the saver is up. So the app writes what the saver needs — `state.json` and the
/// cover — to a plain folder in Application Support, and the saver just reads it.
@MainActor
final class ScreenSaverBridge {
    /// Must match `NowPlayingSaverView.folder` in the saver.
    nonisolated static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("NowPlaying/ScreenSaver", isDirectory: true)
    }()
    /// One small cover per album of the user's chosen playlist, for the saver's cover wall
    /// when nothing is playing. Must match the saver's `historyFolder`.
    nonisolated static let historyFolder = folder.appendingPathComponent("history", isDirectory: true)
    /// One cover per album the user has actually played (Apple Music or Spotify), newest kept.
    /// Mirrored into `historyFolder` when the wall is set to "songs I've played".
    nonisolated static let playedFolder = folder.appendingPathComponent("played", isDirectory: true)
    private static let maxPlayedCovers = 200

    /// Where the wall's covers come from, chosen in Settings.
    enum WallSource: String { case playlist, played }
    nonisolated static let wallSourceKey = "wallSource"
    nonisolated static var wallSource: WallSource {
        UserDefaults(suiteName: MusicPoller.groupID)?.string(forKey: wallSourceKey)
            .flatMap(WallSource.init(rawValue:)) ?? .playlist
    }
    /// The Apple Music playlist whose albums make up the wall, chosen in Settings.
    nonisolated static let wallPlaylistKey = "wallPlaylist"
    nonisolated static let defaultWallPlaylist = "Llamase 12"
    /// Posted by Settings when the playlist name changes, so the wall resyncs right away.
    nonisolated static let wallPlaylistDidChange = Notification.Name("NowPlayingWallPlaylistDidChange")
    nonisolated static var wallPlaylist: String {
        let name = UserDefaults(suiteName: MusicPoller.groupID)?.string(forKey: wallPlaylistKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? defaultWallPlaylist : name
    }
    /// Whether the saver's backdrop drifts and its card breathes, chosen in Settings (on
    /// unless set otherwise). Handed to the saver in `state.json` like everything else.
    nonisolated static let motionKey = "saverMotion"
    nonisolated static var motionEnabled: Bool {
        UserDefaults(suiteName: MusicPoller.groupID)?.object(forKey: motionKey) as? Bool ?? true
    }
    /// Posted by Settings when a saver option changes, so a running saver picks it up.
    nonisolated static let saverSettingsDidChange = Notification.Name("NowPlayingSaverSettingsDidChange")
    private static let historyEdge = 512
    /// Picks up songs added to (or removed from) the playlist.
    private static let wallSyncInterval: TimeInterval = 30 * 60
    private var wallSyncTimer: Timer?
    private var isSyncingWall = false
    private var syncWallAgain = false   // playlist changed while a sync was running
    private var lastPlayedCover: String?  // album file last recorded into `playedFolder`
    private var idleTimer: Timer?

    private let poller: MusicPoller
    /// Once locked, the app's lock-screen panel draws the player over the saver, so the saver
    /// drops its own copy. It can't tell on its own: the session state isn't visible from
    /// inside its sandbox.
    private var isLocked: Bool = {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }()
    private var coverStamp: Date?
    private var coverName: String?
    /// Bumped on every publish, so a slow progress read can't overwrite a newer state.
    private var generation = 0

    init(poller: MusicPoller) {
        self.poller = poller
    }

    func start() {
        try? FileManager.default.createDirectory(at: Self.historyFolder, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Self.playedFolder, withIntermediateDirectories: true)
        poller.onUpdate { [weak self] _ in self?.publish() }
        // Positions go stale between track changes, so refresh as the saver comes up; and the
        // saver needs to know when the Mac locks (see `isLocked`).
        for name in ["com.apple.screensaver.didstart", "com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] note in
                MainActor.assumeIsolated {
                    if note.name.rawValue == "com.apple.screenIsLocked" { self?.isLocked = true }
                    if note.name.rawValue == "com.apple.screenIsUnlocked" { self?.isLocked = false }
                    self?.publish()
                }
            }
        }
        publish()
        syncWallCovers()
        wallSyncTimer = Timer.scheduledTimer(withTimeInterval: Self.wallSyncInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncWallCovers() }
        }
        wallSyncTimer?.tolerance = 120
        NotificationCenter.default.addObserver(forName: Self.wallPlaylistDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncWallCovers() }
        }
        NotificationCenter.default.addObserver(forName: Self.saverSettingsDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.publish() }
        }
    }

    /// Mirrors the albums of `wallPlaylist` into `historyFolder`: covers for new albums are
    /// fetched one at a time in the background, and albums no longer in the playlist dropped.
    /// Does nothing while Music isn't running, rather than wiping the wall.
    private func syncWallCovers() {
        guard !isSyncingWall else { syncWallAgain = true; return }
        isSyncingWall = true
        let playlist = Self.wallPlaylist
        let source = Self.wallSource
        Task.detached(priority: .background) {
            defer {
                Task { @MainActor in
                    self.isSyncingWall = false
                    if self.syncWallAgain { self.syncWallAgain = false; self.syncWallCovers() }
                }
            }
            if source == .played {
                Self.mirrorPlayedCovers()
                return
            }
            guard let tracks = MusicPoller.playlistAlbums(named: playlist) else {
                saverLog.notice("cover wall: playlist \(playlist, privacy: .public) not found or Music not running")
                return
            }
            let fm = FileManager.default
            var wanted: [String: (album: String, artist: String)] = [:]
            for track in tracks {
                let name = Self.coverFileName(album: track.album, artist: track.artist)
                if wanted[name] == nil { wanted[name] = track }
            }
            let scratch = fm.temporaryDirectory.appendingPathComponent("nowplaying-wall.jpg")
            var added = 0
            for (name, track) in wanted {
                let dest = Self.historyFolder.appendingPathComponent(name)
                guard !fm.fileExists(atPath: dest.path),
                      let data = await MusicPoller.playlistAlbumArtwork(playlist: playlist, album: track.album,
                                                                        artist: track.artist, scratch: scratch),
                      Self.storeThumbnail(of: data, at: dest) else { continue }
                added += 1
            }
            try? fm.removeItem(at: scratch)
            var removed = 0
            for file in (try? fm.contentsOfDirectory(atPath: Self.historyFolder.path)) ?? [] where wanted[file] == nil {
                try? fm.removeItem(at: Self.historyFolder.appendingPathComponent(file))
                removed += 1
            }
            saverLog.notice("cover wall: \(wanted.count, privacy: .public) albums, \(added, privacy: .public) added, \(removed, privacy: .public) removed")
        }
    }

    private func publish() {
        generation += 1
        let gen = generation
        copyCoverIfChanged()
        recordPlayedCover()
        idleTimer?.invalidate()
        guard let info = poller.activeTrack else {
            write(["hasTrack": false, "locked": isLocked])
            return
        }
        // Paused but not idle yet: publish again the moment it turns idle, so a running saver
        // drops the song card and shows just the cover wall.
        if let pausedSince = poller.pausedSince {
            let remaining = MusicPoller.idleAfter - Date().timeIntervalSince(pausedSince)
            idleTimer = Timer.scheduledTimer(withTimeInterval: max(remaining, 1) + 1, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.publish() }
            }
        }
        let cover = coverName
        Task {
            let progress = await Task.detached(priority: .utility) {
                MusicPoller.fetchProgress(from: info.source)
            }.value
            guard gen == generation else { return }
            var state: [String: Any] = [
                "hasTrack": true,
                "locked": isLocked,
                "title": info.title,
                "artist": info.artist,
                "album": info.album,
                "isPlaying": info.isPlaying,
                "source": info.source.rawValue,
                "output": LockScreenPlayer.outputDeviceSymbol(),
                "position": progress?.position ?? 0,
                "duration": progress?.duration ?? 0,
                "sampledAt": Date().timeIntervalSince1970,
            ]
            if let cover { state["cover"] = cover }
            if let favorite = progress?.favorite { state["favorite"] = favorite }
            write(state)
        }
    }

    /// Copies the sharpest cover available under a fresh name whenever it changes, so the
    /// saver only has to compare names to know when to reload it.
    private func copyCoverIfChanged() {
        let fm = FileManager.default
        let source = [poller.largeArtworkURL, poller.artworkURL]
            .compactMap { $0 }
            .first { fm.fileExists(atPath: $0.path) }
        guard let source,
              let stamp = try? source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              stamp != coverStamp else { return }
        let name = "cover-\(Int(stamp.timeIntervalSince1970 * 1000)).jpg"
        let dest = Self.folder.appendingPathComponent(name)
        if !fm.fileExists(atPath: dest.path) {
            guard (try? fm.copyItem(at: source, to: dest)) != nil else { return }
        }
        coverStamp = stamp
        coverName = name
        // Safe to drop the old ones now: the saver keeps whatever cover it already loaded.
        let files = (try? fm.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix("cover-") && file.lastPathComponent != name {
            try? fm.removeItem(at: file)
        }
    }

    /// Saves the playing album's cover into `playedFolder` once its artwork has landed (works
    /// the same for Apple Music and Spotify, since both go through the poller's artwork.jpg).
    /// Replaying an album bumps it to newest; beyond `maxPlayedCovers` the oldest are dropped.
    private func recordPlayedCover() {
        guard let info = poller.current, info.isPlaying, !info.album.isEmpty,
              poller.lastArtTrack == info.key, let art = poller.artworkURL else { return }
        let name = Self.coverFileName(album: info.album, artist: info.artist)
        guard name != lastPlayedCover else { return }
        lastPlayedCover = name
        let mirror = Self.wallSource == .played
        Task.detached(priority: .background) {
            let fm = FileManager.default
            let dest = Self.playedFolder.appendingPathComponent(name)
            if fm.fileExists(atPath: dest.path) {
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dest.path)
            } else {
                guard let data = try? Data(contentsOf: art), Self.storeThumbnail(of: data, at: dest) else { return }
            }
            let files = (try? fm.contentsOfDirectory(at: Self.playedFolder,
                                                     includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            if files.count > Self.maxPlayedCovers {
                let byAge = files.sorted {
                    let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return a < b
                }
                byAge.prefix(files.count - Self.maxPlayedCovers).forEach { try? fm.removeItem(at: $0) }
            }
            if mirror { Self.mirrorPlayedCovers() }
        }
    }

    /// Makes `historyFolder` (what the saver shows) match `playedFolder`.
    nonisolated private static func mirrorPlayedCovers() {
        let fm = FileManager.default
        let played = Set((try? fm.contentsOfDirectory(atPath: playedFolder.path)) ?? [])
        let shown = Set((try? fm.contentsOfDirectory(atPath: historyFolder.path)) ?? [])
        for name in played.subtracting(shown) {
            try? fm.copyItem(at: playedFolder.appendingPathComponent(name), to: historyFolder.appendingPathComponent(name))
        }
        for name in shown.subtracting(played) {
            try? fm.removeItem(at: historyFolder.appendingPathComponent(name))
        }
        saverLog.notice("cover wall: \(played.count, privacy: .public) played albums")
    }

    /// A stable file name per album. Grouped by main artist: tracks of one album often each
    /// list different featured artists ("Mora & Sech", "Mora & Dei V"…) and would otherwise
    /// each get a tile.
    nonisolated private static func coverFileName(album: String, artist: String) -> String {
        let key = (album + "|" + mainArtist(artist)).lowercased()
        let hash = key.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }  // FNV-1a
        return String(format: "album-%016llx.jpg", hash)
    }

    /// Writes `data` as a JPEG no larger than `historyEdge` per side.
    nonisolated private static func storeThumbnail(of data: Data, at dest: URL) -> Bool {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: historyEdge,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let jpeg = NSBitmapImageRep(cgImage: image)
                  .representation(using: .jpeg, properties: [.compressionFactor: 0.85])
        else { return false }
        return (try? jpeg.write(to: dest, options: .atomic)) != nil
    }

    /// "Mora & Sech" → "Mora", "Dei V feat. X" → "Dei V".
    nonisolated private static func mainArtist(_ artist: String) -> String {
        artist.components(separatedBy: CharacterSet(charactersIn: "&,")).first?
            .components(separatedBy: " feat").first?
            .trimmingCharacters(in: .whitespaces) ?? artist
    }

    private func write(_ state: [String: Any]) {
        var state = state
        state["motion"] = Self.motionEnabled
        guard let data = try? JSONSerialization.data(withJSONObject: state) else { return }
        do {
            try data.write(to: Self.folder.appendingPathComponent("state.json"), options: .atomic)
        } catch {
            saverLog.error("state write failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
