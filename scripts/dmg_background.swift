// Draws the background of the Pocketpane installer window (the DMG), at 1x and 2x: dark, Liquid Glass panels, a pen-drawn arrow,
// one line of instructions.
// Usage: swift scripts/dmg_background.swift <out dir>   -> background.png, background@2x.png
//
// Layout, in points from the window's top-left (scripts/make-dmg.sh puts the icons at these spots):
//   window 700 x 440, Pocketpane.app centred at (180, 205), Applications at (520, 205), icons 128 pt.
// Finder draws icon names in black on any window with a background picture, even in Dark Mode, so each name
// gets a light pill behind it (measured: names sit at y 284-294 in 13 pt system font).
import AppKit
import CoreGraphics

let W: CGFloat = 700, H: CGFloat = 440
let icons: [(name: String, x: CGFloat)] = [("Pocketpane", 180), ("Applications", 520)]
let labelCenterY: CGFloat = 289.5
let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let space = CGColorSpace(name: CGColorSpace.sRGB)!
func gray(_ v: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: v, green: v, blue: v * 0.985, alpha: a) }
let background = CGColor(srgbRed: 0.118, green: 0.118, blue: 0.125, alpha: 1)   // charcoal
let chalk = CGColor(srgbRed: 0.93, green: 0.92, blue: 0.90, alpha: 0.95)          // off-white pen
let heading = "Drag to Applications to install"

/// Small deterministic random numbers, so every build draws the same "hand".
struct Hand {
    var s: UInt64
    mutating func next() -> CGFloat {
        s = s &* 6364136223846793005 &+ 1442695040888963407
        return CGFloat(s >> 11) / CGFloat(1 << 53)
    }
    mutating func wobble(amplitude a: CGFloat) -> (CGFloat) -> CGFloat {
        let f1 = 1.2 + next(), f2 = 3 + 2 * next(), p1 = next() * 6.3, p2 = next() * 6.3
        return { t in a * (0.7 * sin(2 * .pi * f1 * t + p1) + 0.3 * sin(2 * .pi * f2 * t + p2)) }
    }
}

/// A pen stroke along `curve` (t in 0...1): slightly wobbly, a little thicker in the middle, softer at the ends.
func penStroke(_ ctx: CGContext, width: CGFloat, wobble: CGFloat = 0.7, hand: inout Hand, _ curve: (CGFloat) -> CGPoint) {
    let n = 140
    let drift = hand.wobble(amplitude: wobble), pressure = hand.wobble(amplitude: 0.12)
    var left: [CGPoint] = [], right: [CGPoint] = [], widths: [CGFloat] = []
    for i in 0...n {
        let t = CGFloat(i) / CGFloat(n)
        let p = curve(t), q = curve(min(1, t + 0.002)), r = curve(max(0, t - 0.002))
        var dx = q.x - r.x, dy = q.y - r.y
        let len = max((dx * dx + dy * dy).squareRoot(), 0.0001); dx /= len; dy /= len
        let nx = -dy, ny = dx
        let taper = min(1, 0.55 + t * 4) * min(1, 0.45 + (1 - t) * 3)
        let w = width * taper * (1 + pressure(t))
        let c = CGPoint(x: p.x + nx * drift(t), y: p.y + ny * drift(t))
        left.append(CGPoint(x: c.x + nx * w / 2, y: c.y + ny * w / 2))
        right.append(CGPoint(x: c.x - nx * w / 2, y: c.y - ny * w / 2))
        widths.append(w)
    }
    let path = CGMutablePath()
    path.addLines(between: left + right.reversed()); path.closeSubpath()
    for i in [0, n] {
        let mid = CGPoint(x: (left[i].x + right[i].x) / 2, y: (left[i].y + right[i].y) / 2)
        path.addEllipse(in: CGRect(x: mid.x - widths[i] / 2, y: mid.y - widths[i] / 2, width: widths[i], height: widths[i]))
    }
    ctx.addPath(path); ctx.setFillColor(chalk); ctx.fillPath()
}

func cubic(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> (CGFloat) -> CGPoint {
    { t in
        let u: CGFloat = 1 - t
        let k0: CGFloat = u * u * u, k1: CGFloat = 3 * u * u * t, k2: CGFloat = 3 * u * t * t, k3: CGFloat = t * t * t
        let x: CGFloat = k0 * a.x + k1 * b.x + k2 * c.x + k3 * d.x
        let y: CGFloat = k0 * a.y + k1 * b.y + k2 * c.y + k3 * d.y
        return CGPoint(x: x, y: y)
    }
}
func line(_ a: CGPoint, _ b: CGPoint, bow: CGFloat) -> (CGFloat) -> CGPoint {
    let mx: CGFloat = (a.x + b.x) / 2 - (b.y - a.y) * bow
    let my: CGFloat = (a.y + b.y) / 2 + (b.x - a.x) * bow
    return { t in
        let u: CGFloat = 1 - t
        let k0: CGFloat = u * u, k1: CGFloat = 2 * u * t, k2: CGFloat = t * t
        return CGPoint(x: k0 * a.x + k1 * mx + k2 * b.x, y: k0 * a.y + k1 * my + k2 * b.y)
    }
}

// MARK: Liquid Glass

func white(_ a: CGFloat) -> CGColor { CGColor(srgbRed: 1, green: 1, blue: 1, alpha: a) }
func black(_ a: CGFloat) -> CGColor { CGColor(srgbRed: 0, green: 0, blue: 0, alpha: a) }
func gradient(_ stops: [(CGColor, CGFloat)]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map(\.0) as CFArray, locations: stops.map(\.1))!
}

/// Dark, clear glass: a soft float shadow, a faint lift of the backdrop, a sheen at the top, and a rim that
/// catches light at the top-left and bottom-right corners.
func darkGlass(_ ctx: CGContext, _ r: CGRect, radius: CGFloat) {
    let shape = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 28, color: black(0.45))
    ctx.addPath(shape); ctx.setFillColor(background); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape); ctx.clip()
    ctx.setFillColor(white(0.045)); ctx.fill(r)
    ctx.drawLinearGradient(gradient([(white(0.09), 0), (white(0.0), 1)]),
                           start: CGPoint(x: 0, y: r.minY), end: CGPoint(x: 0, y: r.minY + r.height * 0.45), options: [])
    // lensing: the glass is a little brighter just inside its edge
    ctx.addPath(CGPath(roundedRect: r.insetBy(dx: 1, dy: 1), cornerWidth: radius - 1, cornerHeight: radius - 1, transform: nil))
    ctx.setStrokeColor(white(0.035)); ctx.setLineWidth(10); ctx.strokePath()
    ctx.restoreGState()

    rim(ctx, r, radius: radius, stops: [(white(0.60), 0), (white(0.10), 0.35), (white(0.05), 0.6), (white(0.34), 1)])
}

/// Light, frosted glass for the name pills: bright enough for Finder's black text.
func lightGlass(_ ctx: CGContext, _ r: CGRect, radius: CGFloat) {
    let shape = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: 3), blur: 10, color: black(0.45))
    ctx.addPath(shape); ctx.setFillColor(CGColor(srgbRed: 0.80, green: 0.80, blue: 0.82, alpha: 1)); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape); ctx.clip()
    ctx.drawLinearGradient(gradient([(white(0.55), 0), (white(0.12), 0.5), (black(0.06), 1)]),
                           start: CGPoint(x: 0, y: r.minY), end: CGPoint(x: 0, y: r.maxY), options: [])
    ctx.restoreGState()

    rim(ctx, r, radius: radius, stops: [(white(1.0), 0), (white(0.45), 0.5), (white(0.75), 1)], width: 1.2)
}

/// A thin edge highlight, brightest where the light hits (gradient runs top-left to bottom-right).
func rim(_ ctx: CGContext, _ r: CGRect, radius: CGFloat, stops: [(CGColor, CGFloat)], width: CGFloat = 1) {
    let inset = r.insetBy(dx: width / 2, dy: width / 2)
    ctx.saveGState()
    ctx.addPath(CGPath(roundedRect: inset, cornerWidth: radius - width / 2, cornerHeight: radius - width / 2, transform: nil))
    ctx.setLineWidth(width); ctx.replacePathWithStrokedPath(); ctx.clip()
    ctx.drawLinearGradient(gradient(stops), start: CGPoint(x: r.minX, y: r.minY), end: CGPoint(x: r.maxX, y: r.maxY), options: [])
    ctx.restoreGState()
}

func rounded(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
    let base = NSFont.systemFont(ofSize: size, weight: weight)
    return NSFont(descriptor: base.fontDescriptor.withDesign(.rounded) ?? base.fontDescriptor, size: size) ?? base
}

/// Text centred on `center` (top-down points).
func text(_ ctx: CGContext, _ s: String, center: CGPoint, font: NSFont, color: NSColor) {
    let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
    let sz = a.size()
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
    a.draw(at: CGPoint(x: center.x - sz.width / 2, y: center.y - sz.height / 2))
    NSGraphicsContext.restoreGraphicsState()
}

func render(scale s: CGFloat, name: String) {
    let ctx = CGContext(data: nil, width: Int(W * s), height: Int(H * s), bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.translateBy(x: 0, y: H * s); ctx.scaleBy(x: s, y: -s)   // top-down points from here on
    ctx.setFillColor(background); ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))

    // A floating glass panel under the icons and the arrow.
    darkGlass(ctx, CGRect(x: 62, y: 124, width: 576, height: 196), radius: 36)

    // Light glass pills where Finder writes the names (in black).
    for icon in icons {
        let w = NSAttributedString(string: icon.name, attributes: [.font: NSFont.systemFont(ofSize: 13)]).size().width + 26
        lightGlass(ctx, CGRect(x: icon.x - w / 2, y: labelCenterY - 12, width: w, height: 24), radius: 12)
    }

    // The heading sits in a glass capsule, like a Tahoe toolbar.
    let headingFont = rounded(17, .semibold)
    let headingWidth = NSAttributedString(string: heading, attributes: [.font: headingFont]).size().width + 44
    darkGlass(ctx, CGRect(x: 350 - headingWidth / 2, y: 62, width: headingWidth, height: 40), radius: 20)

    var hand = Hand(s: 20261207)
    // The arrow: one loose arc from the app towards Applications, then two quick flicks for the head.
    let shaft = cubic(CGPoint(x: 262, y: 196), CGPoint(x: 300, y: 138), CGPoint(x: 398, y: 132), CGPoint(x: 438, y: 186))
    penStroke(ctx, width: 3.4, hand: &hand, shaft)
    let tip = shaft(1), before = shaft(0.95)
    let ang = atan2(tip.y - before.y, tip.x - before.x)
    for (spread, length) in [(0.58 as CGFloat, 27 as CGFloat), (-0.50, 22)] {
        let back = ang + .pi + spread
        let end = CGPoint(x: tip.x + cos(back) * length, y: tip.y + sin(back) * length)
        penStroke(ctx, width: 3.2, wobble: 0.15, hand: &hand, line(tip, end, bow: 0.04))
    }

    text(ctx, heading, center: CGPoint(x: 350, y: 82), font: headingFont,
         color: NSColor(srgbRed: 0.95, green: 0.94, blue: 0.92, alpha: 1))
    let note = NSColor(white: 0.56, alpha: 1)
    text(ctx, "Opening it the first time? Right-click Pocketpane in Applications and choose Open.",
         center: CGPoint(x: 350, y: 372), font: rounded(12.5, .regular), color: note)
    text(ctx, "On macOS 15 or later: System Settings → Privacy & Security → Open Anyway.",
         center: CGPoint(x: 350, y: 393), font: rounded(12.5, .regular), color: note)

    let img = ctx.makeImage()!
    let url = out.appendingPathComponent(name)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, [kCGImagePropertyDPIWidth: 72 * s, kCGImagePropertyDPIHeight: 72 * s] as CFDictionary)
    CGImageDestinationFinalize(dest)
    print("wrote \(url.path) (\(img.width)x\(img.height))")
}

render(scale: 1, name: "background.png")
render(scale: 2, name: "background@2x.png")
