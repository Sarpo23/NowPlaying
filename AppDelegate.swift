import Cocoa
import ServiceManagement
import SwiftUI

class AppDelegate: NSObject, NSApplicationDelegate {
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
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        openSettings()
    }

    func openSettings() {
        if settingsWindow == nil {
            let controller = NSHostingController(rootView: SettingsView())
            let window = NSWindow(contentViewController: controller)
            window.title = "NowPlaying"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 340, height: 650))
            settingsWindow = window
        }
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
