import AppKit
import Combine
import SwiftUI
import ThermalKit

/// The menu bar item and its dashboard.
///
/// The dashboard is the custom view of the item's only NSMenuItem. Only menu tracking keeps an
/// auto-hiding menu bar (full-screen apps, displays set to hide it) on screen while the item is
/// open; a separate window (MenuBarExtra, NSPanel) lets the menu bar slide away.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    static let width: CGFloat = 400

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let monitor: ThermalMonitor
    private let settings = AppSettings.shared
    private let menu = NSMenu()
    private let dashboardItem = NSMenuItem()
    private var container: NSView?
    private var cancellables: Set<AnyCancellable> = []
    private var maxHeight: CGFloat = 600
    private var lastHeight: CGFloat = 640
    private var helperInstalling = false
    private var helperPending = false

    init(monitor: ThermalMonitor) {
        self.monitor = monitor
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        menu.addItem(dashboardItem)
        // Key equivalents inside a tracking menu go to menu items, not to SwiftUI shortcuts in the
        // dashboard view: hidden items carry Cmd-, and Cmd-Q.
        for (title, key, action) in [("Settings…", ",", #selector(openSettings)), ("Quit", "q", #selector(quit))] {
            let item = NSMenuItem(title: tr(title), action: action, keyEquivalent: key)
            item.target = self
            item.isHidden = true
            item.allowsKeyEquivalentWhenHidden = true
            menu.addItem(item)
        }
        statusItem.menu = menu
        statusItem.button?.setAccessibilityLabel("ThermoBar")

        // @Published fires before the value changes: read it on the next turn of the run loop.
        monitor.$history.sink { [weak self] _ in MainRunLoop.perform { self?.updateLabel() } }
            .store(in: &cancellables)
        settings.objectWillChange.sink { [weak self] _ in MainRunLoop.perform { self?.updateLabel() } }
            .store(in: &cancellables)
        // The administrator password dialog must not open inside menu tracking: close the menu first.
        // While the helper installs or connects the menu is closed: show progress on the item
        // itself. The sinks get the new value (before the property changes) and redraw at once,
        // because the password dialog blocks the main thread right after.
        HelperClient.shared.$installing.sink { [weak self] installing in
            guard let self else { return }
            if installing { self.menu.cancelTracking() }
            self.helperInstalling = installing
            self.updateLabel()
        }
        .store(in: &cancellables)
        HelperClient.shared.$pendingMode.sink { [weak self] mode in
            self?.helperPending = mode != nil
            self?.updateLabel()
        }
        .store(in: &cancellables)
        updateLabel()
    }

    // MARK: Menu bar label

    private func updateLabel() {
        guard let button = statusItem.button else { return }
        // Changing the item while its menu is open makes AppKit close the menu (seen in the
        // self-test). The open dashboard shows live values; the label catches up on close.
        if isMenuOpen { return }
        if helperInstalling || helperPending {
            button.attributedTitle = NSAttributedString()
            let image = NSImage(systemSymbolName: "arrow.triangle.2.circlepath",
                                accessibilityDescription: helperInstalling ? tr("Installing the fan helper…")
                                                                           : tr("Connecting to the fan helper…"))
            image?.isTemplate = true
            button.image = image
            return
        }
        switch MenuBarRenderer.content(history: monitor.history, style: settings.menuBarStyle, unit: settings.unit) {
        case .image(let image):
            button.attributedTitle = NSAttributedString()
            button.image = image
        case .text(let text):
            button.image = nil
            button.attributedTitle = NSAttributedString(
                string: text, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)])
        case .placeholder:
            button.attributedTitle = NSAttributedString()
            let image = NSImage(systemSymbolName: "thermometer.medium", accessibilityDescription: "ThermoBar")
            image?.isTemplate = true
            button.image = image
        }
    }

    // MARK: Menu

    @objc private func openSettings() { closeMenu { SettingsWindowController.shared.show() } }
    @objc private func quit() { closeMenu { NSApplication.shared.terminate(nil) } }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard container == nil else { return }
        maxHeight = Self.availableHeight()
        // Measure once so the menu opens at its real height instead of jumping.
        let measure = NSHostingView(rootView: PopoverView(monitor: monitor).environment(\.locale, settings.locale))
        let measured = measure.fittingSize.height
        if measured > 0 { lastHeight = measured }

        let height = min(lastHeight, maxHeight)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: Self.width, height: height))
        let host = NSHostingView(rootView: PanelRoot(
            monitor: monitor, maxHeight: maxHeight,
            onHeight: { [weak self] in self?.resize(to: $0) },
            onSettings: { [weak self] in self?.openSettings() },
            onQuit: { [weak self] in self?.quit() },
            onUpdate: { [weak self] in self?.closeMenu { Updater.shared.install() } }))
        host.sizingOptions = []   // the container decides the size; SwiftUI must not fight it
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        self.container = container
        dashboardItem.view = container
    }

    private var isMenuOpen = false
    func menuWillOpen(_ menu: NSMenu) { isMenuOpen = true; if DebugProbe.enabled { DebugProbe.opens += 1 } }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
        if DebugProbe.enabled { DebugProbe.closes += 1 }
        updateLabel()
        // Drop the SwiftUI tree so nothing updates while the menu is closed. Deferred: the menu
        // may still be finishing its own cleanup with the view.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isMenuOpen else { return }
            self.dashboardItem.view = nil
            self.container = nil
        }
    }

    /// Content height from SwiftUI. Applied outside its layout pass (AppKit ignores a resize there).
    private func resize(to contentHeight: CGFloat) {
        MainRunLoop.perform { [weak self] in
            guard let self, let container = self.container else { return }
            let height = min(max(contentHeight, 80), self.maxHeight)
            self.lastHeight = contentHeight
            if abs(container.frame.height - height) > 0.5 {
                container.setFrameSize(NSSize(width: Self.width, height: height))
            }
        }
    }

    /// Opening the app again (Finder, Spotlight, Launchpad) while it runs: show the dashboard, so
    /// an accessory app with no window or Dock icon visibly answers. Not during an install: the
    /// password dialog is in front then.
    func showDashboardOnReopen() {
        guard !isMenuOpen, !HelperClient.shared.installing else { return }
        // Next turn: performClick runs the menu's tracking loop and must not block the reopen event.
        DispatchQueue.main.async { [weak self] in self?.statusItem.button?.performClick(nil) }
    }

    /// Closes the menu, then runs `action` once menu tracking has really ended.
    private func closeMenu(then action: @escaping () -> Void) {
        menu.cancelTracking()
        // Runs once tracking has ended and the run loop is back in its default mode.
        let loop = CFRunLoopGetMain()
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { MainActor.assumeIsolated { action() } }
        CFRunLoopWakeUp(loop)
    }

    /// Space between the bottom of the menu bar and the bottom of the clicked display.
    private static func availableHeight() -> CGFloat {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: {
            mouse.x >= $0.frame.minX && mouse.x < $0.frame.maxX && mouse.y > $0.frame.minY && mouse.y <= $0.frame.maxY
        }) ?? NSScreen.main ?? NSScreen.screens.first else { return 600 }   // no display (reconfiguring)
        let menuBarBottom = screen.visibleFrame.maxY < screen.frame.maxY - 1
            ? screen.visibleFrame.maxY
            : screen.frame.maxY - max(NSStatusBar.system.thickness, screen.safeAreaInsets.top)
        return max(200, menuBarBottom - screen.visibleFrame.minY - 16)
    }

    // MARK: Self-test

    /// `--selftest-menu`: opens the menu and checks, while it is tracking, that the dashboard is
    /// on screen, keeps redrawing with new samples, follows a content-height change, and that the
    /// menu stays open (changing the menu bar item while it is open used to close it).
    func runMenuSelfTest(completion: @escaping (String) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            var failures: [String] = []
            var notes: [String] = []
            var bodiesAtOpen = 0
            func step(_ delay: TimeInterval, _ body: @escaping () -> Void) {
                let timer = Timer(timeInterval: delay, repeats: false) { _ in MainActor.assumeIsolated { body() } }
                RunLoop.main.add(timer, forMode: .common)   // fires during menu tracking
            }
            step(1.0) {
                let window = self.container?.window
                if window?.isVisible != true { failures.append("dashboard not on screen") }
                notes.append("menu window \(window.map { "\($0.frame)" } ?? "none")")
                bodiesAtOpen = DebugProbe.dashboardBodies
            }
            step(4.0) {
                let redraws = DebugProbe.dashboardBodies - bodiesAtOpen
                notes.append("\(redraws) chart redraws in 3 s")
                if redraws < 2 { failures.append("dashboard did not update while open") }
                guard let container = self.container, let window = container.window else {
                    failures.append("menu closed early"); return
                }
                let before = window.frame.height
                container.setFrameSize(NSSize(width: Self.width, height: container.frame.height - 60))
                step(0.3) {
                    let after = window.frame.height
                    notes.append("resize \(Int(before)) -> \(Int(after))")
                    if abs((before - after) - 60) > 1 { failures.append("menu did not follow a height change") }
                }
            }
            step(4.8) {
                if DebugProbe.closes > 0 { failures.append("menu closed by itself") }
                self.menu.cancelTracking()
                let summary = (failures.isEmpty ? "PASS " : "FAIL " + failures.joined(separator: "; ") + " | ")
                    + notes.joined(separator: "; ")
                completion(summary)
            }
            self.statusItem.button?.performClick(nil)   // blocks in menu tracking until cancelled
        }
    }
}

/// Counters for `--selftest-menu` only; off in normal runs.
enum DebugProbe {
    static let enabled = CommandLine.arguments.contains("--selftest-menu")
    static var dashboardBodies = 0
    static var opens = 0
    static var closes = 0
}

/// The dashboard content, scrolling when it is taller than the space under the menu bar.
struct PanelRoot: View {
    let monitor: ThermalMonitor
    let maxHeight: CGFloat
    let onHeight: (CGFloat) -> Void
    let onSettings: () -> Void
    let onQuit: () -> Void
    let onUpdate: () -> Void
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        ScrollView(.vertical) {
            PopoverView(monitor: monitor, onSettings: onSettings, onQuit: onQuit, onUpdate: onUpdate)
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: ContentHeightKey.self, value: proxy.size.height)
                })
        }
        .frame(width: StatusItemController.width)
        .onPreferenceChange(ContentHeightKey.self) { onHeight($0) }
        .environment(\.locale, settings.locale)
    }
}

private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
