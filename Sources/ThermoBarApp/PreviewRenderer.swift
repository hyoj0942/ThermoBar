import AppKit
import SwiftUI
import ThermalKit

/// `ThermoBar --render-popover <out.png> [--expand] [--dark] [--seed-history] [--preview-hover <0…1>]
///  [--preview-control <mode>] [--select-mode <mode> --simulate-install cancel|fail|pending] [--render-menubar <dir>]` renders the popover (and optionally the
/// three menu bar styles) into PNGs and exits. Used to verify the UI without driving the menu bar.
@MainActor
enum PreviewRenderer {
    static func runIfRequested() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--render-settings"), i + 1 < args.count {
            if let c = args.firstIndex(of: "--preview-control"), c + 1 < args.count,
               let mode = FanPolicy.Mode(rawValue: args[c + 1]) {
                HelperClient.shared.previewConnected(mode: mode)   // show the "installed, connected" state
            }
            renderSettings(to: URL(fileURLWithPath: args[i + 1]), dark: args.contains("--dark"))
        }
        guard let flag = args.firstIndex(of: "--render-popover"), flag + 1 < args.count else { return }
        let output = URL(fileURLWithPath: args[flag + 1])

        if let i = args.firstIndex(of: "--preview-control"), i + 1 < args.count,
           let mode = FanPolicy.Mode(rawValue: args[i + 1]) {
            HelperClient.shared.previewConnected(mode: mode)
        }
        if let i = args.firstIndex(of: "--preview-mode"), i + 1 < args.count,
           let mode = FanPolicy.Mode(rawValue: args[i + 1]) {
            HelperClient.shared.policy.mode = mode   // not saved or sent: previews never persist
        }
        // --select-mode <mode> --simulate-install cancel|fail|pending: runs the real picker flow with the
        // password dialog replaced by a canned answer (pending = render while the dialog would be open).
        if let i = args.firstIndex(of: "--select-mode"), i + 1 < args.count,
           let mode = FanPolicy.Mode(rawValue: args[i + 1]) {
            let helper = HelperClient.shared
            let outcome = args.firstIndex(of: "--simulate-install").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
            helper.simulateInstall(outcome == "pending" ? nil
                                   : outcome == "fail" ? .failed("helper binary failed its signature check") : .cancelled)
            helper.selectMode(mode)
            let before = "picked \(mode.rawValue): installing=\(helper.installing) shown=\(helper.displayedMode.rawValue)"
            if outcome != "pending" { RunLoop.main.run(until: Date().addingTimeInterval(0.2)) }
            FileHandle.standardError.write("""
                \(before)
                after: installAttempts=\(helper.installAttempts) installing=\(helper.installing) \
                mode=\(helper.policy.mode.rawValue) shown=\(helper.displayedMode.rawValue) notice=\(helper.notice?.text ?? "nil")

                """.data(using: .utf8)!)
        }
        let monitor = ThermalMonitor()
        let deadline = Date().addingTimeInterval(5)
        while monitor.snapshot == nil, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        guard monitor.snapshot != nil else {
            FileHandle.standardError.write("render failed: no snapshot within 5 s\n".data(using: .utf8)!)
            exit(3)
        }
        if args.contains("--seed-history") { monitor.seedPreviewHistory() }
        // --preview-hover <0…1>: cursor position as a fraction of the plot width.
        var hover: Double?
        if let i = args.firstIndex(of: "--preview-hover"), i + 1 < args.count, let f = Double(args[i + 1]) {
            hover = min(1, max(0, f))
        }
        let dark = args.contains("--dark")
        if let i = args.firstIndex(of: "--render-menubar"), i + 1 < args.count {
            renderMenuBar(monitor: monitor, directory: URL(fileURLWithPath: args[i + 1]), dark: dark)
        }

        let view = PopoverView(monitor: monitor,
                               initiallyExpanded: args.contains("--expand") ? [.cpuPerformance, .gpu] : [],
                               previewHover: hover)
        let host = NSHostingView(rootView: view)
        host.frame.size = host.fittingSize
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        // Opaque window background so primary-coloured text is visible in either appearance.
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.backgroundColor = .windowBackgroundColor
        let background = NSVisualEffectView(frame: host.frame)
        background.material = .popover
        background.state = .active
        background.addSubview(host)
        window.contentView = background
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        guard let rep = background.bitmapImageRepForCachingDisplay(in: background.bounds) else { exit(2) }
        background.cacheDisplay(in: background.bounds, to: rep)
        do {
            guard let png = rep.representation(using: .png, properties: [:]) else {
                FileHandle.standardError.write("render failed: PNG encoding\n".data(using: .utf8)!)
                exit(4)
            }
            try png.write(to: output)
            print("rendered \(output.path) \(Int(host.bounds.width))x\(Int(host.bounds.height))")
            exit(0)
        } catch {
            FileHandle.standardError.write("render failed: \(error)\n".data(using: .utf8)!)
            exit(1)
        }
    }

    /// `--render-settings <out.png> [--dark] [--lang en|ko] [--unit c|f]`
    private static func renderSettings(to output: URL, dark: Bool) -> Never {
        let host = NSHostingView(rootView: SettingsView())
        host.frame.size = host.fittingSize
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.backgroundColor = .windowBackgroundColor
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds),
              case _ = host.cacheDisplay(in: host.bounds, to: rep),
              let png = rep.representation(using: .png, properties: [:]),
              (try? png.write(to: output)) != nil else {
            FileHandle.standardError.write("render failed\n".data(using: .utf8)!)
            exit(1)
        }
        print("rendered \(output.path) \(Int(host.bounds.width))x\(Int(host.bounds.height))")
        exit(0)
    }

    /// Draws each menu bar style on a menu-bar-like strip, tinted the way macOS tints templates.
    private static func renderMenuBar(monitor: ThermalMonitor, directory: URL, dark: Bool) {
        let settings = AppSettings.shared
        let ink = dark ? NSColor.white : NSColor.black
        for style in MenuBarStyle.allCases {
            let content = MenuBarRenderer.content(history: monitor.history, style: style, unit: settings.unit)
            let item: NSImage
            switch content {
            case .image(let image):
                item = NSImage(size: image.size, flipped: false) { rect in
                    image.draw(in: rect)
                    ink.set()
                    rect.fill(using: .sourceAtop)
                    return true
                }
            case .text(let text):
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular), .foregroundColor: ink]
                let size = (text as NSString).size(withAttributes: attributes)
                item = NSImage(size: NSSize(width: ceil(size.width), height: 18), flipped: false) { _ in
                    (text as NSString).draw(at: NSPoint(x: 0, y: (18 - size.height) / 2), withAttributes: attributes)
                    return true
                }
            case .placeholder:
                continue
            }
            let strip = NSImage(size: NSSize(width: item.size.width + 16, height: 24), flipped: false) { rect in
                (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
                rect.fill()
                item.draw(at: NSPoint(x: 8, y: (24 - item.size.height) / 2), from: .zero, operation: .sourceOver, fraction: 1)
                return true
            }
            // 3x bitmap: sharp in a README on Retina screens.
            let scale: CGFloat = 3
            guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(strip.size.width * scale),
                                             pixelsHigh: Int(strip.size.height * scale), bitsPerSample: 8,
                                             samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                             colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            rep.size = strip.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            strip.draw(in: NSRect(origin: .zero, size: strip.size))
            NSGraphicsContext.restoreGraphicsState()
            guard let png = rep.representation(using: .png, properties: [:]) else { continue }
            let url = directory.appendingPathComponent("menubar-\(style.rawValue)\(dark ? "-dark" : "").png")
            try? png.write(to: url)
            print("rendered \(url.path) \(Int(strip.size.width))x\(Int(strip.size.height))")
        }
    }
}
