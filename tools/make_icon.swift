// Draws Pocketpane's original app icon (a pane of glass with a small phone peeking through and a tap ripple).
// Usage: swift tools/make_icon.swift Pocketpane/Assets.xcassets/AppIcon.appiconset
import AppKit

let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")

func draw(size: CGFloat) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = size / 1024
    let ctx = NSGraphicsContext.current!.cgContext

    // Rounded-square tile with a teal -> indigo gradient (macOS icon grid: 824pt tile centred in 1024).
    let tile = CGRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s)
    let tilePath = CGPath(roundedRect: tile, cornerWidth: 185 * s, cornerHeight: 185 * s, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * s), blur: 28 * s, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    ctx.addPath(tilePath); ctx.setFillColor(NSColor.black.cgColor); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(tilePath); ctx.clip()
    let colors = [NSColor(calibratedRed: 0.10, green: 0.78, blue: 0.72, alpha: 1).cgColor,
                  NSColor(calibratedRed: 0.24, green: 0.27, blue: 0.80, alpha: 1).cgColor] as CFArray
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: tile.minX, y: tile.maxY), end: CGPoint(x: tile.maxX, y: tile.minY), options: [])

    // A Mac-style window pane.
    let pane = CGRect(x: 205 * s, y: 250 * s, width: 614 * s, height: 470 * s)
    let panePath = CGPath(roundedRect: pane, cornerWidth: 44 * s, cornerHeight: 44 * s, transform: nil)
    ctx.addPath(panePath); ctx.setFillColor(NSColor.white.withAlphaComponent(0.18).cgColor); ctx.fillPath()
    ctx.addPath(panePath); ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.85).cgColor); ctx.setLineWidth(14 * s); ctx.strokePath()
    // Title-bar dots.
    for i in 0..<3 {
        let r = CGRect(x: pane.minX + (40 + CGFloat(i) * 42) * s, y: pane.maxY - 58 * s, width: 24 * s, height: 24 * s)
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.85).cgColor); ctx.fillEllipse(in: r)
    }

    // Phone inside the pane.
    let phone = CGRect(x: 412 * s, y: 168 * s, width: 230 * s, height: 430 * s)
    let phonePath = CGPath(roundedRect: phone, cornerWidth: 42 * s, cornerHeight: 42 * s, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8 * s), blur: 24 * s, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    ctx.addPath(phonePath); ctx.setFillColor(NSColor(calibratedWhite: 0.08, alpha: 1).cgColor); ctx.fillPath()
    ctx.restoreGState()
    let screen = phone.insetBy(dx: 16 * s, dy: 46 * s)
    let screenPath = CGPath(roundedRect: screen, cornerWidth: 12 * s, cornerHeight: 12 * s, transform: nil)
    let screenColors = [NSColor(calibratedRed: 0.99, green: 0.80, blue: 0.40, alpha: 1).cgColor,
                        NSColor(calibratedRed: 0.98, green: 0.45, blue: 0.45, alpha: 1).cgColor] as CFArray
    ctx.saveGState(); ctx.addPath(screenPath); ctx.clip()
    ctx.drawLinearGradient(CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: screenColors, locations: [0, 1])!,
                           start: CGPoint(x: screen.minX, y: screen.maxY), end: CGPoint(x: screen.maxX, y: screen.minY), options: [])
    ctx.restoreGState()
    // Home button.
    ctx.setStrokeColor(NSColor(calibratedWhite: 0.55, alpha: 1).cgColor); ctx.setLineWidth(5 * s)
    ctx.strokeEllipse(in: CGRect(x: phone.midX - 15 * s, y: phone.minY + 12 * s, width: 30 * s, height: 30 * s))

    // Tap ripple: the "control" part.
    let tap = CGPoint(x: 330 * s, y: 395 * s)
    for (i, alpha) in [(0, 0.95), (1, 0.55), (2, 0.25)] {
        let radius = (34 + CGFloat(i) * 34) * s
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(alpha).cgColor)
        ctx.setLineWidth((i == 0 ? 0 : 10) * s)
        if i == 0 {
            ctx.setFillColor(NSColor.white.withAlphaComponent(alpha).cgColor)
            ctx.fillEllipse(in: CGRect(x: tap.x - radius, y: tap.y - radius, width: radius * 2, height: radius * 2))
        } else {
            ctx.strokeEllipse(in: CGRect(x: tap.x - radius, y: tap.y - radius, width: radius * 2, height: radius * 2))
        }
    }
    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

var images: [[String: String]] = []
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = base * scale
        let name = "icon_\(base)x\(base)\(scale == 2 ? "@2x" : "").png"
        try! draw(size: CGFloat(px)).write(to: outDir.appendingPathComponent(name))
        images.append(["idiom": "mac", "size": "\(base)x\(base)", "scale": "\(scale)x", "filename": name])
    }
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
let json = try! JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
try! json.write(to: outDir.appendingPathComponent("Contents.json"))
print("wrote \(images.count) icon sizes to \(outDir.path)")
