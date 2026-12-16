import AppKit
import Combine
import Foundation
import os.log

private nonisolated let updateLog = Logger(subsystem: "samuel.NowPlaying", category: "updater")

/// Lightweight self-updater backed by GitHub Releases (`Sarpo23/NowPlaying`).
/// Supports separate release channels via `Info.plist`'s `NowPlayingUpdateChannel`
/// (default `"v"` on `main`, e.g. `"latin-grammy-v"` on the cousin's branch).
@MainActor
final class AppUpdater: ObservableObject {
    static let shared = AppUpdater()

    struct Release: Equatable, Sendable {
        let tag: String
        let version: String
        let notes: String
        let downloadURL: URL
    }

    enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case available(Release)
        case downloading
        case installing
        case error(String)
    }

    @Published private(set) var status: Status = .idle

    private static let repo = "Sarpo23/NowPlaying"
    private static let lastCheckKey = "updaterLastCheckDate"
    private static let skippedVersionKey = "updaterSkippedVersion"
    private static let checkInterval: TimeInterval = 24 * 60 * 60

    private var timer: Timer?
    private var activeTask: Task<Void, Never>?
    private var isPresentingAlert = false
    private var unlockObserver: NSObjectProtocol?

    /// Tag prefix for this build's release channel (e.g. `"v"` or `"latin-grammy-v"`).
    var channelPrefix: String {
        (Bundle.main.object(forInfoDictionaryKey: "NowPlayingUpdateChannel") as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "v"
    }

    /// Marketing version of the running bundle (e.g. `"1.0"`).
    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    private init() {}

    /// Schedules a background check shortly after launch (if >24 h since the last check)
    /// and a lightweight daily timer thereafter.
    func startAutomaticChecks() {
        guard timer == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            self?.checkIfDue()
        }
        let t = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIfDue() }
        }
        t.tolerance = 3600
        timer = t
        unlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                self?.checkIfDue()
            }
        }
    }

    private static func isScreenLocked() -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    private func checkIfDue() {
        guard !Self.isScreenLocked() else { return }
        let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
        guard Date().timeIntervalSince(last) >= Self.checkInterval else { return }
        checkForUpdates(userInitiated: false)
    }

    /// Queries GitHub Releases for the latest release matching `channelPrefix`.
    func checkForUpdates(userInitiated: Bool) {
        if case .downloading = status { return }
        if case .installing = status { return }
        activeTask?.cancel()
        if userInitiated { status = .checking }

        let prefix = channelPrefix
        let current = currentVersion
        activeTask = Task { [weak self] in
            do {
                let latest = try await Self.fetchLatestRelease(channelPrefix: prefix)
                guard let self, !Task.isCancelled else { return }
                UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)

                guard let latest, Self.isVersion(latest.version, newerThan: current) else {
                    self.status = userInitiated ? .upToDate : .idle
                    return
                }
                self.status = .available(latest)
                let skipped = UserDefaults.standard.string(forKey: Self.skippedVersionKey)
                if userInitiated || skipped != latest.version {
                    self.presentUpdateAlert(for: latest)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                updateLog.error("update check failed: \(error.localizedDescription, privacy: .public)")
                self.status = userInitiated ? .error("Couldn't check for updates") : .idle
            }
        }
    }

    /// Downloads, verifies, and installs `release`, then relaunches the app.
    func install(_ release: Release) {
        if case .downloading = status { return }
        if case .installing = status { return }
        activeTask?.cancel()
        status = .downloading

        activeTask = Task { [weak self] in
            do {
                let zipURL = try await Self.downloadRelease(from: release.downloadURL)
                guard let self, !Task.isCancelled else { return }
                self.status = .installing
                try await Self.extractAndScheduleSwap(zipURL: zipURL)
                NSApplication.shared.terminate(nil)
            } catch {
                guard let self, !Task.isCancelled else { return }
                updateLog.error("update install failed: \(error.localizedDescription, privacy: .public)")
                self.status = .error("Update failed")
                guard !self.isPresentingAlert else { return }
                self.isPresentingAlert = true
                defer { self.isPresentingAlert = false }
                NSApp.activate(ignoringOtherApps: true)
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Update Failed"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    private func presentUpdateAlert(for release: Release) {
        guard !isPresentingAlert, !Self.isScreenLocked() else { return }
        isPresentingAlert = true
        defer { isPresentingAlert = false }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "NowPlaying \(release.version) is available"
        var info = "You currently have version \(currentVersion)."
        let trimmedNotes = release.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNotes.isEmpty {
            info += "\n\n" + trimmedNotes
        }
        alert.informativeText = info
        alert.addButton(withTitle: "Install & Relaunch")
        alert.addButton(withTitle: "Later")
        alert.addButton(withTitle: "Skip This Version")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            install(release)
        case .alertThirdButtonReturn:
            UserDefaults.standard.set(release.version, forKey: Self.skippedVersionKey)
        default:
            break
        }
    }

    // MARK: Networking & Install

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: String
        }
        let tag_name: String
        let body: String?
        let draft: Bool
        let assets: [Asset]
    }

    private nonisolated static func fetchLatestRelease(channelPrefix: String) async throws -> Release? {
        let url = URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=15")!
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("NowPlaying-Updater", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "AppUpdater", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "GitHub returned an unexpected response."])
        }
        let releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
        let allowedHost = "https://github.com/\(repo)/releases/download/"

        var best: Release?
        for item in releases where !item.draft && item.tag_name.hasPrefix(channelPrefix) {
            let version = String(item.tag_name.dropFirst(channelPrefix.count))
            guard !version.isEmpty, version.first?.isNumber == true else { continue }
            guard let asset = item.assets.first(where: {
                $0.name.lowercased().hasSuffix(".zip") && $0.browser_download_url.hasPrefix(allowedHost)
            }), let downloadURL = URL(string: asset.browser_download_url) else { continue }

            let candidate = Release(tag: item.tag_name, version: version, notes: item.body ?? "", downloadURL: downloadURL)
            if let currentBest = best {
                if isVersion(candidate.version, newerThan: currentBest.version) { best = candidate }
            } else {
                best = candidate
            }
        }
        return best
    }

    private nonisolated static func downloadRelease(from url: URL) async throws -> URL {
        let (tempURL, response) = try await URLSession.shared.download(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "AppUpdater", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Could not download the update archive."])
        }
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NowPlayingUpdate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let zipDest = stagingDir.appendingPathComponent("NowPlaying.zip")
        try FileManager.default.moveItem(at: tempURL, to: zipDest)
        return zipDest
    }

    private nonisolated static func extractAndScheduleSwap(zipURL: URL) async throws {
        let stagingDir = zipURL.deletingLastPathComponent()
        do {
            let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

            // `ditto -xk` preserves symlinks, extended attributes, and code signatures.
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-xk", zipURL.path, extractDir.path]
            try ditto.run()
            ditto.waitUntilExit()
            guard ditto.terminationStatus == 0 else {
                throw NSError(domain: "AppUpdater", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "Could not unpack the downloaded update."])
            }

            let newApp = extractDir.appendingPathComponent("NowPlaying.app")
            let infoPlist = newApp.appendingPathComponent("Contents/Info.plist")
            guard let plist = NSDictionary(contentsOf: infoPlist),
                  (plist["CFBundleIdentifier"] as? String) == Bundle.main.bundleIdentifier else {
                throw NSError(domain: "AppUpdater", code: 4,
                              userInfo: [NSLocalizedDescriptionKey: "The downloaded archive does not contain a valid NowPlaying.app."])
            }

            // Remove quarantine so Gatekeeper won't block relaunching on another Mac.
            let xattr = Process()
            xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
            xattr.arguments = ["-dr", "com.apple.quarantine", newApp.path]
            if (try? xattr.run()) != nil {
                xattr.waitUntilExit()
            }

            let currentAppPath = Bundle.main.bundlePath
            let pid = ProcessInfo.processInfo.processIdentifier
            let saverInstallDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Screen Savers/NowPlaying.saver").path

            let script = """
            #!/bin/sh
            PID="$1"
            NEW_APP="$2"
            DEST_APP="$3"
            STAGING="$4"
            SAVER_DEST="$5"
            trap 'rm -rf "$STAGING"' EXIT

            for i in $(seq 1 60); do
                kill -0 "$PID" 2>/dev/null || break
                sleep 0.1
            done

            BACKUP="${DEST_APP}.previous"
            rm -rf "$BACKUP"
            if [ -d "$DEST_APP" ]; then
                mv "$DEST_APP" "$BACKUP" || exit 1
            fi
            if mv "$NEW_APP" "$DEST_APP"; then
                rm -rf "$BACKUP"
            else
                [ -d "$BACKUP" ] && mv "$BACKUP" "$DEST_APP"
                exit 1
            fi

            # Keep the installed screen saver in sync if the user already installed it.
            BUNDLED_SAVER="$DEST_APP/Contents/Resources/NowPlaying.saver"
            if [ -d "$SAVER_DEST" ] && [ -d "$BUNDLED_SAVER" ]; then
                rm -rf "$SAVER_DEST"
                cp -R "$BUNDLED_SAVER" "$SAVER_DEST"
                pkill -f legacyScreenSaver 2>/dev/null || true
            fi

            pkill -x NowPlayingWidgetExtension 2>/dev/null || true
            open "$DEST_APP"
            """

            let scriptURL = stagingDir.appendingPathComponent("install-update.sh")
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = [scriptURL.path, "\(pid)", newApp.path, currentAppPath, stagingDir.path, saverInstallDir]
            helper.standardOutput = FileHandle.nullDevice
            helper.standardError = FileHandle.nullDevice
            try helper.run()
        } catch {
            try? FileManager.default.removeItem(at: stagingDir)
            throw error
        }
    }

    nonisolated static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        candidate.compare(current, options: .numeric) == .orderedDescending
    }
}
