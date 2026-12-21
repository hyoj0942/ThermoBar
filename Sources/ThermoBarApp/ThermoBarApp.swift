import AppKit
import SwiftUI
import ThermalKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: StatusItemController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            _ = AppSettings.shared
            _ = HelperClient.shared   // connect at launch so a saved Manual/Rules policy applies without opening the panel
            let controller = StatusItemController(monitor: ThermalMonitor())
            statusItem = controller
            if !CommandLine.arguments.contains("--selftest-menu") { Updater.shared.start() }
            if CommandLine.arguments.contains("--selftest-menu") {
                controller.runMenuSelfTest { result in
                    print(result)
                    fflush(stdout)
                    exit(result.hasPrefix("PASS") ? 0 : 1)
                }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { statusItem?.showDashboardOnReopen() }
        return false
    }

    /// While the password dialog or the install script runs, quitting waits for it: killing
    /// osascript after the password was accepted could leave the root script half done.
    /// Cancelling the dialog ends the wait at once.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let helper = HelperClient.shared
            guard helper.isRunningPrivileged else { return .terminateNow }
            helper.quitWhenPrivilegedFinishes = true
            return .terminateLater
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Hand the fans back before exiting; the helper would also do this when the connection drops.
        MainActor.assumeIsolated { HelperClient.shared.releaseBeforeQuit() }
    }
}

@main
struct ThermoBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // No Dock icon even when run as a bare executable (the bundle also sets LSUIElement).
        NSApplication.shared.setActivationPolicy(.accessory)
        if let i = CommandLine.arguments.firstIndex(of: "--selftest-update") {
            MainActor.assumeIsolated { Updater.runSelfTest(Array(CommandLine.arguments.dropFirst(i + 1))) }
        }
        PreviewRenderer.runIfRequested()
    }

    var body: some Scene {
        // The menu bar item and its panel are AppKit (StatusItemController); Settings is our own
        // window (SettingsWindowController). SwiftUI needs at least one scene.
        Settings { EmptyView() }
            .commands {
                // Cmd-, must open our Settings window, not SwiftUI's empty one.
                CommandGroup(replacing: .appSettings) {
                    Button(tr("Settings…")) { SettingsWindowController.shared.show() }
                        .keyboardShortcut(",")
                }
            }
    }
}
