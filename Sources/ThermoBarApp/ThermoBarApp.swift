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
            if CommandLine.arguments.contains("--selftest-menu") {
                controller.runMenuSelfTest { result in
                    print(result)
                    fflush(stdout)
                    exit(result.hasPrefix("PASS") ? 0 : 1)
                }
            }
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
