import AppKit
import SwiftUI
import ThermalKit

enum MenuBarStyle: String, CaseIterable, Identifiable {
    case sparkline, compact, minimal
    static let defaultsKey = "menuBarStyle"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .sparkline: return tr("Sparkline + Temp")
        case .compact: return tr("Compact 2-Line")
        case .minimal: return tr("Minimal Text")
        }
    }
}

enum MenuBarContent {
    case image(NSImage)
    case text(String)
    case placeholder
}

/// The menu bar item. Every number is the smoothed (EMA) value. Images are templates, so macOS
/// tints them for a light or dark menu bar.
enum MenuBarRenderer {
    static let height: CGFloat = 18

    @MainActor
    static func content(history: ThermalHistory, style: MenuBarStyle, unit: TemperatureUnit) -> MenuBarContent {
        guard let latest = history.latest else { return .placeholder }
        switch style {
        case .sparkline:
            let values = history.window(last: 60, endingAt: latest.timestamp).compactMap(\.cpuEMA)
            return .image(sparkline(values: values, celsius: latest.cpuEMA, unit: unit))
        case .compact:
            return .image(twoLine(cpu: latest.cpuEMA, gpu: latest.gpuEMA, rpms: latest.fanRPMs, unit: unit))
        case .minimal:
            return .text(minimalText(latest, unit: unit))
        }
    }
    static let sparkSize = CGSize(width: 34, height: 16)

    /// Mini line of the last 60 s plus the smoothed CPU temperature, e.g. "∿ 88°".
    static func sparkline(values: [Double], celsius: Double?, unit: TemperatureUnit) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        let text = unit.degrees(celsius)
        // Width reserved for "100°" so the item never changes size as the value changes.
        let textWidth = ceil(("100°" as NSString).size(withAttributes: [.font: font]).width)
        let gap: CGFloat = 4
        let size = CGSize(width: sparkSize.width + gap + textWidth, height: height)
        let image = NSImage(size: size, flipped: false) { _ in
            let plot = CGRect(x: 0.5, y: (height - sparkSize.height) / 2 + 1, width: sparkSize.width - 1, height: sparkSize.height - 2)
            if values.count >= 2 {
                // Scale to the window's own range (at least 8 °C) so the trend is visible.
                let lo = values.min()!, hi = values.max()!
                let span = max(8, hi - lo)
                let base = (lo + hi) / 2 - span / 2
                let points = values.enumerated().map { i, v in
                    CGPoint(x: plot.minX + plot.width * CGFloat(i) / CGFloat(values.count - 1),
                            y: plot.minY + plot.height * CGFloat((v - base) / span))
                }
                let line = NSBezierPath()
                line.move(to: points[0])
                points.dropFirst().forEach { line.line(to: $0) }
                let fill = line.copy() as! NSBezierPath
                fill.line(to: CGPoint(x: points.last!.x, y: plot.minY))
                fill.line(to: CGPoint(x: points[0].x, y: plot.minY))
                fill.close()
                NSColor.black.withAlphaComponent(0.22).setFill()
                fill.fill()
                NSColor.black.setStroke()
                line.lineWidth = 1.4
                line.lineJoinStyle = .round
                line.lineCapStyle = .round
                line.stroke()
            } else {
                NSColor.black.withAlphaComponent(0.4).setStroke()
                let flat = NSBezierPath()
                flat.move(to: CGPoint(x: plot.minX, y: plot.midY))
                flat.line(to: CGPoint(x: plot.maxX, y: plot.midY))
                flat.stroke()
            }
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
            let measured = (text as NSString).size(withAttributes: attributes)
            (text as NSString).draw(at: CGPoint(x: sparkSize.width + gap, y: (height - measured.height) / 2),
                                    withAttributes: attributes)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// Two small lines: "C 88° G 72°" over "3.2k 3.5k".
    @MainActor
    static func twoLine(cpu: Double?, gpu: Double?, rpms: [Int?], unit: TemperatureUnit) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.black]
        func deg(_ v: Double?) -> String { v.map { String(format: "%3ld°", Int(unit.value($0).rounded())) } ?? "  —" }
        let top = "C\(deg(cpu)) G\(deg(gpu))"
        let bottom = rpms.isEmpty ? tr("no fans") : rpms.map { $0.map { kilo($0) } ?? "  — " }.joined(separator: " ")
        // Fixed width from the widest strings each line can show.
        let reserve = ["C100° G100°", "88.8k 88.8k"].map { ceil(($0 as NSString).size(withAttributes: attributes).width) }.max()!
        // Fits the 22 pt menu bar: two lines spaced by cap height, not the full line height.
        let size = CGSize(width: max(reserve, ceil((bottom as NSString).size(withAttributes: attributes).width)), height: height)
        let gap: CGFloat = 3
        let image = NSImage(size: size, flipped: false) { _ in
            let blockHeight = font.capHeight * 2 + gap
            let bottomBaseline = (size.height - blockHeight) / 2
            let topBaseline = bottomBaseline + font.capHeight + gap
            // draw(at:) places the line's bottom (descender) at y, so offset by the descender.
            (top as NSString).draw(at: CGPoint(x: 0, y: topBaseline + font.descender), withAttributes: attributes)
            (bottom as NSString).draw(at: CGPoint(x: 0, y: bottomBaseline + font.descender), withAttributes: attributes)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// "3.5k", and "0" for a stopped fan (the dashboard says "stopped").
    static func kilo(_ rpm: Int) -> String { rpm < 1 ? "0" : String(format: "%.1fk", Double(rpm) / 1000) }

    /// Fixed set of fields padded to a fixed number of digits (figure spaces are as wide as a
    /// digit in the monospaced-digit font), so the item width does not jump as values change.
    static func minimalText(_ s: ThermalSample, unit: TemperatureUnit) -> String {
        let figure = "\u{2007}"
        func pad(_ text: String, _ width: Int) -> String { String(repeating: figure, count: max(0, width - text.count)) + text }
        func deg(_ v: Double?) -> String { pad(v.map { "\(Int(unit.value($0).rounded()))" } ?? "—", 3) + "°" }
        var parts = ["C \(deg(s.cpuEMA))", "G \(deg(s.gpuEMA))"]
        if !s.fanRPMs.isEmpty {
            let rpm = s.fanRPMs.compactMap { $0 }.max().map { kilo($0) } ?? "—"
            parts.append(pad(rpm, 5))
        }
        return parts.joined(separator: "  ")
    }
}
