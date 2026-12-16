import AppKit
import CoreGraphics
import ImageIO
import MediaPlayer
import WidgetKit
import os
import os.log

private nonisolated let artLog = Logger(subsystem: "samuel.NowPlaying", category: "artwork")
private nonisolated let playbackLog = Logger(subsystem: "samuel.NowPlaying", category: "playback")

nonisolated struct TrackKey: Equatable, Sendable {
    let title: String
    let artist: String
    let album: String
}

nonisolated struct TrackInfo: Sendable {
    let title: String
    let artist: String
    let album: String
    let isPlaying: Bool
    let source: Source
    /// Spotify hands out a remote artwork URL (Apple Music exposes raw bytes instead, so
    /// this stays nil for Music).
    let artworkURLString: String?
    /// Starred (favourited) in Apple Music — such songs show in gold. Always false for
    /// Spotify, whose scripting doesn't tell liked songs.
    var isFavorite: Bool = false
    /// Who wrote it (Apple Music only; often empty for streamed songs not in the library).
    /// Used for the Latin Grammy gold: songwriters win too.
    var composer: String = ""

    var key: TrackKey { TrackKey(title: title, artist: artist, album: album) }
}

@MainActor
class MusicPoller: NSObject {
    nonisolated static let groupID = "88C626N4HN.samuel.NowPlaying"
    private nonisolated(unsafe) static let groupDefaults = UserDefaults(suiteName: groupID)

    /// Music and Spotify announce every play/pause/track change with a distributed
    /// notification, so the app reacts to those instead of asking the players over and over.
    /// Constant AppleScript polling (it used to run every 1.5 s) kept both this app and the
    /// player awake for the whole song and was the main battery drain. This slow timer is
    /// only a safety net for a missed event, and keeps the widget's heartbeat fresh.
    private static let safetyPollInterval: TimeInterval = 60

    /// Stepped backoff before each artwork retry when a track's cover couldn't be found.
    /// Fast initial retries catch streamed covers within 1–2 s without hammering AppleScript
    /// and MediaRemote 15 times in a row when a track has no artwork.
    private static let artworkRetryDelays: [TimeInterval] = [1, 1, 2, 2, 3, 5, 10, 20, 60]
    /// The catalog lookup (network) only runs on these attempts (1-based) unless it already
    /// returned a clean HTTP 200 with no matching album for this track.
    private static let catalogAttempts: Set<Int> = [1, 5]
    /// The album the cover on disk belongs to.
    private var lastArtAlbum: String?
    /// After this many failed attempts (about two seconds) the neutral cover goes up.
    private static let placeholderAfterAttempts = 2

    /// How long "nothing playing" must persist, while the player is still open, before the
    /// widget hides the track and buttons. See `apply`.
    private static let stopGracePeriod: TimeInterval = 4

    /// How close to a track change a pause must land to count as the player pausing itself.
    /// See `resumingSelfPause`.
    private static let selfPauseWindow: TimeInterval = 1.5

    private var safetyTimer: Timer?
    private var screensAsleep = false
    private var screensSleptAt: Date?
    private var isPolling = false
    private var pollAgain = false          // an event arrived while a poll was in flight
    private var lastTrack: TrackKey?
    private var lastIsPlaying = false
    /// The player the last published track came from (see `resumingSelfPause`).
    private var lastTrackSource: Source?
    private var lastIsFavorite = false
    /// Play state the widget optimistically wrote to UserDefaults on a button tap; used only
    /// to skip a duplicate widget reload on resume without suppressing LockScreen/Saver updates.
    private var optimisticWidgetPlayState: Bool?
    /// False until the first poll has written its result to the group. The first save must be
    /// unconditional: after a reboot the group still holds the previous session's track, and
    /// "nothing playing now" vs. "nothing playing in memory" looks like no change — which left
    /// the widget showing a song from before shutdown.
    private var didSyncOnce = false
    private(set) var lastArtTrack: TrackKey?  // track the current artwork.jpg belongs to
    private var lastArtURL: String?           // Spotify cover URL currently on disk
    private var artChaseTrack: TrackKey? {    // track the artwork attempts below belong to
        didSet {
            let wanted = artChaseTrack
            Self.wantedArtTrack.withLock { $0 = wanted }
        }
    }
    /// `artChaseTrack`, readable from the background artwork work: a lookup for a song that's
    /// no longer the one wanted stops at once, so skipping songs doesn't queue up seconds of
    /// asking for covers nobody will see (it made the widget lag a song or two behind).
    private nonisolated static let wantedArtTrack = OSAllocatedUnfairLock<TrackKey?>(initialState: nil)
    private nonisolated static func isStillWanted(_ key: TrackKey) -> Bool {
        wantedArtTrack.withLock { $0 == key }
    }
    private var catalogEmptyTrack: TrackKey?  // track for which iTunes returned 200 with no match
    private var artStyleGeneration = 0
    private var artAttempts = 0
    private var nextArtAttempt = Date.distantPast
    private var isFetchingArt = false
    private var artRetryTask: Task<Void, Never>?
    private var refineTask: Task<Void, Never>?
    private var stopGraceTask: Task<Void, Never>?
    /// When the player first reported "nothing playing" while still open (see `apply`).
    private var nothingPlayingSince: Date?
    private var lastSource: Source = .music  // which app the buttons should control
    private var lastTrackChange = Date.distantPast
    private var lastUserPlayPause = Date.distantPast  // play/pause pressed in the widget or lock screen
    private var lastAutoResume = Date.distantPast
    private var notifyTokens: [Int32] = []
    private var isClaimingMediaKeys = false
    private var claimGeneration = 0
    private var claimTask: Task<Void, Never>?

    /// The track as of the last poll that got through the stop grace period (nil = nothing).
    private(set) var current: TrackInfo?

    /// After this long paused (or stopped), the lock screen and screen saver stop showing the
    /// paused song and leave just the background — a song paused long ago isn't "now playing".
    /// Chosen in Settings; half an hour unless set otherwise.
    nonisolated static var idleAfter: TimeInterval {
        let minutes = groupDefaults?.integer(forKey: idleMinutesKey) ?? 0
        return TimeInterval(minutes > 0 ? minutes : 30) * 60
    }
    nonisolated static let idleMinutesKey = "idleMinutes"

    /// Settings → Widget → "Cover": "song" (default) for the song's own cover, the one the
    /// player shows; "album" for the album's cover from the library (Apple Music). The two
    /// differ for singles that sit inside an album in the library.
    nonisolated static let coverStyleKey = "coverStyle"
    nonisolated static var prefersAlbumCover: Bool { groupDefaults?.string(forKey: coverStyleKey) == "album" }
    /// Posted by Settings when the cover style changes, so the current cover is fetched again.
    static let coverStyleDidChange = Notification.Name("samuel.NowPlaying.coverStyleDidChange")

    /// Settings → Widget → "Gold for starred songs" (on unless switched off).
    nonisolated static let goldForFavoritesKey = "goldForFavorites"
    nonisolated static var goldForFavorites: Bool {
        groupDefaults?.object(forKey: goldForFavoritesKey) as? Bool ?? true
    }
    /// A starred song shows in gold — when the setting allows it. (Not used in the Latin Grammy
    /// edition: there only winners' songs go gold, see `isGolden`.)
    nonisolated static func showsGold(favorite: Bool) -> Bool { favorite && goldForFavorites }
    /// Latin Grammy edition: a song goes gold (with a trophy on the widget) when an artist or a
    /// songwriter of it is a Latin Grammy winner — not for starred songs — and the gold switch
    /// in Settings is on.
    nonisolated static func isGolden(_ info: TrackInfo) -> Bool {
        goldForFavorites && (LatinGrammy.isGolden(title: info.title, artist: info.artist, composer: info.composer)
                             || isRed(info))
    }
    /// Gift edition: songs by or featuring Mar Mejía (Vibarco's bride) get the highlight in red
    /// — red wins over gold when both apply.
    nonisolated static func isRed(_ info: TrackInfo) -> Bool {
        goldForFavorites && LatinGrammy.featuresMarMejia(info.artist)
    }
    /// Posted by Settings when that switch changes, so everything redraws with or without gold.
    static let goldSettingDidChange = Notification.Name("samuel.NowPlaying.goldSettingDidChange")
    /// When playback last stopped; nil while playing.
    private(set) var pausedSince: Date?
    private var pausedTrack: TrackKey?

    /// The track worth showing right now: nil when nothing is loaded or it's been paused for
    /// longer than `idleAfter`.
    var activeTrack: TrackInfo? {
        guard let current else { return nil }
        if let pausedSince, Date().timeIntervalSince(pausedSince) >= Self.idleAfter { return nil }
        return current
    }
    /// Called whenever the track, play state or artwork changes — the lock-screen player and
    /// the screen-saver bridge follow the same events as the widget instead of asking the
    /// players themselves.
    private var updateHandlers: [(TrackInfo?) -> Void] = []

    func onUpdate(_ handler: @escaping (TrackInfo?) -> Void) {
        updateHandlers.append(handler)
    }

    var artworkURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: Self.groupID)?
            .appendingPathComponent("artwork.jpg")
    }

    /// Same cover at near full resolution, for the lock-screen wallpaper (the widget-sized
    /// copy above would look soft stretched across a whole display).
    var largeArtworkURL: URL? {
        artworkURL.map { Self.largeArtworkURL(next: $0) }
    }

    private nonisolated static func largeArtworkURL(next url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("artwork_large.jpg")
    }

    func start() {
        NotificationCenter.default.addObserver(forName: Self.goldSettingDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Rewrite the widget's state and tell the lock screen and saver, gold or not.
                Self.saveToGroup(self.current)
                self.reloadWidget()
                self.updateHandlers.forEach { $0(self.current) }
            }
        }
        NotificationCenter.default.addObserver(forName: Self.coverStyleDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.artStyleGeneration += 1
                guard let current = self.current else { return }
                // Fetch the current song's cover again, the other way.
                self.refineTask?.cancel()
                self.refineTask = nil
                self.lastArtTrack = nil
                self.artChaseTrack = nil
                self.chaseArtwork(for: current)
            }
        }
        listenForCommands()
        listenForPlayerChanges()
        poll()
        startSafetyTimer()
    }

    private func startSafetyTimer() {
        guard !screensAsleep, safetyTimer == nil else { return }
        let timer = Timer(timeInterval: Self.safetyPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = 15
        RunLoop.main.add(timer, forMode: .common)
        safetyTimer = timer
    }

    private func stopSafetyTimer() {
        safetyTimer?.invalidate()
        safetyTimer = nil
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
        ws.addObserver(self, selector: #selector(screensDidSleep(_:)),
                       name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(screensDidWake(_:)),
                       name: NSWorkspace.screensDidWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(screensDidWake(_:)),
                       name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func screensDidSleep(_ note: Notification) {
        screensAsleep = true
        screensSleptAt = Date()
        stopSafetyTimer()
    }

    @objc private func screensDidWake(_ note: Notification) {
        let now = Date()
        let sleptFor = screensSleptAt.map { now.timeIntervalSince($0) } ?? 0
        let lastBeat = Self.groupDefaults?.double(forKey: "appHeartbeat") ?? 0
        let beatAge = now.timeIntervalSince1970 - lastBeat
        screensAsleep = false
        screensSleptAt = nil
        // Refresh the heartbeat immediately on wake (both display wake and full system wake)
        // so WidgetKit never sees a stale heartbeat after sleep.
        Self.groupDefaults?.set(now.timeIntervalSince1970, forKey: "appHeartbeat")
        startSafetyTimer()
        poll()
        // If displays or system slept long enough that WidgetKit's heartbeat check (< 300 s)
        // or 30-min timeline may have gone stale, force a widget reload even when idle.
        if sleptFor >= 240 || beatAge >= 240 {
            reloadWidget()
        }
    }

    @objc private func playerDidChange(_ note: Notification) {
        poll()
        // The player also posts this when the song merely jumps (restarted with the keyboard's
        // previous key, AirPods, the Music app…): nothing about the track changes then, so the
        // update handlers stay quiet, but the progress shown on the lock screen and saver must
        // be read again.
        playerEventHandlers.forEach { $0() }
    }

    private var playerEventHandlers: [() -> Void] = []
    /// Called on every player notification, even when the track and play state are unchanged.
    func onPlayerEvent(_ handler: @escaping () -> Void) {
        playerEventHandlers.append(handler)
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
                // Never send a bare `tell` to a quit player — that would launch it. Poll instead
                // so the widget immediately reconciles any optimistic toggle and clears stale state.
                guard Self.isRunning(self.lastSource) else {
                    self.poll()
                    return
                }
                let src = "tell application \"\(self.lastSource.rawValue)\" to \(action)"
                if isPlayPause { self.lastUserPlayPause = Date() }
                self.executeAppleScript(src, optimisticToggle: isPlayPause)
            }
            notifyTokens.append(token)
        }
    }

    /// Brings up the app the music is playing in — where a click on the widget's song leads —
    /// showing the song itself when Music can find it in the library.
    func openPlayer() {
        let source = lastSource
        guard let bundleID = Self.bundleIDs[source],
              let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        NSWorkspace.shared.openApplication(at: app, configuration: .init()) { _, _ in
            guard source == .music else { return }
            _ = MusicPoller.runAppleScript("""
            tell application "Music"
                try
                    reveal current track
                end try
            end tell
            """)
        }
    }

    private func executeAppleScript(_ src: String, optimisticToggle: Bool = false) {
        if optimisticToggle {
            // The widget's button already flipped "isPlaying" in UserDefaults and triggered a
            // WidgetKit reload. Record that separately (instead of mutating `lastIsPlaying`) so
            // `apply` still notifies LockScreenPlayer/ScreenSaverBridge and writes `pausedSince`.
            optimisticWidgetPlayState = !lastIsPlaying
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

    /// Sends a player command ("playpause", "next track", "previous track") to whichever app
    /// is playing. Unlike the widget's Darwin notifications there's no optimistic flip here:
    /// the widget's shared state wasn't touched, so the polls that follow must see the change.
    func perform(_ action: String) {
        guard Self.isRunning(lastSource) else {
            poll()
            return
        }
        if action == "playpause" { lastUserPlayPause = Date() }
        executeAppleScript("tell application \"\(lastSource.rawValue)\" to \(action)")
    }

    /// Jumps to `seconds` within the current track.
    func seek(to seconds: Double) {
        guard Self.isRunning(lastSource) else {
            poll()
            return
        }
        let clamped = max(seconds, 0)
        executeAppleScript("tell application \"\(lastSource.rawValue)\" to set player position to \(clamped)")
    }

    /// Jumps straight to an upcoming track from the Up Next overlay: via MediaRemote's queue
    /// command when the item carries a queue identifier, falling back to Music's playlist index
    /// or stepping forward in the active player.
    func playUpcoming(_ item: UpcomingTrack) {
        let source = lastSource
        Task.detached(priority: .userInitiated) {
            var handled = false
            if let itemID = item.contentItemID, !itemID.isEmpty {
                handled = MusicPoller.mediaRemotePlayItem(itemID, source: source)
            }
            if !handled, MusicPoller.isRunning(source) {
                if source == .music, let idx = item.playlistIndex {
                    _ = MusicPoller.runAppleScript("""
                    tell application "Music"
                        try
                            play track \(idx) of current playlist
                        on error
                            repeat \(max(item.offset, 1)) times
                                next track
                            end repeat
                        end try
                    end tell
                    """)
                } else if item.offset > 0 {
                    _ = MusicPoller.runAppleScript("""
                    tell application "\(source.rawValue)"
                        repeat \(item.offset) times
                            next track
                        end repeat
                    end tell
                    """)
                }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            await MainActor.run { [weak self] in self?.poll() }
            try? await Task.sleep(nanoseconds: 500_000_000)
            await MainActor.run { [weak self] in self?.poll() }
        }
    }

    /// The keyboard's play key goes to whichever app played last (say, a paused YouTube video
    /// in Chrome), not to the song the saver and lock screen are showing. Instead of briefly
    /// playing Apple Music/Spotify (which opened CoreAudio and pulled AirPods away from the
    /// user's iPhone/iPad via Automatic Switching), check whether the shown player already owns
    /// Now Playing; if another app does, temporarily register `MPRemoteCommandCenter` +
    /// `MPNowPlayingInfoCenter` with zero audio output and forward any Play/Next/Previous press
    /// straight to the shown player.
    func claimMediaKeys() {
        guard let info = current, !info.isPlaying, Self.isRunning(info.source) else { return }
        if isClaimingMediaKeys {
            updateClaimedNowPlayingInfo(for: info)
            return
        }
        claimGeneration += 1
        let gen = claimGeneration
        let source = info.source
        claimTask?.cancel()
        claimTask = Task { [weak self] in
            let alreadyOwns = await Task.detached(priority: .userInitiated) {
                MusicPoller.mediaRemoteOwnsNowPlaying(source: source)
            }.value
            guard let self, !Task.isCancelled, gen == self.claimGeneration else { return }
            self.claimTask = nil
            guard !alreadyOwns, let current = self.current, !current.isPlaying, Self.isRunning(current.source) else { return }
            self.activateSilentMediaKeyClaim(for: current)
        }
    }

    /// Releases the silent `MPRemoteCommandCenter` claim (on unlock, when playback starts, or
    /// when the lock-screen card hides), letting macOS restore the previous Now Playing client.
    func releaseMediaKeys() {
        claimGeneration += 1
        claimTask?.cancel()
        claimTask = nil
        guard isClaimingMediaKeys else { return }
        isClaimingMediaKeys = false
        Self.setNowPlayingOverride(false)
        let cc = MPRemoteCommandCenter.shared()
        for cmd in [cc.playCommand, cc.togglePlayPauseCommand, cc.pauseCommand, cc.nextTrackCommand, cc.previousTrackCommand] {
            cmd.removeTarget(nil)
            cmd.isEnabled = false
        }
        let center = MPNowPlayingInfoCenter.default()
        center.playbackState = .stopped
        center.nowPlayingInfo = nil
    }

    /// Claims Now Playing in `mediaremoted` while staying `.paused` (never `.playing`) via
    /// `MRMediaRemoteSetNowPlayingApplicationOverrideEnabled`. Avoiding `.playing` prevents
    /// `audioaccessoryd` from switching AirPods away from the user's iPhone/iPad.
    private static let nowPlayingOverrideFn: (@convention(c) (Bool) -> Void)? = {
        guard let lib = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY),
              let sym = dlsym(lib, "MRMediaRemoteSetNowPlayingApplicationOverrideEnabled") else { return nil }
        return unsafeBitCast(sym, to: (@convention(c) (Bool) -> Void).self)
    }()

    private static func setNowPlayingOverride(_ enabled: Bool) {
        nowPlayingOverrideFn?(enabled)
    }

    private func activateSilentMediaKeyClaim(for info: TrackInfo) {
        isClaimingMediaKeys = true
        let cc = MPRemoteCommandCenter.shared()
        let commands: [(MPRemoteCommand, String)] = [
            (cc.playCommand, "play"),
            (cc.togglePlayPauseCommand, "play"),
            (cc.nextTrackCommand, "next track"),
            (cc.previousTrackCommand, "previous track"),
        ]
        for (cmd, action) in commands {
            cmd.removeTarget(nil)
            cmd.isEnabled = true
            cmd.addTarget { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.releaseMediaKeys()
                    self.perform(action)
                }
                return .success
            }
        }
        // AirPods switching (`cloudpaird`) sends automatic Pause commands to the Mac: accept
        // them quietly without releasing the claim so the Play key stays bound to the music.
        cc.pauseCommand.removeTarget(nil)
        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { _ in .success }
        updateClaimedNowPlayingInfo(for: info)
        MPNowPlayingInfoCenter.default().playbackState = .paused
        Self.setNowPlayingOverride(true)
    }

    private func updateClaimedNowPlayingInfo(for info: TrackInfo) {
        var dict: [String: Any] = [
            MPMediaItemPropertyTitle: info.title,
            MPMediaItemPropertyArtist: info.artist,
            MPNowPlayingInfoPropertyPlaybackRate: 0.0,
        ]
        if !info.album.isEmpty { dict[MPMediaItemPropertyAlbumTitle] = info.album }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = dict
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
        Self.groupDefaults?.set(Date().timeIntervalSince1970, forKey: "appHeartbeat")

        // Skipping a song makes the player report "nothing playing" for a split second before
        // the next one starts, and change events land right in that gap. Hiding the track and
        // buttons then would make them flicker on every skip, so while a player is still open
        // "nothing playing" must hold for a few seconds before it's believed. Quitting the
        // player clears it at once.
        if info == nil, lastTrack != nil, Self.isRunning(.music) || Self.isRunning(.spotify) {
            let since = nothingPlayingSince ?? Date()
            if Date().timeIntervalSince(since) < Self.stopGracePeriod {
                if nothingPlayingSince == nil {
                    nothingPlayingSince = since
                    stopGraceTask?.cancel()
                    stopGraceTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64((Self.stopGracePeriod + 0.5) * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                        self?.stopGraceTask = nil
                        self?.poll()
                    }
                }
                return
            }
        }
        nothingPlayingSince = nil
        stopGraceTask?.cancel()
        stopGraceTask = nil
        var info = resumingSelfPause(info)
        if let pending = favoriteOverride(for: info?.key) { info?.isFavorite = pending }
        current = info
        if info == nil || info?.isPlaying == true { releaseMediaKeys() }

        // 1. Track metadata first. The lock screen and the screen saver get it right away;
        //    the widget waits a moment for the new cover (see `reloadWidget`), but never for
        //    long: the artwork lookup below can take seconds when the cover isn't local.
        let isPlaying = info?.isPlaying ?? false
        updatePausedSince(info)
        let optimistic = optimisticWidgetPlayState
        optimisticWidgetPlayState = nil
        // Starring/unstarring the song counts as a change too (it turns the widget gold or back).
        let isFavorite = info?.isFavorite ?? false
        let favoriteChanged = isFavorite != lastIsFavorite
        lastIsFavorite = isFavorite
        if info?.key != lastTrack || isPlaying != lastIsPlaying || favoriteChanged || !didSyncOnce {
            let newTrack = info?.key != lastTrack
            if newTrack { lastTrackChange = Date() }
            didSyncOnce   = true
            lastTrack     = info?.key
            lastIsPlaying = isPlaying
            lastTrackSource = info?.source
            Self.saveToGroup(info)
            // Only skip the widget reload when a widget Play tap already matched the resumed
            // state (pausing still reloads so the timeline picks up the newly written pausedSince).
            let skipWidgetReload = !newTrack && info != nil && isPlaying && optimistic == true
            if !skipWidgetReload {
                // A new song whose cover isn't in yet: one reload for both, if the cover is quick.
                reloadWidget(after: newTrack && info != nil && info?.key != lastArtTrack ? Self.coverWait : 0)
            }
            updateHandlers.forEach { $0(info) }
        }

        // 2. Then chase the artwork separately.
        if let info { chaseArtwork(for: info) }
    }

    /// The system lets the widget reload only about once every five seconds; requests in
    /// between wait their turn. A song change used to spend two — the title, then the cover a
    /// moment later — so the cover showed up five seconds after the title, and skipping
    /// through songs left the widget further and further behind. Now the title waits this
    /// long for the cover, and both go in one reload; a cover that takes longer follows in its
    /// own.
    private static let coverWait: TimeInterval = 1.5
    private var pendingReload: Task<Void, Never>?

    private func reloadWidget(after delay: TimeInterval = 0) {
        pendingReload?.cancel()
        pendingReload = nil
        guard delay > 0 else {
            WidgetCenter.shared.reloadAllTimelines()
            return
        }
        pendingReload = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.pendingReload = nil
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// Sends a reload that is waiting for the cover now, if there is one.
    private func flushPendingReload() {
        if pendingReload != nil { reloadWidget() }
    }

    /// Tracks when playback stopped. It's saved with the track's identity, so an app restart
    /// (an update, a reboot) picks up the real pause time for the same paused song instead of
    /// starting the idle countdown over, while skipping to a different track while paused starts
    /// a fresh countdown.
    private func updatePausedSince(_ info: TrackInfo?) {
        let store = Self.groupDefaults
        guard let info, !info.isPlaying else {
            if pausedSince != nil || pausedTrack != nil || !didSyncOnce {
                pausedSince = nil
                pausedTrack = nil
                store?.removeObject(forKey: "pausedSince")
                store?.removeObject(forKey: "pausedTitle")
                store?.removeObject(forKey: "pausedArtist")
                store?.removeObject(forKey: "pausedAlbum")
            }
            return
        }
        let key = info.key
        if pausedSince != nil, pausedTrack == key { return }
        let savedMatches = store?.string(forKey: "pausedTitle") == key.title
            && (store?.string(forKey: "pausedArtist") ?? key.artist) == key.artist
            && (store?.string(forKey: "pausedAlbum") ?? key.album) == key.album
        if pausedSince == nil, let saved = store?.double(forKey: "pausedSince"), saved > 0, savedMatches {
            pausedSince = Date(timeIntervalSince1970: saved)
            pausedTrack = key
        } else {
            let now = Date()
            pausedSince = now
            pausedTrack = key
            store?.set(now.timeIntervalSince1970, forKey: "pausedSince")
            store?.set(key.title, forKey: "pausedTitle")
            store?.set(key.artist, forKey: "pausedArtist")
            store?.set(key.album, forKey: "pausedAlbum")
        }
    }

    /// Music sometimes pauses itself a split second after a skip, with no pause command from
    /// anyone — the next streamed track (Lossless / Dolby Atmos) isn't ready yet. Seen in ~7 %
    /// of skips. A pause landing right on a track change while music was playing is taken as
    /// that and undone, and reported as still playing so nothing flickers to "paused". The
    /// accepted cost: a pause pressed outside this app in that same instant is undone too.
    private func resumingSelfPause(_ info: TrackInfo?) -> TrackInfo? {
        let now = Date()
        // Only Music pauses itself like this, and only the player that was playing counts:
        // Spotify going back paused to the top of a finished playlist, or Music's paused song
        // showing up once Spotify is paused or quit, must not start playing by themselves.
        guard let info, !info.isPlaying, lastIsPlaying,
              info.source == .music, lastTrackSource == .music,
              info.key != lastTrack || now.timeIntervalSince(lastTrackChange) < Self.selfPauseWindow,
              now.timeIntervalSince(lastUserPlayPause) > Self.selfPauseWindow,
              now.timeIntervalSince(lastAutoResume) > Self.selfPauseWindow  // one try per skip
        else { return info }
        lastAutoResume = now
        playbackLog.notice("\(info.source.rawValue, privacy: .public) paused itself on a track change — resuming")
        executeAppleScript("tell application \"\(info.source.rawValue)\" to play")
        return TrackInfo(title: info.title, artist: info.artist, album: info.album, isPlaying: true,
                         source: info.source, artworkURLString: info.artworkURLString, isFavorite: info.isFavorite,
                         composer: info.composer)
    }

    private nonisolated enum ArtworkResult: Sendable {
        /// A visually different cover was installed; reload the widget, lock screen and saver.
        case updated
        /// The track's cover matches what's already on disk (e.g. another song in the same
        /// album); files were left untouched so no cover transition or wallpaper redraw fires.
        case unchanged
        /// No usable cover could be obtained yet; retry with backoff.
        case failed
    }

    /// Re-acquires the cover whenever the one on disk doesn't belong to the current track yet.
    /// We never delete the previous artwork, so the widget never flashes to the plain gradient
    /// while waiting, and we reload again only when a genuinely different cover lands. Attempts
    /// per track are capped (see `artworkRetryDelays`), each a single lookup at a time.
    private func chaseArtwork(for info: TrackInfo) {
        guard info.key != lastArtTrack, let url = artworkURL else { return }
        if info.key != artChaseTrack {
            // New track: fresh retry budget.
            artChaseTrack     = info.key
            catalogEmptyTrack = nil
            artAttempts       = 0
            nextArtAttempt    = .distantPast
            artRetryTask?.cancel()
            artRetryTask      = nil
            refineTask?.cancel()
            refineTask        = nil
        }
        guard !isFetchingArt else { return }
        // Fast path for Spotify: consecutive tracks on the same album share the same cover URL,
        // so skip downloading and leave the files untouched (no redundant transition).
        if info.source == .spotify,
           let remote = info.artworkURLString, remote == lastArtURL,
           FileManager.default.fileExists(atPath: url.path),
           largeArtworkURL.map({ FileManager.default.fileExists(atPath: $0.path) }) == true {
            artRetryTask?.cancel()
            artRetryTask = nil
            lastArtTrack = info.key
            lastArtAlbum = info.album
            flushPendingReload()
            return
        }
        guard Date() >= nextArtAttempt else { return }
        isFetchingArt = true
        artAttempts += 1

        let attempt = artAttempts
        let useCatalog = Self.catalogAttempts.contains(attempt) && catalogEmptyTrack != info.key
        let localRetries = attempt == 1 ? Self.localArtworkRetries : 1
        let installedAlbum = lastArtAlbum
        let shouldPlaceFallback = attempt == Self.placeholderAfterAttempts
        let styleGen = artStyleGeneration
        Task { [weak self] in
            let (result, catalogWasEmpty, fromLibrary) = await Task.detached(priority: .userInitiated) {
                await MusicPoller.acquireArtwork(info, to: url, useCatalog: useCatalog,
                                                 localRetries: localRetries, installedAlbum: installedAlbum)
            }.value
            guard let self else { return }
            var placedPlaceholder: ArtworkResult?
            if result == .failed, shouldPlaceFallback,
               info.key == self.artChaseTrack, styleGen == self.artStyleGeneration {
                placedPlaceholder = await Task.detached(priority: .userInitiated) {
                    MusicPoller.installPlaceholder(to: url)
                }.value
            }
            if placedPlaceholder == .updated {
                self.lastArtAlbum = nil
                self.lastArtURL = nil
            }
            self.isFetchingArt = false
            guard info.key == self.artChaseTrack, styleGen == self.artStyleGeneration else {
                // Another track started (or the cover style changed) while this fetch was in
                // flight — chase immediately instead of waiting up to 60 s for the safety timer.
                if styleGen != self.artStyleGeneration {
                    self.lastArtTrack = nil
                    self.artChaseTrack = nil
                }
                if let current = self.current { self.chaseArtwork(for: current) }
                return
            }
            if catalogWasEmpty { self.catalogEmptyTrack = info.key }
            switch result {
            case .updated:
                self.artRetryTask?.cancel()
                self.artRetryTask = nil
                self.lastArtTrack = info.key
                self.lastArtAlbum = info.album
                self.lastArtURL = info.artworkURLString
                self.reloadWidget()
                self.updateHandlers.forEach { $0(self.current) }
                if fromLibrary { self.refineFromNowPlaying(info, at: url) }
            case .unchanged:
                self.artRetryTask?.cancel()
                self.artRetryTask = nil
                self.lastArtTrack = info.key
                self.lastArtAlbum = info.album
                self.lastArtURL = info.artworkURLString
                self.flushPendingReload()
            case .failed:
                if let placed = placedPlaceholder {
                    if placed == .updated {
                        self.lastArtAlbum = nil
                        self.lastArtURL = nil
                        self.reloadWidget()
                        self.updateHandlers.forEach { $0(self.current) }
                    } else {
                        self.flushPendingReload()
                    }
                }
                // `artAttempts` can be back at 0 here: skipping away and back to this song while its
                // fetch was in flight restarts the count (see the top of this function). Indexing
                // the delays with it then crashed the app (23 Nov, "Index out of range").
                if self.artAttempts <= Self.artworkRetryDelays.count {
                    let delay = Self.artworkRetryDelays[max(self.artAttempts, 1) - 1]
                    self.nextArtAttempt = Date().addingTimeInterval(delay)
                    self.artRetryTask?.cancel()
                    self.artRetryTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                        if let self, let current = self.current {
                            self.chaseArtwork(for: current)
                        }
                    }
                } else {
                    // Past the stepped schedule: keep looking once a minute while the song
                    // plays with the screens on (it used to stop here and leave the old cover for
                    // good). Paused or screens asleep, it waits: the next poll — play pressed,
                    // screens woken — picks the search up again.
                    let delay = Self.artworkRetryDelays.last ?? 60
                    self.nextArtAttempt = Date().addingTimeInterval(delay)
                    self.artRetryTask?.cancel()
                    self.artRetryTask = nil
                    guard self.current?.isPlaying == true, !self.screensAsleep else { return }
                    self.artRetryTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                        if let self, let current = self.current {
                            self.chaseArtwork(for: current)
                        }
                    }
                }
            }
        }
    }

    /// After the library's cover went up for a song, keep asking the Now Playing service for a
    /// few seconds: if the player shows a different cover for it (a single's own artwork vs.
    /// the library album's), put that one up instead. The library cover is shown first so the
    /// widget isn't held back by the service's delay after a song change.
    private func refineFromNowPlaying(_ info: TrackInfo, at url: URL) {
        let installedAlbum = info.album
        let styleGen = artStyleGeneration
        refineTask?.cancel()
        refineTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                await MusicPoller.nowPlayingCover(for: info, to: url, asks: MusicPoller.nowPlayingAsks,
                                                  installedAlbum: installedAlbum)
            }.value
            guard let self, !Task.isCancelled else { return }
            guard styleGen == self.artStyleGeneration, !Self.prefersAlbumCover else {
                if result == .updated, let current = self.current {
                    self.lastArtTrack = nil
                    self.artChaseTrack = nil
                    self.chaseArtwork(for: current)
                }
                return
            }
            guard result == .updated, info.key == self.current?.key else { return }
            self.reloadWidget()
            self.updateHandlers.forEach { $0(self.current) }
        }
    }

    // MARK: AppleScript & network helpers

    private nonisolated static let scriptLock = NSLock()

    /// Music's AirPlay picker (other than this Mac): HomePods, Apple TVs, AirPlay speakers and
    /// the Bluetooth headphones it can reach, along with each device's AirPlay volume (0…100).
    /// Never launches Music.
    nonisolated static func airPlayDevices() -> [(id: String, name: String, kind: String, selected: Bool, volume: Int)] {
        guard isRunning(.music) else { return [] }
        let out = runAppleScript("""
        tell application "Music"
            set out to ""
            repeat with d in (every AirPlay device)
                try
                    if (available of d) and (kind of d as text) is not "computer" then
                        set volText to "50"
                        try
                            set volText to (sound volume of d as text)
                        end try
                        set out to out & (persistent ID of d) & tab & (name of d) & tab & (kind of d as text) & tab & (selected of d as text) & tab & volText & linefeed
                    end if
                end try
            end repeat
            return out
        end tell
        """) ?? ""
        return out.split(separator: "\n").compactMap { line in
            let f = line.components(separatedBy: "\t")
            guard f.count >= 4 else { return nil }
            let vol = f.count >= 5 ? (Int(f[4]) ?? 50) : 50
            return (f[0], f[1], f[2], f[3] == "true", max(0, min(100, vol)))
        }
    }

    /// Sets the volume (0…1) of the selected AirPlay device in Music.
    nonisolated static func setAirPlayVolume(_ volume: Double, persistentID: String) {
        guard isRunning(.music) else { return }
        let pct = max(0, min(100, Int((volume * 100).rounded())))
        _ = runAppleScript("tell application \"Music\" to try\nset sound volume of (first AirPlay device whose persistent ID is \(appleScriptQuoted(persistentID))) to \(pct)\nend try")
    }

    /// Reads the player app's own volume (0…1), used when the Mac's output device has fixed
    /// hardware volume (e.g. an HDMI / DisplayPort monitor).
    nonisolated static func playerVolume(from source: Source) -> Double? {
        guard isRunning(source) else { return nil }
        guard let out = runAppleScript("tell application \"\(source.rawValue)\" to return (sound volume as string)"),
              let pct = Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return Double(max(0, min(100, pct))) / 100
    }

    /// Sets the player app's own volume (0…1).
    nonisolated static func setPlayerVolume(_ volume: Double, for source: Source) {
        guard isRunning(source) else { return }
        let pct = max(0, min(100, Int((volume * 100).rounded())))
        _ = runAppleScript("tell application \"\(source.rawValue)\" to set sound volume to \(pct)")
    }

    /// What comes next (up to 6 songs), only as far as it's really known: with shuffle on the
    /// order isn't known ahead, so that's all it says. Otherwise asks the system's Now Playing
    /// queue (sees Play Next, AutoPlay and streamed playlists) — only when it belongs to the
    /// player the card shows — then Apple Music's `current playlist`.
    nonisolated static func fetchUpNext(from source: Source) -> UpNextState {
        guard isRunning(source) else { return .unavailable }
        if isShuffling(source) { return .shuffle }
        if let mr = mediaRemoteUpNext(source: source), !mr.isEmpty { return .tracks(mr) }
        if source == .music, let list = musicPlaylistUpNext(limit: 6) { return .tracks(list) }
        return .unavailable
    }

    /// The name of what's playing from ("From …" in Playing Next): Music's current playlist.
    /// Nil for Spotify, which doesn't say.
    nonisolated static func upNextSourceName(from source: Source) -> String? {
        guard source == .music, isRunning(.music),
              let out = runAppleScript("tell application \"Music\" to try\nreturn name of current playlist\nend try"),
              !out.isEmpty else { return nil }
        let name = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// Turns the player's shuffle on or off.
    nonisolated static func setShuffle(_ on: Bool, for source: Source) {
        guard isRunning(source) else { return }
        let property = source == .music ? "shuffle enabled" : "shuffling"
        _ = runAppleScript("tell application \"\(source.rawValue)\" to set \(property) to \(on)")
    }

    private nonisolated static func isShuffling(_ source: Source) -> Bool {
        let property = source == .music ? "shuffle enabled" : "shuffling"
        let out = runAppleScript("tell application \"\(source.rawValue)\" to return (\(property) as text)")
        return out?.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
    }

    /// The process ID of the player app, for checking who holds the system's Now Playing.
    private nonisolated static func pid(of source: Source) -> pid_t? {
        guard let bundleID = bundleIDs[source] else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { !$0.isTerminated })?.processIdentifier
    }

    /// Nil when Music couldn't say; empty when it says nothing follows.
    private nonisolated static func musicPlaylistUpNext(limit: Int) -> [UpcomingTrack]? {
        guard isRunning(.music) else { return nil }
        let src = """
        tell application "Music"
            try
                set pl to current playlist
                set curIdx to index of current track
                set total to count of tracks of pl
                set repMode to (song repeat as string)
                if curIdx <= 0 then return ""
                set out to "OK" & linefeed
                if total <= 1 then return out
                set found to 0
                set step to 1
                repeat while found < \(limit) and step <= 20 and step < total
                    set targetIdx to curIdx + step
                    if targetIdx > total then
                        if repMode is "all" then
                            set targetIdx to ((targetIdx - 1) mod total) + 1
                        else
                            exit repeat
                        end if
                    end if
                    try
                        set t to track targetIdx of pl
                        if enabled of t then
                            set found to found + 1
                            set out to out & (targetIdx as string) & "|||" & (step as string) & "|||" & (name of t) & "|||" & (artist of t) & "|||" & (duration of t as string) & linefeed
                        end if
                    end try
                    set step to step + 1
                end repeat
                return out
            end try
            return ""
        end tell
        """
        guard let out = runAppleScript(src), out.hasPrefix("OK") else { return nil }
        return out.split(separator: "\n").dropFirst().compactMap { line in
            let f = line.components(separatedBy: "|||")
            guard f.count >= 5, let plIdx = Int(f[0]), let step = Int(f[1]), !f[2].isEmpty else { return nil }
            let dur = Double(f[4].replacingOccurrences(of: ",", with: ".")) ?? 0
            return UpcomingTrack(id: "pl:\(plIdx):\(step)", contentItemID: nil, playlistIndex: plIdx,
                                 offset: step, title: f[2], artist: f[3], duration: max(dur, 0))
        }
    }

    /// Sends Music to the AirPlay device with this persistent ID — or, with nil, back to this Mac.
    nonisolated static func selectAirPlayDevice(_ persistentID: String?) {
        guard isRunning(.music) else { return }
        // A list of one device: Music refuses a plain "every … whose" filter here.
        let target = persistentID.map { "{first AirPlay device whose persistent ID is \(appleScriptQuoted($0))}" }
            ?? "{first AirPlay device whose kind is computer}"
        _ = runAppleScript("tell application \"Music\" to set current AirPlay devices to \(target)")
    }

    /// Runs an AppleScript and returns its text result, or nil on error. NSAppleScript isn't
    /// safe to use from several threads at once, and a button tap, a change event and an
    /// artwork lookup can all fire together — so every script goes through this one at a time.
    private nonisolated static func runAppleScriptDescriptor(_ source: String) -> NSAppleEventDescriptor? {
        scriptLock.lock()
        defer { scriptLock.unlock() }
        var err: NSDictionary?
        guard let result = NSAppleScript(source: source)?.executeAndReturnError(&err), err == nil
        else { return nil }
        return result
    }

    private nonisolated static func runAppleScript(_ source: String) -> String? {
        runAppleScriptDescriptor(source)?.stringValue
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

    /// Downloads `url` asynchronously using `artworkSession`'s request/resource timeouts.
    /// Returns nil on any error, timeout or non-200 response.
    private nonisolated static func download(_ url: URL) async -> Data? {
        do {
            let (data, response) = try await artworkSession.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return data
        } catch {
            return nil
        }
    }

    /// Picks the source to display: whichever app is actively playing, with Apple Music
    /// winning ties. Falls back to a paused app when nothing is playing. Each query is guarded
    /// by `isRunning(_:)`, which—unlike a bare `tell`—never launches the app.
    private static nonisolated func fetch() -> TrackInfo? {
        let music = fetch(from: .music)
        if let music, music.isPlaying { return music }
        let spotify = fetch(from: .spotify)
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
        // Spotify additionally exposes a remote artwork URL (which can be `missing value` on
        // local files or podcasts, so wrap it in a try block).
        let artworkBlock = source == .spotify ? """
                set artURL to ""
                try
                    set u to artwork url of current track
                    if u is not missing value then set artURL to u as string
                end try
        """ : ""
        let artworkSuffix = source == .spotify ? " & \"|||\" & artURL" : ""
        // Music: whether it's starred too (gold songs).
        let favoriteBlock = source == .music ? """
                set favText to ""
                try
                    set favText to (favorited of current track as string)
                end try
        """ : ""
        let favoriteSuffix = source == .music ? " & \"|||\" & favText" : ""
        // Music: the composer too (Latin Grammy gold; can be missing on streamed songs).
        let composerBlock = source == .music ? """
                set composerText to ""
                try
                    set c to composer of current track
                    if c is not missing value then set composerText to c as string
                end try
        """ : ""
        let composerSuffix = source == .music ? " & \"|||\" & composerText" : ""
        let src = """
        tell application "\(source.rawValue)"
            if player state is playing or player state is paused then
        \(artworkBlock)
        \(favoriteBlock)
        \(composerBlock)
                return (name of current track) & "|||" & (artist of current track) & "|||" & (album of current track) & "|||" & (player state as string)\(artworkSuffix)\(favoriteSuffix)\(composerSuffix)
            end if
        end tell
        return ""
        """
        guard let out = runAppleScript(src), !out.isEmpty else { return nil }

        let p = out.components(separatedBy: "|||")
        guard p.count >= 4 else { return nil }
        let artURL = (source == .spotify && p.count >= 5 && !p[4].isEmpty) ? p[4] : nil
        let favorite = source == .music && p.count >= 5 && p[4] == "true"
        let composer = (source == .music && p.count >= 6) ? p[5] : ""
        return TrackInfo(title: p[0], artist: p[1], album: p[2],
                         isPlaying: p[3] == "playing", source: source, artworkURLString: artURL,
                         isFavorite: favorite, composer: composer)
    }

    /// Playback position and track length (both in seconds) for the lock-screen progress bar,
    /// plus whether the track is a Music favourite (nil for Spotify, which doesn't expose it).
    /// Read on demand rather than on every poll: only the lock screen shows these.
    nonisolated static func fetchProgress(from source: Source) -> (position: Double, duration: Double, favorite: Bool?)? {
        guard isRunning(source) else { return nil }
        let favoriteBlock = source == .music ? """
                set favStr to ""
                try
                    set favStr to (favorited of current track as string)
                end try
        """ : ""
        let favoriteSuffix = source == .music ? " & \"|||\" & favStr" : ""
        let src = """
        tell application "\(source.rawValue)"
            if player state is playing or player state is paused then
        \(favoriteBlock)
                return (player position as string) & "|||" & (duration of current track as string)\(favoriteSuffix)
            end if
        end tell
        return ""
        """
        // Reals come back with the system's decimal separator, which is a comma in Spanish.
        guard let out = runAppleScript(src)?.replacingOccurrences(of: ",", with: ".") else { return nil }
        let p = out.components(separatedBy: "|||")
        guard p.count >= 2, let position = Double(p[0]), var duration = Double(p[1]) else { return nil }
        if source == .spotify { duration /= 1000 }  // Spotify reports milliseconds
        let favorite: Bool? = (p.count >= 3 && !p[2].isEmpty) ? (p[2] == "true") : nil
        return (position, duration, favorite)
    }

    /// One entry per track of the user playlist `playlist`: its album and artist. Feeds the
    /// screen saver's cover wall. Never launches Music.
    nonisolated static func playlistAlbums(named playlist: String) -> [(album: String, artist: String)]? {
        guard isRunning(.music) else { return nil }
        // Return the two parallel lists directly and iterate in Swift in O(N) instead of
        // O(N²) AppleScript string concatenation.
        let src = """
        tell application "Music"
            return {album, artist} of every track of (first user playlist whose name is \(appleScriptQuoted(playlist)))
        end tell
        """
        guard let desc = runAppleScriptDescriptor(src), desc.numberOfItems >= 2,
              let albums = desc.atIndex(1), let artists = desc.atIndex(2) else { return nil }
        let count = min(albums.numberOfItems, artists.numberOfItems)
        guard count > 0 else { return [] }
        var result: [(album: String, artist: String)] = []
        result.reserveCapacity(count)
        for i in 1...count {
            let album = albums.atIndex(i)?.stringValue ?? ""
            let artist = artists.atIndex(i)?.stringValue ?? ""
            if !album.isEmpty { result.append((album, artist)) }
        }
        return result
    }

    /// Fetches the cover of `album` by `artist` as found in `playlist`: Music's own artwork
    /// first, then the iTunes catalog when Music only has a placeholder (streamed tracks).
    nonisolated static func playlistAlbumArtwork(playlist: String, album: String, artist: String, scratch: URL) async -> Data? {
        guard isRunning(.music) else { return nil }
        let src = """
        tell application "Music"
            try
                set t to first track of (first user playlist whose name is \(appleScriptQuoted(playlist))) whose album is \(appleScriptQuoted(album)) and artist is \(appleScriptQuoted(artist))
                set artRaw to raw data of artwork 1 of t
                set fh to open for access POSIX file \(appleScriptQuoted(scratch.path)) with write permission
                set eof fh to 0
                write artRaw to fh
                close access fh
                return "ok"
            on error
                try
                    close access fh
                end try
            end try
        end tell
        return ""
        """
        if runAppleScript(src) == "ok", isUsableArtwork(at: scratch), let data = try? Data(contentsOf: scratch) {
            return data
        }
        // Cover-wall tiles are shrunk to 512 px: query album entity directly at 600×600.
        let lookup = await fetchITunesArtwork(term: "\(artist) \(album)", entity: "album",
                                              artist: artist, album: album, imageSize: "600x600bb")
        return lookup.data
    }

    private nonisolated static func appleScriptQuoted(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Marks or unmarks the current Music track as a favourite.
    /// The user's last star tap, honoured until Music agrees or the wait runs out. Starring a
    /// streamed song makes Music add it to the library first, which takes a few seconds; reads
    /// in between still said "not a favourite", and the gold glow came and went until the star
    /// was tapped a second time (12 Dec).
    private var pendingFavorite: (key: TrackKey, value: Bool, until: Date)?
    private var favoriteTask: Task<Void, Never>?

    /// The pending star tap for `key`, if any — wins over what Music reports meanwhile.
    func favoriteOverride(for key: TrackKey?) -> Bool? {
        guard let pending = pendingFavorite, pending.key == key, Date() < pending.until else { return nil }
        return pending.value
    }

    func setFavorite(_ favorite: Bool) {
        guard lastSource == .music, Self.isRunning(.music),
              var updated = current, updated.source == .music else { return }
        let key = updated.key
        pendingFavorite = (key, favorite, Date().addingTimeInterval(20))
        updated.isFavorite = favorite
        current = updated
        lastIsFavorite = favorite
        Self.saveToGroup(updated)
        reloadWidget()
        updateHandlers.forEach { $0(self.current) }

        // Only ever touches the song that was tapped, even if Music has moved on meanwhile.
        func quoted(_ text: String) -> String {
            "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let sameSong = "name of current track is \(quoted(key.title)) and artist of current track is \(quoted(key.artist))"
        let setScript = "tell application \"Music\" to if \(sameSong) then set favorited of current track to \(favorite)"
        let readScript = "tell application \"Music\" to if \(sameSong) then return (favorited of current track as string)"
        let wanted = favorite ? "true" : "false"
        favoriteTask?.cancel()
        favoriteTask = Task { [weak self] in
            var confirmed = false
            // Ask, then check every 2 s for up to 16 s; ask again twice in case Music dropped it.
            for attempt in 0..<8 {
                if [0, 2, 5].contains(attempt) {
                    _ = await Task.detached(priority: .userInitiated) { MusicPoller.runAppleScript(setScript) }.value
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
                let state = await Task.detached(priority: .userInitiated) { MusicPoller.runAppleScript(readScript) }.value
                guard !Task.isCancelled else { return }
                if state == wanted { confirmed = true; break }
                if state == nil || state?.isEmpty == true { break }   // song changed or Music gone
            }
            guard let self, !Task.isCancelled else { return }
            playbackLog.notice("favourite \(favorite, privacy: .public) \(confirmed ? "confirmed" : "not confirmed", privacy: .public) by Music")
            self.pendingFavorite = nil
            self.poll()   // Music's own word from here on
        }
    }

    /// Minimum byte size for an artwork to be considered "real" (Apple Music hands out
    /// ~220-byte placeholders for streaming tracks that aren't downloaded).
    private nonisolated static let minArtworkBytes = 2000

    /// How many times to re-read the local artwork within a single poll, and how long to
    /// wait between tries. When playback starts from an album, the first track's artwork
    /// asset often isn't loaded for a beat, so a couple of quick retries land the real
    /// cover without having to wait for the next poll or fall back to the network.
    private nonisolated static let localArtworkRetries = 3
    /// How many times, and how far apart, the Now Playing service is asked per attempt.
    private nonisolated static let nowPlayingAsks = 5
    private nonisolated static let nowPlayingAskDelay: UInt64 = 250_000_000  // 0.25 s
    private nonisolated static let localArtworkRetryDelay: UInt64 = 250_000_000  // 0.25 s

    /// Tries to get a real cover for the track: first the local Apple Music artwork
    /// (retried briefly on the first attempt to absorb album-start load delay), then the
    /// system Now Playing service, and if needed the public iTunes catalog. Leaves existing
    /// files untouched if the new cover is visually identical to the current one.
    /// The cover the player itself is showing, from the system's Now Playing service, installed
    /// at `url` when it's for `info`'s song — asked `asks` times, `nowPlayingAskDelay` apart.
    /// nil when it didn't come. For Apple Music this is preferred over the library's artwork:
    /// AppleScript hands back the library album's cover, which can differ from the song's own
    /// cover the player shows (23 Nov: RE FORRO showed the FREE SPIRITS album cover).
    private static nonisolated func nowPlayingCover(for info: TrackInfo, to url: URL, asks: Int,
                                                    installedAlbum: String?) async -> ArtworkResult? {
        let title = info.title, artist = info.artist, album = info.album
        let tmp = url.deletingLastPathComponent().appendingPathComponent("artwork_np_\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: tmp) }
        // Music
        //    doesn't hand AppleScript the cover of a streamed song that isn't in the library
        //    ("0 artworks"), and the catalog doesn't always have it either — but Music always
        //    publishes it here. Only taken when it's for this song; and if it's the cover
        //    already up while the album has changed, it's the last song's still lingering,
        //    so it's asked for again in a moment.
        //    Right after a song change the service can still be on the previous song, or not
        //    have the picture yet, for a second or two — so it's asked a few times in a row
        //    here instead of once (a single ask left many streamed songs on the old cover).
        var lastAnswer = "no answer"
        for ask in 0..<asks {
            if ask > 0 { try? await Task.sleep(nanoseconds: nowPlayingAskDelay) }
            guard isStillWanted(info.key) else { return nil }   // skipped meanwhile
            guard let published = nowPlayingArtwork(to: tmp) else { continue }
            lastAnswer = "\(published.title) — \(published.artist), \(published.hasArtwork ? "with" : "no") artwork"
            guard published.hasArtwork,
                  textMatches(published.title, title), textMatches(published.artist, artist),
                  isUsableArtwork(at: tmp) else { continue }
            guard isStillWanted(info.key) else { return nil }
            let result = install(tmp, to: url)
            let stale = result == .unchanged && installedAlbum.map { !$0.isEmpty && !album.isEmpty && !textMatches($0, album) } == true
            if result != .failed, !stale {
                artLog.debug("now-playing artwork ok for \(title, privacy: .public) (ask \(ask))")
                return result
            }
            lastAnswer += stale ? " (previous cover still up)" : " (install failed)"
        }
        if asks > 1 { artLog.notice("now-playing service for \(title, privacy: .public): \(lastAnswer, privacy: .public)") }
        return nil
    }

    private static nonisolated func acquireArtwork(_ info: TrackInfo, to url: URL, useCatalog: Bool = true,
                                                   localRetries: Int = localArtworkRetries,
                                                   installedAlbum: String? = nil) async -> (result: ArtworkResult, catalogEmpty: Bool, fromLibrary: Bool) {
        let title = info.title, artist = info.artist, album = info.album
        let tmp = url.deletingLastPathComponent().appendingPathComponent("artwork_tmp_\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: tmp) }

        switch info.source {
        case .music:
            // 1. What the player shows (`nowPlayingCover`), if the service already has this song:
            //    one quick ask, so the widget isn't kept waiting. Skipped when the user prefers
            //    the album's cover (Settings → Widget → Cover).
            let wantsAlbum = prefersAlbumCover
            if !wantsAlbum, let result = await nowPlayingCover(for: info, to: url, asks: 1, installedAlbum: installedAlbum) {
                return (result, false, false)
            }
            // 2. Local Apple Music artwork (the library album's; no network). Shown straight away;
            //    the caller then keeps asking the service for a few seconds and swaps in the
            //    player's cover if it turns out different (`refineFromNowPlaying`).
            for attempt in 0..<max(localRetries, 1) {
                guard isStillWanted(info.key) else { return (.failed, false, false) }
                // Only trust the write if the artwork still belongs to the track we were asked
                // about — guards against the current track advancing mid-poll.
                if writeLocalArtwork(to: tmp) == info.key, isUsableArtwork(at: tmp) {
                    guard isStillWanted(info.key) else { return (.failed, false, false) }
                    let result = install(tmp, to: url)
                    if result != .failed {
                        artLog.debug("local artwork ok for \(title, privacy: .public) (attempt \(attempt))")
                        return (result, false, !wantsAlbum)
                    }
                }
                try? FileManager.default.removeItem(at: tmp)
                if attempt < localRetries - 1 {
                    try? await Task.sleep(nanoseconds: localArtworkRetryDelay)
                }
            }

        case .spotify:
            // 1. Spotify's own artwork URL — already the exact cover for the track, no matching
            //    needed. (Apple Music has no equivalent, hence the local-bytes path above.)
            if let s = info.artworkURLString, let remote = URL(string: s),
               let data = await download(remote),
               (try? data.write(to: tmp)) != nil, isUsableArtwork(at: tmp) {
                guard isStillWanted(info.key) else { return (.failed, false, false) }
                let result = install(tmp, to: url)
                if result != .failed {
                    artLog.debug("spotify artwork ok for \(title, privacy: .public)")
                    return (result, false, false)
                }
            }
            try? FileManager.default.removeItem(at: tmp)
        }

        // Not in the library (a streamed song: "0 artworks") or no Spotify URL: wait a moment
        // for the service to have this song's picture.
        if let result = await nowPlayingCover(for: info, to: url, asks: nowPlayingAsks, installedAlbum: installedAlbum) {
            return (result, false, false)
        }

        // Skipped meanwhile: don't go to the network for a song that's gone.
        guard isStillWanted(info.key) else { return (.failed, false, false) }

        // 3. Fallback: the public iTunes catalog — by song first, then by album.
        var catalogEmpty = false
        if useCatalog {
            let lookup = await fetchITunesArtwork(title: title, artist: artist, album: album)
            if let data = lookup.data,
               (try? data.write(to: tmp)) != nil, isUsableArtwork(at: tmp) {
                guard isStillWanted(info.key) else { return (.failed, false, false) }
                let result = install(tmp, to: url)
                if result != .failed {
                    artLog.debug("iTunes artwork ok for \(title, privacy: .public)")
                    return (result, false, false)
                }
            } else {
                catalogEmpty = lookup.empty
            }
        }

        artLog.notice("no artwork found for \(title, privacy: .public) by \(artist, privacy: .public) — keeping previous cover")
        return (.failed, catalogEmpty, false)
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
    /// cover as a small blurred background, and the lock-screen/saver card is 440 pt (880 px
    /// Retina), so 1024 px for the large copy is sharp while keeping files, RAM and GPU input
    /// ~5× smaller than 2400 px.
    private nonisolated static let maxArtworkEdge = 800
    private nonisolated static let maxLargeArtworkEdge = 1024

    /// Re-encodes `sourceURL` to `destURL` as a JPEG no larger than `maxEdge` per side.
    /// Uses ImageIO's thumbnailing, which decodes directly at the target size (fast, low
    /// memory) and applies EXIF rotation. Falls back to copying `sourceURL` on failure.
    private nonisolated static func writeShrunk(from sourceURL: URL, to destURL: URL, maxEdge: Int) -> Bool {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        if let src = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
           let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
           let jpeg = NSBitmapImageRep(cgImage: cg)
               .representation(using: .jpeg, properties: [.compressionFactor: 0.85]),
           (try? jpeg.write(to: destURL)) != nil {
            return true
        }
        try? FileManager.default.removeItem(at: destURL)
        return (try? FileManager.default.copyItem(at: sourceURL, to: destURL)) != nil
    }

    /// Decodes `url` into a tiny 16×16 sRGB bitmap for fast visual equality checks.
    private nonisolated static func thumbnailRGBA(at url: URL) -> [UInt8]? {
        let side = 16
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        var rgba = [UInt8](repeating: 0, count: side * side * 4)
        guard let ctx = CGContext(data: &rgba, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
        return rgba
    }

    /// True if `a` and `b` represent the same cover — either byte-for-byte identical or
    /// visually matching at 16×16 (catches the same album cover even when re-encoded at
    /// different sizes or JPEG quality, e.g. local Apple Music vs. iTunes catalog).
    private nonisolated static func isSameImage(_ a: URL, _ b: URL) -> Bool {
        guard let dataA = try? Data(contentsOf: a),
              let dataB = try? Data(contentsOf: b) else { return false }
        if dataA == dataB { return true }
        guard let pxA = thumbnailRGBA(at: a), let pxB = thumbnailRGBA(at: b), pxA.count == pxB.count else {
            return false
        }
        var totalDiff = 0
        var maxDiff = 0
        var channels = 0
        for i in stride(from: 0, to: pxA.count, by: 4) {
            for c in 0..<3 {
                let d = abs(Int(pxA[i + c]) - Int(pxB[i + c]))
                totalDiff += d
                if d > maxDiff { maxDiff = d }
                channels += 1
            }
        }
        let meanDiff = Double(totalDiff) / Double(max(channels, 1))
        return meanDiff < 3.0 && maxDiff < 25
    }

    /// Neutral "no cover" JPEG rendered once and cached.
    private nonisolated static let placeholderJPEG: Data? = {
        let side = 800
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let gradient = CGGradient(colorsSpace: space, colors: [
                  CGColor(srgbRed: 0.30, green: 0.30, blue: 0.33, alpha: 1),
                  CGColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1)] as CFArray, locations: [0, 1])
        else { return nil }
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: CGFloat(side)), end: CGPoint(x: CGFloat(side), y: 0), options: [])
        let config = NSImage.SymbolConfiguration(pointSize: 220, weight: .regular)
        if let note = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
            let tinted = NSImage(size: note.size, flipped: false) { rect in
                note.draw(in: rect)
                NSColor(white: 1, alpha: 0.3).set()
                rect.fill(using: .sourceAtop)
                return true
            }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            tinted.draw(in: NSRect(x: (CGFloat(side) - note.size.width) / 2, y: (CGFloat(side) - note.size.height) / 2,
                                   width: note.size.width, height: note.size.height))
            NSGraphicsContext.restoreGraphicsState()
        }
        guard let image = ctx.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.9])
    }()

    /// Installs the cached neutral "no cover" picture the way a real cover would be, so the
    /// widget, lock screen and screen saver all show it without knowing it's a placeholder.
    private nonisolated static func installPlaceholder(to url: URL) -> ArtworkResult {
        guard let jpeg = placeholderJPEG else { return .failed }
        let tmp = url.deletingLastPathComponent().appendingPathComponent("artwork_placeholder_\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (try? jpeg.write(to: tmp)) != nil else { return .failed }
        return install(tmp, to: url)
    }

    /// Runs `NowPlayingArtworkHelper` inside `/usr/bin/perl` (a platform binary, which
    /// MediaRemote still answers on macOS 15.4+) and parses its JSON line.
    private nonisolated static func runMediaRemoteHelper(environment: [String: String],
                                                         timeoutSeconds: Double = 4) -> [String: Any]? {
        guard let script = Bundle.main.url(forResource: "now-playing-artwork", withExtension: "pl"),
              let library = Bundle.main.url(forResource: "libNowPlayingArtwork", withExtension: "dylib")
        else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = [script.path, library.path]
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds, execute: timeout)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private nonisolated static func nowPlayingArtwork(to file: URL) -> (title: String, artist: String, hasArtwork: Bool)? {
        try? FileManager.default.removeItem(at: file)
        guard let json = runMediaRemoteHelper(environment: ["NOWPLAYING_ARTWORK_OUT": file.path]),
              let title = json["title"] as? String else { return nil }
        return (title, json["artist"] as? String ?? "", json["artwork"] as? Bool == true)
    }

    /// True when the system's Now Playing already belongs to `source`.
    private nonisolated static func mediaRemoteOwnsNowPlaying(source: Source) -> Bool {
        guard let pid = pid(of: source),
              let json = runMediaRemoteHelper(environment: [
                  "NOWPLAYING_HELPER_MODE": "owner",
                  "NOWPLAYING_EXPECT_PID": String(pid),
              ], timeoutSeconds: 3) else { return false }
        return json["owns"] as? Bool == true
    }

    /// Nil when the system's Now Playing belongs to another app or doesn't answer.
    private nonisolated static func mediaRemoteUpNext(source: Source) -> [UpcomingTrack]? {
        guard let pid = pid(of: source),
              let json = runMediaRemoteHelper(environment: ["NOWPLAYING_HELPER_MODE": "queue",
                                                            "NOWPLAYING_EXPECT_PID": String(pid)],
                                              timeoutSeconds: 6),
              let items = json["queue"] as? [[String: Any]] else { return nil }
        return items.enumerated().compactMap { index, dict in
            guard let title = dict["title"] as? String, !title.isEmpty else { return nil }
            let rawID = dict["id"] as? String ?? ""
            let itemID = rawID.isEmpty ? nil : rawID
            let offset = (dict["offset"] as? Int) ?? (index + 1)
            let artist = dict["artist"] as? String ?? ""
            let duration = (dict["duration"] as? Double) ?? 0
            let artwork = (dict["artwork"] as? String).flatMap { $0.isEmpty ? nil : Data(base64Encoded: $0) }
            return UpcomingTrack(id: "mr:\(rawID):\(offset)", contentItemID: itemID, playlistIndex: nil,
                                 offset: offset, title: title, artist: artist, duration: max(duration, 0),
                                 artwork: artwork)
        }
    }

    private nonisolated static func mediaRemotePlayItem(_ itemID: String, source: Source) -> Bool {
        guard let pid = pid(of: source),
              let json = runMediaRemoteHelper(environment: [
                  "NOWPLAYING_HELPER_MODE": "play_item",
                  "NOWPLAYING_ITEM_ID": itemID,
                  "NOWPLAYING_EXPECT_PID": String(pid),
              ], timeoutSeconds: 6) else { return false }
        return json["ok"] as? Bool == true
    }

    private nonisolated static func install(_ tmp: URL, to url: URL) -> ArtworkResult {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        let large = largeArtworkURL(next: url)

        // Compare against the installed cover BEFORE encoding new JPEGs so same-album track
        // changes skip JPEG compression and disk writes completely.
        if fm.fileExists(atPath: large.path), isSameImage(tmp, url) {
            return .unchanged
        }

        let tag = UUID().uuidString
        let smallTmp = dir.appendingPathComponent("artwork_small_\(tag).jpg")
        let largeTmp = dir.appendingPathComponent("artwork_large_\(tag).jpg")
        defer {
            try? fm.removeItem(at: smallTmp)
            try? fm.removeItem(at: largeTmp)
        }

        guard writeShrunk(from: tmp, to: smallTmp, maxEdge: maxArtworkEdge) else { return .failed }

        // The large copy goes in first, so it's ready by the time the update for the new
        // cover goes out.
        if writeShrunk(from: tmp, to: largeTmp, maxEdge: maxLargeArtworkEdge) {
            if fm.fileExists(atPath: large.path) {
                _ = try? fm.replaceItemAt(large, withItemAt: largeTmp)
            } else {
                try? fm.moveItem(at: largeTmp, to: large)
            }
        }

        do {
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: smallTmp)
            } else {
                try fm.moveItem(at: smallTmp, to: url)
            }
            return .updated
        } catch {
            artLog.error("artwork install failed: \(error.localizedDescription, privacy: .public)")
            return .failed
        }
    }

    /// Writes the current track's local artwork to `url`. Returns the current track's identity
    /// when artwork data was actually written, or nil if there was none / on error. The
    /// caller compares the returned key to the track it expected, so a stale write (track
    /// advanced mid-poll) is never accepted.
    private static nonisolated func writeLocalArtwork(to url: URL) -> TrackKey? {
        guard isRunning(.music) else { return nil }
        let src = """
        tell application "Music"
            if player state is playing or player state is paused then
                set trackName to name of current track
                set trackArtist to artist of current track
                set trackAlbum to album of current track
                try
                    set artRaw to raw data of artwork 1 of current track
                    set fh to open for access POSIX file \(appleScriptQuoted(url.path)) with write permission
                    set eof fh to 0
                    write artRaw to fh
                    close access fh
                    return trackName & "|||" & trackArtist & "|||" & trackAlbum & "|||ok"
                on error
                    try
                        close access fh
                    end try
                    return "|||none"
                end try
            end if
        end tell
        return "|||none"
        """
        guard let out = runAppleScript(src) else { return nil }
        let p = out.components(separatedBy: "|||")
        guard p.count == 4, p[3] == "ok" else { return nil }
        return TrackKey(title: p[0], artist: p[1], album: p[2])
    }

    /// Looks up the cover art in the public iTunes Search API. Tries the song first, then
    /// the album (by artist + album name). `empty` is true only when the API answered HTTP 200
    /// cleanly with no matching result (so callers know not to hammer the same query again).
    private static nonisolated func fetchITunesArtwork(title: String, artist: String, album: String) async -> (data: Data?, empty: Bool) {
        let song = await fetchITunesArtwork(term: "\(artist) \(title)", entity: "song", artist: artist, album: album)
        if let data = song.data { return (data, false) }
        if !album.isEmpty {
            let alb = await fetchITunesArtwork(term: "\(artist) \(album)", entity: "album", artist: artist, album: album)
            if let data = alb.data { return (data, false) }
            return (nil, song.empty && alb.empty)
        }
        return (nil, song.empty)
    }

    private static nonisolated func fetchITunesArtwork(term: String, entity: String, artist: String, album: String,
                                                       imageSize: String = "1000x1000bb") async -> (data: Data?, empty: Bool) {
        guard let q = term.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let searchURL = URL(string: "https://itunes.apple.com/search?term=\(q)&entity=\(entity)&limit=10"),
              let json = await download(searchURL),
              let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let results = obj["results"] as? [[String: Any]] else { return (nil, false) }

        // Only a result by the right artist AND from the album that's playing.
        let chosen = results.first {
            artistMatches($0["artistName"] as? String, artist) && textMatches($0["collectionName"] as? String, album)
        }
        guard let art100 = chosen?["artworkUrl100"] as? String else { return (nil, true) }

        let big = art100.replacingOccurrences(of: "100x100bb", with: imageSize)
        guard let artURL = URL(string: big),
              let data = await download(artURL), data.count >= minArtworkBytes else { return (nil, false) }
        return (data, false)
    }

    private static nonisolated func artistMatches(_ candidate: String?, _ wanted: String) -> Bool {
        textMatches(candidate, wanted)
    }

    /// Lenient comparison: diacritic- and case-insensitive, matching when either string
    /// contains the other — so "Mora" matches "Mora & Friends" but not "Someone Else". Only
    /// letters and digits count, so a stylised "⁠P o l v o s" matches "Polvos"; falls back to
    /// trimmed lowercased equality for symbol-only names like "!!!".
    private static nonisolated func textMatches(_ candidate: String?, _ wanted: String) -> Bool {
        guard let candidate else { return false }
        func norm(_ s: String) -> String {
            String(String.UnicodeScalarView(
                s.folding(options: .diacriticInsensitive, locale: nil).lowercased()
                    .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }))
        }
        let a = norm(candidate), b = norm(wanted)
        if !a.isEmpty, !b.isEmpty {
            return a.contains(b) || b.contains(a)
        }
        let ta = candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let tb = wanted.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !ta.isEmpty, !tb.isEmpty else { return false }
        return ta == tb
    }

    private static nonisolated func saveToGroup(_ info: TrackInfo?) {
        let d = groupDefaults
        if let info {
            d?.set(info.title,     forKey: "trackTitle")
            d?.set(info.artist,    forKey: "trackArtist")
            d?.set(info.album,     forKey: "trackAlbum")
            d?.set(info.isPlaying, forKey: "isPlaying")
            // Latin Grammy winners' songs show in gold on the widget, with a trophy.
            let golden = isGolden(info)
            let red = isRed(info)
            d?.set(golden, forKey: "trackGolden")
            d?.set(golden && !red, forKey: "trackTrophy")   // no trophy on Mar Mejía's songs
            d?.set(red, forKey: "trackRed")
            // Starring doesn't turn songs gold here; a leftover key from the normal edition
            // would make the Settings preview think it does.
            d?.removeObject(forKey: "trackFavorite")
        } else {
            ["trackTitle", "trackArtist", "trackAlbum", "trackGolden", "trackTrophy", "trackRed", "trackFavorite"].forEach { d?.removeObject(forKey: $0) }
            d?.set(false, forKey: "isPlaying")
        }
    }
}
