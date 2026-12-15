import Cocoa
import ServiceManagement
import WidgetKit
import SwiftUI

class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let poller = MusicPoller()
    private lazy var lockScreenPlayer = LockScreenPlayer(poller: poller)
    private lazy var screenSaverBridge = ScreenSaverBridge(poller: poller)
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        try? SMAppService.mainApp.register()
        poller.start()
        lockScreenPlayer.start()
        screenSaverBridge.start()
        AppUpdater.shared.startAutomaticChecks()
        // On a fresh install the system is still registering the widget when the app first
        // asks it to reload, and drops the request (chronod: "purging instead") — the widget
        // stayed grey until a setting changed. Ask again once registration has settled.
        for delay in [5.0, 20.0, 60.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }

    /// nowplaying://player (a click on the widget's song) brings up the player; anything
    /// else (a click on its clocks) opens Settings.
    func application(_ application: NSApplication, open urls: [URL]) {
        if urls.contains(where: { $0.host == "player" }) {
            poller.openPlayer()
        } else {
            openSettings()
        }
    }

    /// Launching the app from Finder or Spotlight while it's already running opens Settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return true
    }

    func openSettings() {
        if settingsWindow == nil {
            // Each tab is as tall as its rows, and the view reports that height so the window
            // can follow it. (Letting the hosting controller resize the window by itself,
            // through `sizingOptions`, sent AppKit into a constraint loop that crashed the app.)
            let controller = NSHostingController(rootView: SettingsView { [weak self] height in
                self?.setSettingsHeight(height)
            })
            controller.sizingOptions = []
            let window = NSWindow(contentViewController: controller)
            window.setContentSize(NSSize(width: SettingsView.width, height: 600))
            window.title = "NowPlaying"
            window.styleMask = [.titled, .closable, .resizable]
            // Only the height can be changed; the tab scrolls when the window is shorter.
            window.contentMinSize = NSSize(width: SettingsView.width, height: 260)
            window.contentMaxSize = NSSize(width: SettingsView.width, height: 4000)
            window.isReleasedWhenClosed = false
            window.delegate = self
            settingsWindow = window
            window.center()
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Fits the Settings window to the open tab (on opening and on switching tabs), no taller
    /// than the screen, keeping its title bar where it is. The user can resize it after.
    private func setSettingsHeight(_ height: CGFloat) {
        guard let window = settingsWindow, height > 100 else { return }
        var maxContent = CGFloat.greatestFiniteMagnitude
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            let titleBar = window.frame.height - window.contentRect(forFrameRect: window.frame).height
            maxContent = visible.maxY - visible.minY - titleBar - 20
        }
        let content = NSSize(width: SettingsView.width, height: min(height.rounded(.up), maxContent))
        guard window.contentRect(forFrameRect: window.frame).size != content else { return }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame, frame.minY < visible.minY {
            frame.origin.y = visible.minY   // grown past the bottom of the screen: move it up
        }
        window.setFrame(frame, display: true, animate: window.isVisible)
    }

    /// Lets go of the Settings view with its window: it's rebuilt from the saved settings on
    /// the next open, and its live preview stops ticking in the meantime.
    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === settingsWindow else { return }
        settingsWindow?.delegate = nil
        settingsWindow?.contentViewController = nil
        settingsWindow = nil
    }
}
