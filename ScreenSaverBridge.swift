import AppKit
import ImageIO
import os.log

private nonisolated let saverLog = Logger(subsystem: "samuel.NowPlaying", category: "screensaver")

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
    private nonisolated static let maxPlayedCovers = 200

    /// Where the wall's covers come from, chosen in Settings.
    enum WallSource: String { case playlist, played }
    private nonisolated(unsafe) static let groupDefaults = UserDefaults(suiteName: MusicPoller.groupID)
    nonisolated static let wallSourceKey = "wallSource"
    nonisolated static var wallSource: WallSource {
        groupDefaults?.string(forKey: wallSourceKey)
            .flatMap(WallSource.init(rawValue:)) ?? .played
    }
    /// The Apple Music playlist whose albums make up the wall, chosen in Settings.
    nonisolated static let wallPlaylistKey = "wallPlaylist"
    nonisolated static let defaultWallPlaylist = ""
    /// Posted by Settings when the playlist name changes, so the wall resyncs right away.
    nonisolated static let wallPlaylistDidChange = Notification.Name("NowPlayingWallPlaylistDidChange")
    nonisolated static var wallPlaylist: String {
        groupDefaults?.string(forKey: wallPlaylistKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    /// Whether the saver's backdrop drifts, chosen in Settings (on unless set otherwise).
    /// Handed to the saver in `state.json` like everything else.
    nonisolated static let motionKey = "saverMotion"
    nonisolated static var motionEnabled: Bool {
        groupDefaults?.object(forKey: motionKey) as? Bool ?? true
    }
    private nonisolated static var lockScreenPlayerEnabled: Bool {
        groupDefaults?.object(forKey: LockScreenPlayer.enabledKey) as? Bool ?? true
    }
    /// Posted by Settings when a saver option changes, so a running saver picks it up.
    nonisolated static let saverSettingsDidChange = Notification.Name("NowPlayingSaverSettingsDidChange")
    private nonisolated static let historyEdge = 512
    /// Picks up songs added to (or removed from) the playlist.
    private static let wallSyncInterval: TimeInterval = 30 * 60
    private static let failedWallAlbumTTL: TimeInterval = 24 * 60 * 60
    private var wallSyncTimer: Timer?
    private var isSyncingWall = false
    private var syncWallAgain = false   // playlist changed while a sync was running
    private var failedWallAlbums: [String: Date] = [:]
    private var lastPlayedCover: String?  // album file last recorded into `playedFolder`
    private var idleTimer: Timer?

    private let poller: MusicPoller
    /// Once locked (and the lock-screen player is enabled), the app's lock-screen panel draws
    /// the player over the saver, so the saver drops its own copy.
    private var isLocked: Bool = {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }()
    private var isSaverRunning = false
    private var screensAsleep = false
    private var lockHidesCard: Bool { isLocked && Self.lockScreenPlayerEnabled }
    /// True only while the saver's own card is visible on an awake display (once locked with
    /// the lock-screen player on, the app's panel replaces the saver's card).
    private var saverNeedsLiveProgress: Bool { isSaverRunning && !screensAsleep && !lockHidesCard }
    /// While the saver shows its own card and music plays, the position is published again
    /// every few seconds: a restart with the keyboard's previous key posts no event, and the
    /// saver's bar kept going from the old spot.
    private var saverResync: Timer?
    private static let saverResyncInterval: TimeInterval = 3

    private func updateSaverResync() {
        let shouldRun = saverNeedsLiveProgress && poller.activeTrack?.isPlaying == true
        if shouldRun {
            guard saverResync == nil else { return }
            let timer = Timer.scheduledTimer(withTimeInterval: Self.saverResyncInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.saverNeedsLiveProgress, self.poller.activeTrack?.isPlaying == true else {
                        self?.updateSaverResync()
                        return
                    }
                    self.publish()
                }
            }
            timer.tolerance = 0.5
            saverResync = timer
        } else {
            saverResync?.invalidate()
            saverResync = nil
        }
    }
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
        // The saver's bar too: republish with a fresh position when the song jumps.
        poller.onPlayerEvent { [weak self] in
            guard let self, self.saverNeedsLiveProgress else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, self.saverNeedsLiveProgress else { return }
                self.publish()
            }
        }
        // Positions go stale between track changes, so refresh as the saver comes up; and the
        // saver needs to know when the Mac locks (see `isLocked`).
        let events = [
            "com.apple.screensaver.didstart",
            "com.apple.screensaver.willstop",
            "com.apple.screensaver.didstop",
            "samuel.NowPlaying.saverDidStop",
            "com.apple.screenIsLocked",
            "com.apple.screenIsUnlocked",
        ]
        for name in events {
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    switch note.name.rawValue {
                    case "com.apple.screensaver.didstart":
                        self.isSaverRunning = true
                    case "com.apple.screensaver.willstop", "com.apple.screensaver.didstop", "samuel.NowPlaying.saverDidStop":
                        self.isSaverRunning = false
                    case "com.apple.screenIsLocked":
                        self.isLocked = true
                    case "com.apple.screenIsUnlocked":
                        self.isLocked = false
                        self.isSaverRunning = false
                    default: break
                    }
                    self.updateSaverResync()
                    self.publish()
                }
            }
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.screensAsleep = true
                self.updateSaverResync()
            }
        }
        ws.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.screensAsleep = false
                if self.isLocked { self.isSaverRunning = false }
                self.updateSaverResync()
                self.publish()
            }
        }
        publish()
        syncWallCovers()
        wallSyncTimer = Timer.scheduledTimer(withTimeInterval: Self.wallSyncInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.screensAsleep, Self.wallSource == .playlist else { return }
                self.syncWallCovers()
            }
        }
        wallSyncTimer?.tolerance = 120
        NotificationCenter.default.addObserver(forName: Self.wallPlaylistDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.failedWallAlbums.removeAll()
                self?.syncWallCovers()
            }
        }
        NotificationCenter.default.addObserver(forName: Self.saverSettingsDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateSaverResync()
                self?.publish()
            }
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
        let now = Date()
        let skipFailed = Set(failedWallAlbums.compactMap { key, date in
            now.timeIntervalSince(date) < Self.failedWallAlbumTTL ? key : nil
        })
        Task.detached(priority: .background) {
            var newlyFailed: [String] = []
            defer {
                let failedSnapshot = newlyFailed
                Task { @MainActor in
                    let stamp = Date()
                    for name in failedSnapshot { self.failedWallAlbums[name] = stamp }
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
                guard !fm.fileExists(atPath: dest.path), !skipFailed.contains(name) else { continue }
                if let data = await MusicPoller.playlistAlbumArtwork(playlist: playlist, album: track.album,
                                                                     artist: track.artist, scratch: scratch),
                   Self.storeThumbnail(of: data, at: dest) {
                    added += 1
                } else {
                    newlyFailed.append(name)
                }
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
        let lockHidesCard = self.lockHidesCard
        recordPlayedCover()
        idleTimer?.invalidate()
        updateSaverResync()
        guard let info = poller.activeTrack else {
            write(["hasTrack": false, "locked": lockHidesCard])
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
        let needsLiveProgress = saverNeedsLiveProgress
        let coverCandidate = latestCoverSource()
        let prevStamp = coverStamp
        let prevCoverName = coverName
        Task {
            // Copy cover off MainActor if changed, and only query AppleScript progress /
            // CoreAudio output when the saver or lock screen can actually display it.
            let (resolvedCover, resolvedStamp, progress) = await Task.detached(priority: .utility) {
                var name = prevCoverName
                var stamp = prevStamp
                if let (src, srcStamp) = coverCandidate, srcStamp != prevStamp {
                    let nextName = "cover-\(Int(srcStamp.timeIntervalSince1970 * 1000)).jpg"
                    let dest = Self.folder.appendingPathComponent(nextName)
                    let fm = FileManager.default
                    if fm.fileExists(atPath: dest.path) || (try? fm.copyItem(at: src, to: dest)) != nil {
                        name = nextName
                        stamp = srcStamp
                    }
                }
                let prog = needsLiveProgress ? MusicPoller.fetchProgress(from: info.source) : nil
                return (name, stamp, prog)
            }.value
            guard gen == generation else { return }
            let output = needsLiveProgress ? LockScreenPlayer.outputDeviceSymbol() : "laptopcomputer"
            coverStamp = resolvedStamp
            coverName = resolvedCover
            var state: [String: Any] = [
                "hasTrack": true,
                "locked": lockHidesCard,
                "title": info.title,
                "artist": info.artist,
                "album": info.album,
                "isPlaying": info.isPlaying,
                "source": info.source.rawValue,
                // Starred songs show in gold (the saver's halo, glow and bar).
                "golden": MusicPoller.isGolden(info),   // Latin Grammy winners only
                "red": MusicPoller.isRed(info),         // Mar Mejía: red instead of gold
                // "Escrita por Vibarco" under the title when he wrote the song.
                "credit": LatinGrammy.vibarcoCredit(title: info.title, artist: info.artist, composer: info.composer) ?? "",
                "output": output,
                "position": progress?.position ?? 0,
                "duration": progress?.duration ?? 0,
                "sampledAt": Date().timeIntervalSince1970,
            ]
            if let resolvedCover { state["cover"] = resolvedCover }
            if let favorite = progress?.favorite { state["favorite"] = favorite }
            write(state)
            // Remove older cover-*.jpg files ONLY after state.json points at the new cover,
            // and only delete files strictly older than `keep` so rapid skips can't race.
            if let keep = resolvedCover, keep != prevCoverName {
                Task.detached(priority: .background) {
                    let fm = FileManager.default
                    let files = (try? fm.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
                    for file in files {
                        let name = file.lastPathComponent
                        guard name.hasPrefix("cover-"), name != keep,
                              name.count < keep.count || (name.count == keep.count && name < keep)
                        else { continue }
                        try? fm.removeItem(at: file)
                    }
                }
            }
        }
    }

    private func latestCoverSource() -> (URL, Date)? {
        let fm = FileManager.default
        let source = [poller.largeArtworkURL, poller.artworkURL]
            .compactMap { $0 }
            .first { fm.fileExists(atPath: $0.path) }
        guard let source,
              let stamp = try? source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else { return nil }
        return (source, stamp)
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
        let syncBusy = isSyncingWall
        Task.detached(priority: .background) {
            let artData = try? Data(contentsOf: art)
            let fm = FileManager.default
            let dest = Self.playedFolder.appendingPathComponent(name)
            let existed = fm.fileExists(atPath: dest.path)
            if existed {
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dest.path)
                if mirror && !syncBusy {
                    let shown = Self.historyFolder.appendingPathComponent(name)
                    if !fm.fileExists(atPath: shown.path) {
                        try? fm.copyItem(at: dest, to: shown)
                    }
                }
                return
            }
            guard let artData, Self.storeThumbnail(of: artData, at: dest) else { return }
            var pruned: [String] = []
            let files = (try? fm.contentsOfDirectory(at: Self.playedFolder,
                                                     includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            if files.count > Self.maxPlayedCovers {
                let byAge = files.sorted {
                    let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return a < b
                }
                for old in byAge.prefix(files.count - Self.maxPlayedCovers) {
                    try? fm.removeItem(at: old)
                    pruned.append(old.lastPathComponent)
                }
            }
            guard mirror else { return }
            if syncBusy {
                Task { @MainActor in self.syncWallAgain = true }
            } else {
                let shown = Self.historyFolder.appendingPathComponent(name)
                if !fm.fileExists(atPath: shown.path) {
                    try? fm.copyItem(at: dest, to: shown)
                }
                for oldName in pruned {
                    try? fm.removeItem(at: Self.historyFolder.appendingPathComponent(oldName))
                }
            }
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
