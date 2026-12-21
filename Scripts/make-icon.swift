// Draws the ThermoBar app icon (1024×1024 PNG) with plain AppKit paths.
// Usage: swift Scripts/make-icon.swift <out.png>
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"

let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
guard let ctx = NSGraphicsContext.current?.cgContext else { exit(1) }

// Background: macOS-style rounded square (824 pt body inside the 1024 canvas), deep slate gradient.
let inset: CGFloat = 100
let body = NSRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let bg = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)
NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
shadow.shadowBlurRadius = 28
shadow.shadowOffset = NSSize(width: 0, height: -12)
shadow.set()
NSColor.black.setFill()
bg.fill()
NSGraphicsContext.restoreGraphicsState()
NSGradient(colors: [NSColor(calibratedRed: 0.10, green: 0.16, blue: 0.27, alpha: 1),
                    NSColor(calibratedRed: 0.04, green: 0.07, blue: 0.13, alpha: 1)])!
    .draw(in: bg, angle: -90)

// Fan: four swept blades around a hub, cool cyan, behind the thermometer.
let fanCenter = CGPoint(x: 430, y: 560)
ctx.saveGState()
ctx.translateBy(x: fanCenter.x, y: fanCenter.y)
for i in 0..<4 {
    ctx.saveGState()
    ctx.rotate(by: CGFloat(i) * .pi / 2)
    let blade = NSBezierPath()
    blade.move(to: CGPoint(x: 0, y: 40))
    blade.curve(to: CGPoint(x: 70, y: 250), controlPoint1: CGPoint(x: -60, y: 120), controlPoint2: CGPoint(x: -40, y: 240))
    blade.curve(to: CGPoint(x: 40, y: 20), controlPoint1: CGPoint(x: 190, y: 250), controlPoint2: CGPoint(x: 150, y: 90))
    blade.close()
    NSColor(calibratedRed: 0.35, green: 0.85, blue: 0.95, alpha: 0.92).setFill()
    blade.fill()
    ctx.restoreGState()
}
let hub = NSBezierPath(ovalIn: NSRect(x: -58, y: -58, width: 116, height: 116))
NSColor(calibratedRed: 0.10, green: 0.16, blue: 0.27, alpha: 1).setFill()
hub.fill()
NSColor(calibratedRed: 0.35, green: 0.85, blue: 0.95, alpha: 1).setStroke()
hub.lineWidth = 14
hub.stroke()
ctx.restoreGState()

// Thermometer: white glass stem + bulb, warm gradient fill, lower right.
let stemRect = NSRect(x: 640, y: 330, width: 120, height: 400)
let glass = NSBezierPath(roundedRect: stemRect, xRadius: 60, yRadius: 60)
glass.append(NSBezierPath(ovalIn: NSRect(x: 600, y: 210, width: 200, height: 200)))
NSColor.white.setFill()
glass.fill()

let mercury = NSBezierPath(roundedRect: NSRect(x: 672, y: 330, width: 56, height: 250), xRadius: 28, yRadius: 28)
mercury.append(NSBezierPath(ovalIn: NSRect(x: 632, y: 242, width: 136, height: 136)))
NSGradient(colors: [NSColor(calibratedRed: 1.00, green: 0.33, blue: 0.20, alpha: 1),
                    NSColor(calibratedRed: 1.00, green: 0.62, blue: 0.18, alpha: 1)])!
    .draw(in: mercury, angle: 90)

// Tick marks on the stem.
NSColor(calibratedWhite: 0.55, alpha: 1).setFill()
for i in 0..<4 {
    NSBezierPath(roundedRect: NSRect(x: 770, y: 450 + CGFloat(i) * 60, width: 34, height: 12), xRadius: 6, yRadius: 6).fill()
}

image.unlockFocus()
guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
try png.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
