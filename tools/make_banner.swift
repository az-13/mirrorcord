// Draws docs/banner.png (1280x640, also the GitHub social preview) from the app icon.
// Run from the project folder: swiftc tools/make_banner.swift -o /tmp/make_banner && /tmp/make_banner docs/banner.png
import AppKit

let size = NSSize(width: 1280, height: 640)
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "docs/banner.png"
let iconPath = "Mirrorcord/Assets.xcassets/AppIcon.appiconset/icon_512x512@2x.png"
guard let icon = NSImage(contentsOfFile: iconPath) else { fatalError("no icon at \(iconPath)") }

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}
let teal = rgb(0x1DB8C8)

// Background: deep teal to deep indigo, with soft light behind the icon.
NSGradient(colors: [rgb(0x0B2A33), rgb(0x141A3A)])!.draw(in: NSRect(origin: .zero, size: size), angle: -20)
NSGradient(colors: [teal.withAlphaComponent(0.22), teal.withAlphaComponent(0)])!
    .draw(fromCenter: NSPoint(x: 250, y: 330), radius: 0, toCenter: NSPoint(x: 250, y: 330), radius: 420, options: [])

// Icon with a shadow.
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
shadow.shadowBlurRadius = 40
shadow.shadowOffset = NSSize(width: 0, height: -14)
NSGraphicsContext.saveGraphicsState()
shadow.set()
icon.draw(in: NSRect(x: 110, y: 150, width: 340, height: 340))
NSGraphicsContext.restoreGraphicsState()

func text(_ string: String, _ font: NSFont, _ color: NSColor, at point: NSPoint) {
    NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color]).draw(at: point)
}
let x: CGFloat = 520
text("Mirrorcord", .systemFont(ofSize: 112, weight: .bold), .white, at: NSPoint(x: x - 6, y: 352))
text("Your iPhone, live in a window on your Mac.", .systemFont(ofSize: 34, weight: .medium),
     NSColor.white.withAlphaComponent(0.92), at: NSPoint(x: x, y: 298))
text("Click to tap  ·  drag to swipe  ·  type to type", .systemFont(ofSize: 27),
     NSColor.white.withAlphaComponent(0.6), at: NSPoint(x: x, y: 250))

// The pill: what it is, in words people search for.
let pillText = NSAttributedString(string: "Free, open-source iPhone mirroring for any Mac, no T2 chip needed",
                                  attributes: [.font: NSFont.systemFont(ofSize: 21, weight: .semibold), .foregroundColor: rgb(0x7FE3EE)])
let pillSize = pillText.size()
let pill = NSRect(x: x, y: 170, width: pillSize.width + 36, height: pillSize.height + 18)
let path = NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2)
teal.withAlphaComponent(0.14).setFill()
path.fill()
teal.withAlphaComponent(0.7).setStroke()
path.lineWidth = 1.5
path.stroke()
pillText.draw(at: NSPoint(x: pill.minX + 18, y: pill.minY + 9))

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
