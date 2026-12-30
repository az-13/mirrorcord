import AppKit
import CoreMedia
import CoreText
import CoreImage
import CoreVideo
import ImageIO

/// iOS draws a "demo" status bar (9:41, full battery) into every USB screen capture, and nothing on the Mac can switch
/// that off. This puts the real clock and battery back by repainting the video itself, frame by frame, before it is
/// shown: iOS's own "9:41" and battery are found in the picture, removed pixel by pixel (each stroke is filled in from
/// the background around it, so gradients, blur and moving video stay intact), and the real ones are drawn where iOS
/// drew its own. They copy iOS's look from the items they replace: the time's format and font weight are matched to
/// iOS's "9:41", and the battery is iOS's own battery shape, filled to the real level. Screenshots get them too.
///
/// It only paints where it finds iOS's exact demo items (their shape is fixed, so it learns them over the first few
/// frames). Anything else there (the Lock Screen's padlock, a call or recording pill, a full-screen app with no
/// status bar) doesn't match, and is left alone. Signal and Wi-Fi stay as iOS draws them: the iPhone doesn't report
/// them over USB.
final class StatusBarPainter {
    /// Where to look, in screen points of the picture as it arrives (portrait, or the iPad's current orientation).
    struct Geometry: Equatable {
        var width: CGFloat
        /// Holds iOS's time (and the date on iPad), with room around it.
        var timeSearch: CGRect
        /// Holds iOS's battery at its right end (and the percentage left of it on iPad).
        var batterySearch: CGRect
        /// The time is the first item in the box (the left "ear" of a notch or Dynamic Island phone); otherwise
        /// everything in the box is the time.
        var timeIsLeftmostItem: Bool
        /// Rough height of the time's digits, to reject things that aren't the time.
        var digitHeight: CGFloat
        var isPad: Bool
    }

    private let lock = NSLock()
    private var sharedSpec: DeviceSpec?
    private var sharedInfo: DeviceInfo?
    private var sharedEnabled = true

    var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return sharedEnabled }
        set { lock.lock(); sharedEnabled = newValue; lock.unlock() }
    }

    /// The device in the picture; nil while there is none. Where its status bar is follows from each frame's own size, so
    /// it's right from the first frame after the device turns.
    func setSpec(_ spec: DeviceSpec?) {
        lock.lock(); sharedSpec = spec; lock.unlock()
    }

    /// nil: nothing is known about the device, so nothing is painted (not the last device's battery and time).
    func update(info: DeviceInfo?) {
        lock.lock(); sharedInfo = info; lock.unlock()
    }

    // MARK: Frame queue state

    /// iOS's demo item as learned from the first frames: where it is, how many pixels it covers, and (once sure)
    /// exactly how it looks.
    private struct Learned {
        var rect: PixelRect; var count: Int; var confirmations: Int; var misses = 0
        var template: Template?
    }
    private let pad = PadStatusBar()
    private var learnedTime: Learned?
    private var learnedBattery: Learned?
    private var learnedFor: String = ""

    /// How iOS draws its time on this iPhone, measured from its own "9:41": the font weight and letter spacing that
    /// reproduce it, the digits' height, and whether the hour has a leading zero (24-hour time).
    private struct TimeStyle {
        var weight: NSFont.Weight = .semibold
        var kern: CGFloat = 0
        var digitHeight: CGFloat
        var twentyFour: Bool?
        var inkMidX: Int, inkBottom: Int
        /// "9:41 AM": Home button iPhones write AM or PM too in 12-hour time.
        var marker: (font: Sprite.Font, space: String)?
        /// More than "09:41" has: it may be that.
        var isLong = false
    }
    private var timeStyle: TimeStyle?
    private var timeReading: PadStatusBar.Reading<TimeStyle>?
    private let reader = DispatchQueue(label: "io.github.az-13.mirrorcord.statusbar", qos: .userInitiated)

    private var formatter = DateFormatter()
    private var formatterKey = ""
    private var textKey = ""
    private var text = ""
    private var lastTextCheck: CFTimeInterval = 0

    private var pixelsPerPoint: CGFloat = 2
    private var hasHomeButton = false
    private let debug = UserDefaults.standard.bool(forKey: "statusBarDebug")
    private var lastDebug: CFTimeInterval = 0
    private var lastDebugImage: CFTimeInterval = 0
    private func now() -> CFTimeInterval { CACurrentMediaTime() }
    private var timeSprite: Sprite?
    private var batterySprite: Sprite?
    /// For the moment in which an app opens or closes, and when the time and the battery were last where they belong.
    private var moving: MovingStatusBar?
    private var framesWithout = 0   // the bar in its place
    private var timeInPlace: CFTimeInterval = 0, batteryInPlace: CFTimeInterval = 0

    /// Called on the capture's frame queue for every frame, before it is shown.
    func paint(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        let spec = sharedSpec, info = sharedInfo, enabled = sharedEnabled
        lock.unlock()
        guard enabled, let spec, let info, let percent = info.batteryPercent,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let geometry = Geometry.make(spec: spec, pictureSize: CGSize(width: CVPixelBufferGetWidth(buffer),
                                                                          height: CVPixelBufferGetHeight(buffer))),
              CVPixelBufferGetWidth(buffer) > 320, CVPixelBufferGetHeight(buffer) > 320,
              let frame = Frame(buffer) else { return }
        var saveTo: (URL, Int)?
        defer {
            frame.done()
            if let (url, rows) = saveTo { frame.saveTop(rows: rows, to: url) }   // once unlocked, so it sees the paint
        }

        if geometry.isPad {
            pad.paint(frame, geometry: geometry, info: info, percent: percent, scale: CGFloat(frame.width) / geometry.width)
            return
        }

        let key = "\(frame.width)x\(frame.height) \(geometry.width)"
        if key != learnedFor {
            learnedFor = key; learnedTime = nil; learnedBattery = nil; timeStyle = nil; timeReading = nil
            timeSprite = nil; batterySprite = nil; moving = nil
        }
        let k = CGFloat(frame.width) / geometry.width   // pixels per point
        pixelsPerPoint = k
        hasHomeButton = spec.hasHomeButton

        // Time
        let timeBox = frame.pixelRect(geometry.timeSearch, scale: k)
        var timeInk: Int?
        let timeFound = frame.find(in: timeBox, gap: Int(2.5 * k), pick: geometry.timeIsLeftmostItem ? .leftmost : .all)
        if let found = timeFound {
            let expected = geometry.digitHeight * k
            let plausible = Double(found.rect.height) > Double(expected) * 0.6 && Double(found.rect.height) < Double(expected) * 1.45
                && found.rect.width >= found.rect.height * 2   // "9:41" is wide; the Lock Screen's padlock isn't
            if plausible, confirm(&learnedTime, found) {
                if learnedTime?.template == nil {
                    let template = frame.template(of: found.rect, polarity: found.polarity)
                    learnedTime?.template = template
                    let style = measureTime(template, at: found.rect)
                    timeStyle = style.isLong ? nil : style
                    // This one takes longer, and the picture mustn't wait for it.
                    timeReading = !style.isLong ? nil : PadStatusBar.Reading(found.rect, on: reader) {
                        Self.measureMarker(template, at: found.rect, info: info, k: k, otherwise: style)
                    }
                    timeSprite = nil; moving = nil
                }
                if let result = timeReading?.result { timeStyle = result; timeReading = nil }
                frame.erase(found.rect.insetBy(-2), polarity: found.polarity)
                timeInk = found.polarity
            }
        }
        if timeInk == nil, timeStyle != nil, let polarity = stillThere(&learnedTime, in: frame, found: timeFound), let l = learnedTime, let template = l.template {
            frame.erase(template, x: max(0, l.rect.x0 - 1), y: max(3, l.rect.y0 - 1))
            timeInk = polarity
        }
        if let ink = timeInk, let style = timeStyle {
            // Centred where iOS's time was, its digits on the same line.
            let sprite = timeSprite(info: info, style: style, white: ink > 0)
            frame.draw(sprite, x: style.inkMidX - sprite.inkX - sprite.inkWidth / 2, inkBottom: style.inkBottom)
        }

        // Battery
        let batteryBox = frame.pixelRect(geometry.batterySearch, scale: k)
        let batteryFound = frame.find(in: batteryBox, gap: Int(1.8 * k), pick: .rightmost)
        if debug, CACurrentMediaTime() - lastDebug > 3 {
            lastDebug = CACurrentMediaTime()
            Log.info("status bar: frame \(frame.width)x\(frame.height) k=\(k) time \(String(describing: learnedTime?.rect)) style \(String(describing: timeStyle)) battery \(String(describing: batteryFound?.rect)) learned \(String(describing: learnedBattery?.rect)) template \(learnedBattery?.template != nil)")
        }
        var batteryInk: Int?
        if let found = batteryFound {
            let h = Double(found.rect.height), w = Double(found.rect.width)
            let plausible = h > Double(5 * k) && h < Double(16 * k) && w / h > 1.6 && w / h < 2.8
            if plausible, confirm(&learnedBattery, found) {
                if learnedBattery?.template == nil {
                    learnedBattery?.template = frame.template(of: found.rect, polarity: found.polarity)
                    batterySprite = nil; moving = nil
                }
                frame.erase(found.rect.insetBy(-2), polarity: found.polarity)
                batteryInk = found.polarity
                if debug, let path = UserDefaults.standard.string(forKey: "statusBarDebugImage"), now() - lastDebugImage > 3 {
                    lastDebugImage = now()
                    saveTo = (URL(fileURLWithPath: path), Int(48 * k))
                }
            }
        }
        if batteryInk == nil, let polarity = stillThere(&learnedBattery, in: frame, found: batteryFound), let l = learnedBattery, let template = l.template {
            frame.erase(template, x: max(0, l.rect.x0 - 1), y: max(3, l.rect.y0 - 1))
            batteryInk = polarity
        }
        if let ink = batteryInk, let learned = learnedBattery, let template = learned.template {
            let sprite = batterySprite(template, percent: percent, charging: info.charging || (info.fullyCharged && percent >= 99),
                                       white: ink > 0, numberInside: PhoneClock.showsPercentage)
            frame.draw(sprite, x: learned.rect.x0 - 1, inkBottom: learned.rect.y0 - 1 + sprite.inkBottom)
        }
        if timeInk != nil { timeInPlace = now() }
        if batteryInk != nil { batteryInPlace = now() }
        paintMoving(frame, k: k, info: info, percent: percent, time: timeInk == nil, battery: batteryInk == nil)
    }

    /// What isn't where it belongs, and was a moment ago: an app is opening or closing, and takes it along. `time`, `battery`:
    /// that one isn't.
    private func paintMoving(_ frame: Frame, k: CGFloat, info: DeviceInfo, percent: Int, time timeGone: Bool, battery batteryGone: Bool) {
        guard timeGone || batteryGone else { framesWithout = 0; return }
        framesWithout += 1
        let since = now() - (!batteryGone ? timeInPlace : !timeGone ? batteryInPlace : max(timeInPlace, batteryInPlace))
        // After a second it's rarely an app closing any more, but it can be one that comes back from the App Switcher:
        // then it's enough to look at every third frame.
        guard since < 1 || (since < 5 && (moving?.isFollowing == true || (timeGone && batteryGone && framesWithout % 3 == 0))), let style = timeStyle,
              let time = learnedTime, let battery = learnedBattery, let timeMask = time.template, let batteryMask = battery.template else { return }
        var bar = moving ?? MovingStatusBar(time: .init(timeMask, x: max(0, time.rect.x0 - 1), y: max(3, time.rect.y0 - 1)),
                                            battery: .init(batteryMask, x: max(0, battery.rect.x0 - 1), y: max(3, battery.rect.y0 - 1)), pixelsPerPoint: k)
        let found = bar.find(in: frame, settling: !batteryGone ? .time : !timeGone ? .battery : nil)
        defer { moving = bar }
        guard let found, bar.isMoving || (since < 1 && (bar.isNew || !timeGone)) else { return }
        if timeGone, let place = found.time {
            frame.erase(bar.time.at(place.scale), x: place.x, y: place.y)
            let text = timeSprite(info: info, style: style, white: place.polarity > 0)
            let at = found.place.point(style.inkMidX - text.inkX - text.inkWidth / 2, style.inkBottom)
            frame.draw(text.scaled(CGFloat(place.scale) / 100), x: at.x, inkBottom: at.y)
        }
        if batteryGone, let place = found.battery {
            frame.erase(bar.battery.at(place.scale), x: place.x, y: place.y)
            let sprite = batterySprite(batteryMask, percent: percent, charging: info.charging || (info.fullyCharged && percent >= 99),
                                       white: place.polarity > 0, numberInside: PhoneClock.showsPercentage)
                .scaled(CGFloat(place.scale) / 100)
            frame.draw(sprite, x: place.x, inkBottom: place.y + sprite.inkBottom)
        }
    }

    /// Which way the learned item is drawn in this frame (1: light, -1: dark), found by its exact shape. That still tells it
    /// from what's behind it where `find` can't: in the fade between two apps, or a faint outline on a grey wallpaper.
    private func stillThere(_ learned: inout Learned?, in frame: Frame, found: Frame.Found?) -> Int? {
        guard var l = learned, let template = l.template else { return nil }
        let x = max(0, l.rect.x0 - 1), y = max(3, l.rect.y0 - 1), m = frame.match(template, x: x, y: y)
        // Strict: where an app fills the screen, its own picture is there, and that must stay as it is.
        guard m.score > 0.93, m.worst > 0.85, m.contrast > 24, frame.endsBeside(template, x: x, y: y, contrast: m.contrast) else { return nil }
        // When more of it shows than was learned (its outline, first seen on a grey wallpaper), it's learned again.
        if (found?.rect.width ?? 0) <= l.rect.width + 2 { l.misses = 0 }
        learned = l
        return m.polarity
    }

    /// True once this detection matches what was learned (iOS's demo items never change). Until then it learns.
    private func confirm(_ learned: inout Learned?, _ found: Frame.Found) -> Bool {
        guard var l = learned else {
            learned = Learned(rect: found.rect, count: found.count, confirmations: 1)
            return false
        }
        let same = l.rect.isClose(to: found.rect, tolerance: 2) && abs(found.count - l.count) <= max(6, l.count / 4)
        if l.confirmations >= 6 {
            // Something else steadily in its place for a while (it was learned from the wrong thing, or iOS moved it):
            // learn again.
            l.misses = same ? 0 : l.misses + 1
            if l.misses > 90 { learned = Learned(rect: found.rect, count: found.count, confirmations: 1); return false }
            learned = l
            return same
        }
        if same {
            l.confirmations += 1
            l.rect = found.rect
            learned = l
            return l.confirmations >= 6
        }
        learned = Learned(rect: found.rect, count: found.count, confirmations: 1)
        return false
    }

    // MARK: Measuring iOS's own items

    /// Works out how to draw the time so it looks exactly like iOS's: renders iOS's own demo time ("9:41", or "09:41"
    /// with 24-hour time) in each weight of San Francisco, spaced to the same width, and keeps whichever matches best.
    private func measureTime(_ t: Template, at rect: PixelRect) -> TimeStyle {
        // Ink box of the strokes (half coverage and up), in template pixels.
        var x0 = t.width, x1 = -1, y0 = t.height, y1 = -1
        var columnInk = [Float](repeating: 0, count: t.width)
        for y in 0..<t.height { for x in 0..<t.width {
            let a = t.alpha[y * t.width + x]
            columnInk[x] = max(columnInk[x], a)
            if a >= 0.5 { x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) }
        } }
        let originX = rect.x0 - 1, originY = rect.y0 - 1
        guard x1 >= x0, y1 >= y0 else {
            return TimeStyle(digitHeight: CGFloat(rect.height), twentyFour: nil, inkMidX: rect.midX, inkBottom: rect.y1)
        }
        var style = TimeStyle(digitHeight: CGFloat(y1 - y0 + 1), twentyFour: nil,
                              inkMidX: originX + (x0 + x1 + 1) / 2, inkBottom: originY + y1)
        // Glyphs: runs of inked columns. "09:41" has five, "9:41" four.
        var glyphs = 0, inGlyph = false
        for a in columnInk { if a > 0.35 { if !inGlyph { glyphs += 1; inGlyph = true } } else if a < 0.12 { inGlyph = false } }
        style.isLong = glyphs > 5
        let demo = glyphs >= 5 ? "09:41" : "9:41"
        style.twentyFour = glyphs >= 5
        let inkWidth = CGFloat(x1 - x0 + 1)
        var best = Float.greatestFiniteMagnitude
        for weight in [NSFont.Weight.regular, .medium, .semibold, .bold] {
            let plain = Sprite.text(demo, digitHeight: style.digitHeight, weight: weight, color: .white,
                                    pixelsPerPoint: pixelsPerPoint)
            let kern = (inkWidth - CGFloat(plain.inkWidth)) / CGFloat(demo.count - 1)
            let s = Sprite.text(demo, digitHeight: style.digitHeight, weight: weight, color: .white,
                                pixelsPerPoint: pixelsPerPoint, kern: kern)
            // Line the two up by their ink's left and bottom edges and compare coverage pixel by pixel.
            let dx = s.inkX - x0, dy = s.inkBottom - y1
            var difference: Float = 0
            for y in 0..<t.height { for x in 0..<t.width {
                let sx = x + dx, sy = y + dy
                let other = (sx >= 0 && sy >= 0 && sx < s.width && sy < s.height) ? s.alpha[sy * s.width + sx] : 0
                let d = t.alpha[y * t.width + x] - other
                difference += d * d
            } }
            if difference < best { best = difference; style.weight = weight; style.kern = kern }
        }
        Log.info("status bar: iOS time looks like \(demo), weight \(style.weight.rawValue), spacing \(String(format: "%.2f", style.kern)) px")
        return style
    }

    /// The same for "9:41 AM".
    private static func measureMarker(_ t: Template, at rect: PixelRect, info: DeviceInfo, k: CGFloat, otherwise: TimeStyle) -> TimeStyle {
        guard let found = PadStatusBar.readMarker(t, info: info, k: k) else { return otherwise }
        var style = otherwise
        style.twentyFour = false
        style.marker = (found.font, found.space)
        style.inkBottom = rect.y0 - 1 + Int(found.pen.y.rounded()) - 1
        Log.info("status bar: iOS time has AM or PM, \(found.font)")
        return style
    }

    // MARK: Sprites

    private func timeSprite(info: DeviceInfo, style: TimeStyle, white: Bool) -> Sprite {
        let now = CACurrentMediaTime()
        if now - lastTextCheck > 0.5 || text.isEmpty {
            lastTextCheck = now
            // 24-hour time is "09:41" in most languages, but "9:41" in some (Japanese, Spanish, Czech): there, only the
            // iPhone's setting tells it from 12-hour time.
            let hours24 = DateFormatter.dateFormat(fromTemplate: "Hmm", options: 0, locale: info.locale) ?? "HH:mm"
            let sameAs12 = !hours24.contains("HH") && style.twentyFour == false
            let choice = PhoneClock.clock
            let twentyFour = choice == .automatic ? (sameAs12 ? info.uses24HourClock : style.twentyFour ?? info.uses24HourClock)
                : choice == .twentyFour
            let fk = "\(info.timeZone.identifier) \(info.locale.identifier)"
            if fk != formatterKey {
                formatterKey = fk
                formatter = DateFormatter()
                formatter.timeZone = info.timeZone
                formatter.locale = info.locale
            }
            let date = Date().addingTimeInterval(info.clockOffset)
            // AM or PM: where iOS's time has it, and on Home button iPhones, which always write it in 12-hour time.
            let marked = choice != .twentyFour && (style.marker != nil || (choice == .twelve && hasHomeButton))
            formatter.dateFormat = marked ? PadStatusBar.Texts.timeFormat(.twelveWithMarker, info: info, space: style.marker?.space)
                : twentyFour ? (sameAs12 ? "H:mm" : "HH:mm") : "h:mm"
            text = formatter.string(from: date)
        }
        let key = "\(text) \(white)"
        if key != textKey || timeSprite == nil {
            textKey = key
            timeSprite = style.marker.map { Sprite.BigText(text, font: $0.font).sprite(shiftX: 0, shiftY: 0, white: white) }
                ?? Sprite.text(text, digitHeight: style.digitHeight, weight: style.weight,
                               color: white ? .white : .black, pixelsPerPoint: pixelsPerPoint, kern: style.kern)
        }
        return timeSprite!
    }

    private var batteryKey = ""
    private func batterySprite(_ template: Template, percent: Int, charging: Bool, white: Bool, numberInside: Bool) -> Sprite {
        let key = "\(percent) \(charging) \(white) \(numberInside)"
        if key != batteryKey || batterySprite == nil {
            batteryKey = key
            batterySprite = Sprite.battery(from: numberInside ? template : template.outlined ?? template, percent: percent, charging: charging, white: white,
                                           numberInside: numberInside)
        }
        return batterySprite!
    }
}

extension StatusBarPainter.Geometry {
    /// Where iOS puts its status bar on this device, for a picture of `pictureSize` pixels. Nil when it shows none
    /// (an iPhone in landscape).
    static func make(spec: DeviceSpec, pictureSize: CGSize) -> Self? {
        guard pictureSize.width > 0 else { return nil }
        let landscape = pictureSize.width > pictureSize.height
        let portrait = spec.screenPoints
        if spec.kind == .pad {
            let w = landscape ? portrait.height : portrait.width
            // Room for the date and larger text; how tall the bar is depends on the iPadOS version (see PadStatusBar).
            return Self(width: w, timeSearch: CGRect(x: 2, y: 1, width: 270, height: 40),
                        batterySearch: CGRect(x: w - 150, y: 1, width: 148, height: 40),
                        timeIsLeftmostItem: false, digitHeight: 8.6, isPad: true)
        }
        guard !landscape else { return nil }
        let w = portrait.width
        switch spec.cutout {
        case .none:
            // Home button iPhones: 20-point bar, time in the middle, battery at the right edge.
            return Self(width: w, timeSearch: CGRect(x: w / 2 - 36, y: 0.5, width: 72, height: 19),
                        batterySearch: CGRect(x: w - 48, y: 0.5, width: 46, height: 19),
                        timeIsLeftmostItem: false, digitHeight: 8.8, isPad: false)
        case .notch(let notchWidth):
            let ear = (w - notchWidth) / 2
            return Self(width: w, timeSearch: CGRect(x: 6, y: 4, width: ear - 8, height: 40),
                        batterySearch: CGRect(x: w - ear + 4, y: 4, width: ear - 8, height: 40),
                        timeIsLeftmostItem: true, digitHeight: 12, isPad: false)
        case .island:
            let ear = (w - 126) / 2
            return Self(width: w, timeSearch: CGRect(x: 8, y: 8, width: ear - 10, height: 44),
                        batterySearch: CGRect(x: w - ear + 2, y: 8, width: ear - 8, height: 44),
                        timeIsLeftmostItem: true, digitHeight: 12, isPad: false)
        }
    }
}

// MARK: - Pixels

struct PixelRect: Equatable {
    var x0: Int, y0: Int, x1: Int, y1: Int   // inclusive
    var width: Int { x1 - x0 + 1 }
    var height: Int { y1 - y0 + 1 }
    var midX: Int { (x0 + x1 + 1) / 2 }

    func insetBy(_ d: Int) -> PixelRect { PixelRect(x0: x0 + d, y0: y0 + d, x1: x1 - d, y1: y1 - d) }

    func isClose(to o: PixelRect, tolerance t: Int) -> Bool {
        abs(x0 - o.x0) <= t && abs(x1 - o.x1) <= t && abs(y0 - o.y0) <= t && abs(y1 - o.y1) <= t
    }
}

/// A rendered status bar item, ready to blend into a YUV frame: per pixel, coverage and the colour's Y, Cb, Cr.
struct Sprite {
    let width: Int, height: Int
    var alpha: [Float]
    var y: [Float], cb: [Float], cr: [Float]   // the colour (not premultiplied), 0...1 luma, -0.5...0.5 chroma
    /// Left edge and width of the ink, and the row where the ink ends (its bottom), in sprite pixels.
    var inkX: Int, inkWidth: Int, inkBottom: Int

    /// Draws with CoreGraphics into a bitmap, then keeps it as coverage + colour.
    static func render(width: Int, height: Int, _ draw: (CGContext) -> Void) -> (alpha: [Float], y: [Float], cb: [Float], cr: [Float]) {
        let w = max(1, width), h = max(1, height)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            // y down, like the frame
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)
            ctx.setShouldSmoothFonts(false)
            ctx.setAllowsFontSmoothing(false)
            ctx.setShouldAntialias(true)
            draw(ctx)
        }
        var a = [Float](repeating: 0, count: w * h), yy = a, u = a, v = a
        for i in 0..<(w * h) {
            let alpha = Float(bytes[i * 4 + 3]) / 255
            guard alpha > 0 else { continue }
            let r = Float(bytes[i * 4]) / 255 / alpha, g = Float(bytes[i * 4 + 1]) / 255 / alpha, b = Float(bytes[i * 4 + 2]) / 255 / alpha
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            a[i] = alpha
            yy[i] = luma
            u[i] = (b - luma) / 1.8556
            v[i] = (r - luma) / 1.5748
        }
        return (a, yy, u, v)
    }

    /// Text whose digits are `digitHeight` pixels tall, in the system font (San Francisco, as on iOS).
    static func text(_ string: String, digitHeight: CGFloat, weight: NSFont.Weight, color: NSColor,
                     pixelsPerPoint: CGFloat, kern: CGFloat = 0) -> Sprite {
        // Size the font so its digits are exactly as tall as iOS's were.
        let probe = NSFont.systemFont(ofSize: 100, weight: weight)
        let digitInk = CTLineGetImageBounds(CTLineCreateWithAttributedString(
            NSAttributedString(string: "0123456789", attributes: [.font: probe])), nil).height
        let size = digitHeight / max(1, digitInk) * 100
        // Drawn in pixels, but shaped for its size in points on the iPhone (San Francisco's small-text design).
        let base = NSFont.systemFont(ofSize: size, weight: weight)
        let optical = CTFontDescriptorCreateWithAttributes([kCTFontOpticalSizeAttribute: size / max(1, pixelsPerPoint)] as CFDictionary)
        let font = CTFontCreateCopyWithAttributes(base as CTFont, size, nil, optical) as NSFont
        // Spacing goes between letters only, so none after the last one.
        let attributed = NSMutableAttributedString(string: string, attributes: [.font: font, .foregroundColor: color, .kern: kern])
        if attributed.length > 0 { attributed.removeAttribute(.kern, range: NSRange(location: attributed.length - 1, length: 1)) }
        let line = CTLineCreateWithAttributedString(attributed)
        let ink = CTLineGetImageBounds(line, nil)
        let pad = 3
        let width = Int(ceil(ink.maxX)) + 2 * pad
        let ascent = Int(ceil(font.ascender)), descent = Int(ceil(-font.descender))
        let height = ascent + descent + 2 * pad
        let baseline = pad + ascent   // from the top
        let pixels = render(width: width, height: height) { ctx in
            ctx.saveGState()
            ctx.translateBy(x: CGFloat(pad), y: CGFloat(baseline))
            ctx.scaleBy(x: 1, y: -1)   // CoreText draws y up
            ctx.textPosition = .zero
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }
        return Sprite(width: width, height: height, alpha: pixels.alpha, y: pixels.y, cb: pixels.cb, cr: pixels.cr,
                      inkX: pad + Int(floor(ink.minX)), inkWidth: Int(ceil(ink.width)),
                      inkBottom: baseline - Int(round(ink.minY)) - 1)
    }

    /// Builds a sprite from per-pixel coverage and colour (sRGB, 0...1).
    static func make(width: Int, height: Int, alpha: [Float], color: (Int) -> (Float, Float, Float),
                     inkX: Int = 0, inkWidth: Int? = nil, inkBottom: Int? = nil) -> Sprite {
        var y = [Float](repeating: 0, count: width * height), cb = y, cr = y
        for i in 0..<(width * height) where alpha[i] > 0 {
            let (r, g, b) = color(i)
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            y[i] = luma; cb[i] = (b - luma) / 1.8556; cr[i] = (r - luma) / 1.5748
        }
        return Sprite(width: width, height: height, alpha: alpha, y: y, cb: cb, cr: cr,
                      inkX: inkX, inkWidth: inkWidth ?? width, inkBottom: inkBottom ?? height - 1)
    }

    private static let boltCorners = [(13.2, 0), (14.1, 0.2), (12.55, 4.65), (15.6, 4.65), (16, 5.2), (10.6, 12), (9.9, 11.7),
                                      (11.45, 7.15), (8.3, 7.15), (7.9, 6.5)].map { CGPoint(x: $0.0, y: $0.1) }

    /// The battery made from iOS's own (full) demo battery: the same shape pixel for pixel, with the part past the
    /// charge dimmed as iOS does, green while charging, red when low, and the percentage cut out of it.
    static func battery(from demo: Template, percent: Int, charging: Bool, white: Bool, numberInside: Bool) -> Sprite {
        let filledIn = numberInside ? demo.filledIn : nil, t = filledIn ?? demo
        // iOS writes the number and a bolt over the green, in the text's colour.
        let written = filledIn != nil && charging
        let w = t.width, h = t.height
        // Body: the columns at (nearly) full height. The tip is the short part after it.
        var heights = [Int](repeating: 0, count: w)
        var inkTop = h, inkBottom = -1
        for y in 0..<h { for x in 0..<w where t.alpha[y * w + x] >= 0.5 {
            heights[x] += 1; inkTop = min(inkTop, y); inkBottom = max(inkBottom, y)
        } }
        let tallest = heights.max() ?? 0
        let bodyColumns = heights.indices.filter { heights[$0] > 0 && Float(heights[$0]) >= Float(tallest) * 0.7 }
        let bodyStart = bodyColumns.first ?? 0, bodyEnd = bodyColumns.last ?? w - 1
        let level = Float(max(0, min(100, percent))) / 100
        let boundary = Float(bodyStart) + Float(bodyEnd - bodyStart + 1) * level
        let dim: Float = 0.35
        // iPads draw an outline with the charge inside it: then only the charge gets shorter.
        var core = PixelRect(x0: w, y0: h, x1: -1, y1: -1)
        for y in 0..<h { for x in 0..<w where t.alpha[y * w + x] > 0.85 {
            core = PixelRect(x0: min(core.x0, x), y0: min(core.y0, y), x1: max(core.x1, x), y1: max(core.y1, y))
        } }
        let middle = h / 2
        let outlined = !numberInside && core.width > h && core.x0 >= 2 && core.x0 < w / 4
            && (0..<max(0, core.x0 - 1)).contains { (0.2...0.75).contains(t.alpha[middle * w + $0]) }

        let foreground: (Float, Float, Float) = white ? (1, 1, 1) : (0, 0, 0)
        let fill: (Float, Float, Float) = charging ? (white ? (0.188, 0.820, 0.345) : (0.204, 0.780, 0.349))
            : percent <= 20 ? (white ? (1, 0.271, 0.227) : (1, 0.231, 0.188)) : foreground

        // The percentage, centred on the body, as a mask to cut out.
        var cut = [Float](repeating: 0, count: w * h)
        if numberInside, inkBottom > inkTop {
            let bodyHeight = CGFloat(inkBottom - inkTop + 1), bodyWidth = CGFloat(bodyEnd - bodyStart + 1)
            let number = "\(percent)"
            func bolt(_ digits: CGFloat) -> CGFloat { written ? digits * 1.05 / 12 : 0 }   // pixels per unit of boltCorners
            var digitHeight = (bodyHeight * 0.6).rounded()
            var font = NSFont.systemFont(ofSize: 10, weight: .bold)
            var line: CTLine!
            var ink = CGRect.zero
            for _ in 0..<(written ? 8 : 3) {
                let probe = CTLineGetImageBounds(CTLineCreateWithAttributedString(NSAttributedString(
                    string: "0123456789", attributes: [.font: NSFont.systemFont(ofSize: 100, weight: .bold)])), nil).height
                font = NSFont.systemFont(ofSize: digitHeight / probe * 100, weight: .bold)
                line = CTLineCreateWithAttributedString(NSAttributedString(string: number, attributes: [.font: font]))
                ink = CTLineGetImageBounds(line, nil)
                if ink.width + bolt(digitHeight) * 8.6 <= bodyWidth - bodyHeight * (written ? 0.25 : 0.5) { break }
                digitHeight -= 1   // "100" has to fit inside the rounded ends
            }
            let centreX = CGFloat(bodyStart) + bodyWidth / 2, centreY = CGFloat(inkTop) + bodyHeight / 2
            let mask = render(width: w, height: h) { ctx in
                ctx.saveGState()
                let unit = bolt(digitHeight), start = centreX - (ink.width + 8.6 * unit) / 2
                ctx.translateBy(x: (start - ink.minX).rounded(), y: (centreY + ink.height / 2 + ink.minY).rounded())
                ctx.scaleBy(x: 1, y: -1)
                ctx.textPosition = .zero
                CTLineDraw(line, ctx)
                ctx.restoreGState()
                guard written else { return }
                ctx.translateBy(x: start + ink.width + 0.5 * unit - 7.9 * unit, y: centreY - 6 * unit)
                ctx.scaleBy(x: unit, y: unit)
                ctx.addLines(between: boltCorners)
                ctx.closePath()
                ctx.setFillColor(CGColor(gray: 1, alpha: 1))
                ctx.fillPath()
            }
            cut = mask.alpha
        }

        // While charging, an iPad's has a bolt in the text's colour, with a point's space around it.
        var bolt = [Float]()
        if outlined, charging {
            let point = CGFloat(core.width) / 20
            func shape(_ space: CGFloat) -> [Float] {
                render(width: w, height: h) { ctx in
                    ctx.translateBy(x: CGFloat(core.x0) - 2 * point, y: CGFloat(core.y0) - 2 * point)
                    ctx.scaleBy(x: point, y: point)
                    ctx.addLines(between: boltCorners)
                    ctx.closePath()
                    ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
                    ctx.setLineWidth(2 * space); ctx.setLineJoin(.round)
                    ctx.drawPath(using: space > 0 ? .fillStroke : .fill)
                }.alpha
            }
            bolt = shape(0)
            cut = shape(1)
        }

        var alpha = [Float](repeating: 0, count: w * h)
        var weights = [Float](repeating: 0, count: w * h)   // share of the charge colour in each pixel
        for y in 0..<h { for x in 0..<w {
            let i = y * w + x
            let a = t.alpha[i]
            if !bolt.isEmpty, cut[i] > 0 {
                let inside = x >= core.x0 - 1 && x <= core.x1 + 1 && y >= core.y0 - 1 && y <= core.y1 + 1
                let edge = Float(core.x0) + max(Float(core.width) * level, 2)
                let rest = a * (inside ? min(1, max(0, edge - Float(x))) : 1) * (1 - cut[i])
                alpha[i] = min(1, rest + bolt[i])
                weights[i] = inside && alpha[i] > 0 ? rest / (rest + bolt[i]) : 0
                continue
            }
            guard a > 0 else { continue }
            if written, x <= bodyEnd {
                let charged = min(1, max(0, boundary - Float(x)))
                let rest = a * (charged + (1 - charged) * dim) * (1 - cut[i])
                alpha[i] = min(1, rest + cut[i])
                weights[i] = alpha[i] > 0 ? a * charged * (1 - cut[i]) / (rest + cut[i]) : 0
                continue
            }
            let charged: Float
            if outlined {
                let inside = x >= core.x0 - 1 && x <= core.x1 + 1 && y >= core.y0 - 1 && y <= core.y1 + 1
                let edge = Float(core.x0) + max(Float(core.width) * level, 2)
                charged = inside ? min(1, max(0, edge - Float(x))) : 0
                alpha[i] = inside ? a * charged : a
                weights[i] = inside ? 1 : 0
            } else if x <= bodyEnd {
                charged = min(1, max(0, boundary - Float(x)))
                alpha[i] = a * (charged + (1 - charged) * dim) * (1 - cut[i])
                weights[i] = charged / max(0.0001, charged + (1 - charged) * dim)
            } else {
                alpha[i] = a * (level >= 1 ? 1 : dim) * (1 - cut[i])
                weights[i] = level >= 1 ? 1 : 0
            }
        } }
        return make(width: w, height: h, alpha: alpha, color: { i in
            let f = weights[i]
            return (fill.0 * f + foreground.0 * (1 - f), fill.1 * f + foreground.1 * (1 - f), fill.2 * f + foreground.2 * (1 - f))
        })
    }
}

/// How an item of iOS's status bar covers its pixels (0...1), measured from the picture, with a 1-pixel margin.
struct Template {
    let width: Int, height: Int
    let alpha: [Float]

    /// iOS draws the battery with the percentage in it as one solid shape, and without it as an outline around the charge.
    /// Its demo battery can be the outline although the percentage is on (iOS 18.7): this is that one filled in, to write the
    /// number on. nil when it has no outline.
    var filledIn: Template? {
        var x0 = width, x1 = -1
        for y in 0..<height { for x in 0..<width where alpha[y * width + x] > 0.85 { x0 = min(x0, x); x1 = max(x1, x) } }
        let middle = height / 2 * width
        guard x1 - x0 + 1 > height, x0 >= 3, x0 < width / 4, let line = alpha[middle..<(middle + x0 - 1)].max(),
              (0.2...0.75).contains(line), let left = (0..<x0).first(where: { alpha[middle + $0] >= line / 2 }) else { return nil }
        let right = min(width - 1, x1 + x0 - left)   // as far from the charge as on the left
        let tip = right + 2 < width ? (0..<height).flatMap { y in ((right + 2)..<width).map { alpha[y * width + $0] } }.max() ?? 0 : 0
        var filled = alpha
        for y in 0..<height {
            let row = y * width
            for x in (right + 1)..<max(width, right + 1) { filled[row + x] = min(1, alpha[row + x] / max(tip, 0.3)) }
            // Everything between the outline's left and right side is as covered as they are.
            var most: Float = 0
            for x in 0...right { most = max(most, alpha[row + x]); filled[row + x] = most }
            most = 0
            for x in (0...right).reversed() { most = max(most, alpha[row + x]); filled[row + x] = min(1, min(filled[row + x], most) / line) }
        }
        return Template(width: width, height: height, alpha: filled)
    }
}

extension Template {
    /// The other way round: iOS's demo battery is the solid shape, and the percentage is switched off. This is the outline
    /// around the charge that iOS draws then, in the same shape. nil when it has an outline.
    var outlined: Template? {
        guard filledIn == nil else { return nil }
        var heights = [Int](repeating: 0, count: width)
        for y in 0..<height { for x in 0..<width where alpha[y * width + x] >= 0.5 { heights[x] += 1 } }
        guard let tallest = heights.max(), tallest > 8, let start = heights.firstIndex(where: { Float($0) >= Float(tallest) * 0.7 }),
              let end = heights.lastIndex(where: { Float($0) >= Float(tallest) * 0.7 }), end - start > tallest else { return nil }
        let middle = height / 2 * width
        guard alpha[(middle + start + 1)...(middle + end - 1)].allSatisfy({ $0 > 0.85 }) else { return nil }
        let point = (Float(tallest) / 12).rounded(), reach = Int(2 * point) + 2
        var made = alpha
        for y in 0..<height { for x in 0..<width where alpha[y * width + x] > 0 {
            let i = y * width + x
            guard x <= end + 1 else { made[i] = alpha[i] * 0.5; continue }   // the tip
            // How far inside the shape's edge.
            var depth = Float(reach)
            for dy in -reach...reach { for dx in -reach...reach {
                let xx = x + dx, yy = y + dy
                let covered = xx >= 0 && yy >= 0 && xx < width && yy < height && xx <= end + 1 ? alpha[yy * width + xx] : 0
                if covered < 0.5 { depth = min(depth, Float(dx * dx + dy * dy).squareRoot()) }
            } }
            func past(_ line: Float) -> Float { min(1, max(0, depth - line)) }
            made[i] = alpha[i] * (0.4 * (1 - past(point)) + past(2 * point))
        } }
        return Template(width: width, height: height, alpha: made)
    }
}

/// What an iPhone doesn't tell over USB, or gets wrong: set by hand in Window > iPhone Status Bar.
enum PhoneClock {
    static let clockKey = "phoneClock", hidesPercentageKey = "phoneHidesPercentage"
    /// `automatic`, `twentyFour` or `twelve`.
    static var clock: PadClock { UserDefaults.standard.string(forKey: clockKey).flatMap(PadClock.init) ?? .automatic }
    static var showsPercentage: Bool { !UserDefaults.standard.bool(forKey: hidesPercentageKey) }
}

/// A capture frame (420v or 420f), locked for writing.
struct Frame {
    let buffer: CVPixelBuffer
    let width: Int, height: Int
    let yBase: UnsafeMutablePointer<UInt8>, yStride: Int
    let cBase: UnsafeMutablePointer<UInt8>, cStride: Int
    let fullRange: Bool

    init?(_ buffer: CVPixelBuffer) {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0), let c = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else {
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return nil
        }
        self.buffer = buffer
        width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        yBase = y.assumingMemoryBound(to: UInt8.self)
        yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        cBase = c.assumingMemoryBound(to: UInt8.self)
        cStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    }

    func done() { CVPixelBufferUnlockBaseAddress(buffer, []) }

    func pixelRect(_ r: CGRect, scale k: CGFloat) -> PixelRect {
        PixelRect(x0: max(0, Int(r.minX * k)), y0: max(0, Int(r.minY * k)),
                  x1: min(width - 1, Int(r.maxX * k)), y1: min(height - 1, Int(r.maxY * k)))
    }

    @inline(__always) func luma(_ x: Int, _ y: Int) -> Int { Int(yBase[y * yStride + x]) }

    struct Found { var rect: PixelRect; var count: Int; var polarity: Int }
    enum Pick { case all, leftmost, rightmost }

    /// Finds status bar text or icons in `box`: pixels well away from their row's background, light on dark or dark
    /// on light. Columns with such pixels make up items; items are split where there is a gap of `gap` columns.
    func find(in box: PixelRect, gap: Int, pick: Pick, faint: Bool = false) -> Found? {
        guard let ink = ink(in: box, gap: gap, faint: faint) else { return nil }
        let chosen: (Int, Int)
        switch pick {
        case .all: chosen = (ink.items.first!.0, ink.items.last!.1)
        case .leftmost: chosen = ink.items.first!
        case .rightmost: chosen = ink.items.last!
        }
        return measure(chosen, in: box, ink)
    }

    /// The items in a box (first and last column of each), and what they were told apart from.
    struct Ink { var items: [(Int, Int)]; var background: [Int]; var polarity: Int; var threshold: Int }

    /// `beside`: what's left and right of the box is background too. `faint`: also takes thin strokes and outlines when
    /// the text itself isn't far from its background, like white on a grey wallpaper.
    func ink(in box: PixelRect, gap: Int, beside: Bool = true, faint: Bool = false) -> Ink? {
        guard box.width > 4, box.height > 4 else { return nil }
        var threshold = 48
        // Background per row: the median of the row across the box and as far again on each side, so that even an
        // item filling most of the box (the battery) is a small part of it.
        let bx0 = beside ? max(0, box.x0 - box.width) : box.x0, bx1 = beside ? min(width - 1, box.x1 + box.width) : box.x1
        var background = [Int](repeating: 0, count: box.height)
        var histogram = [Int](repeating: 0, count: 256)
        for (i, y) in (box.y0...box.y1).enumerated() {
            for j in 0..<256 { histogram[j] = 0 }
            for x in stride(from: bx0, through: bx1, by: 2) { histogram[luma(x, y)] += 1 }   // every other pixel is plenty
            var seen = 0, value = 0
            let half = (bx1 - bx0 + 2) / 4
            for j in 0..<256 { seen += histogram[j]; if seen > half { value = j; break } }
            background[i] = value
        }
        if faint {
            var most = 0
            for (i, y) in (box.y0...box.y1).enumerated() { for x in box.x0...box.x1 { most = max(most, abs(luma(x, y) - background[i])) } }
            guard most > threshold else { return nil }
            threshold = min(threshold, most * 3 / 10)
        }
        // Which way the text goes: lighter or darker than the background.
        var lighter = 0, darker = 0
        for (i, y) in (box.y0...box.y1).enumerated() {
            for x in box.x0...box.x1 {
                let d = luma(x, y) - background[i]
                if d > threshold { lighter += 1 } else if d < -threshold { darker += 1 }
            }
        }
        let polarity = lighter >= darker ? 1 : -1
        guard max(lighter, darker) >= 6 else { return nil }

        var columns = [Int](repeating: 0, count: box.width)
        for (i, y) in (box.y0...box.y1).enumerated() {
            for x in box.x0...box.x1 where (luma(x, y) - background[i]) * polarity > threshold { columns[x - box.x0] += 1 }
        }
        // Items: runs of columns, joined across gaps narrower than `gap`.
        var items: [(Int, Int)] = []
        var start = -1, lastInk = -1
        for (c, n) in columns.enumerated() where n > 0 {
            if start < 0 { start = c } else if c - lastInk > gap { items.append((start, lastInk)); start = c }
            lastInk = c
        }
        if start >= 0 { items.append((start, lastInk)) }
        guard !items.isEmpty else { return nil }
        return Ink(items: items, background: background, polarity: polarity, threshold: threshold)
    }

    /// The rows of an item, and its pixel count.
    func measure(_ chosen: (Int, Int), in box: PixelRect, _ ink: Ink) -> Found? {
        let background = ink.background, polarity = ink.polarity, threshold = ink.threshold
        var y0 = Int.max, y1 = -1, count = 0
        for (i, y) in (box.y0...box.y1).enumerated() {
            for c in chosen.0...chosen.1 where (luma(box.x0 + c, y) - background[i]) * polarity > threshold {
                y0 = min(y0, y); y1 = max(y1, y); count += 1
            }
        }
        guard y1 >= y0 else { return nil }
        // The item mustn't touch the box's ends: then it's cut off, or not a status bar item.
        if chosen.0 == 0 || chosen.1 == box.width - 1 || y0 == box.y0 || y1 == box.y1 { return nil }
        return Found(rect: PixelRect(x0: box.x0 + chosen.0, y0: y0, x1: box.x0 + chosen.1, y1: y1), count: count, polarity: polarity)
    }

    /// For checking: saves the top of the frame, as painted, as a PNG.
    func saveTop(rows: Int, to url: URL) {
        let image = CIImage(cvPixelBuffer: buffer)
        let top = image.cropped(to: CGRect(x: 0, y: image.extent.height - CGFloat(rows), width: image.extent.width, height: CGFloat(rows)))
        guard let cg = CIContext().createCGImage(top, from: top.extent),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, cg, nil)
        CGImageDestinationFinalize(destination)
    }

    /// How the item in `r` covers its pixels: 0 where the background shows, 1 at the item's full colour.
    func template(of item: PixelRect, polarity: Int) -> Template {
        let r = PixelRect(x0: max(0, item.x0 - 1), y0: max(3, item.y0 - 1), x1: min(width - 1, item.x1 + 1),
                          y1: min(height - 4, item.y1 + 1))
        func median3(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> Float { Float(max(min(a, b), min(max(a, b), c))) }
        // The item's own colour: its brightest (or darkest) tenth.
        var values: [Int] = []
        for y in r.y0...r.y1 { for x in r.x0...r.x1 { values.append(luma(x, y)) } }
        values.sort()
        let tenth = max(1, values.count / 10)
        let ink = Float(polarity > 0 ? values.suffix(tenth).reduce(0, +) : values.prefix(tenth).reduce(0, +)) / Float(tenth)
        var alpha = [Float](repeating: 0, count: r.width * r.height)
        for x in r.x0...r.x1 {
            let above = median3(yBase[(r.y0 - 1) * yStride + x], yBase[(r.y0 - 2) * yStride + x], yBase[(r.y0 - 3) * yStride + x])
            let below = median3(yBase[(r.y1 + 1) * yStride + x], yBase[(r.y1 + 2) * yStride + x], yBase[(r.y1 + 3) * yStride + x])
            for y in r.y0...r.y1 {
                let t = Float(y - r.y0 + 1) / Float(r.height + 1)
                let bg = above + (below - above) * t
                let span = ink - bg
                guard abs(span) > 16 else { continue }
                alpha[(y - r.y0) * r.width + (x - r.x0)] = min(1, max(0, (Float(luma(x, y)) - bg) / span))
            }
        }
        return Template(width: r.width, height: r.height, alpha: alpha)
    }

    /// Removes text or an icon from `r`: each column is filled in from the background just above and below it (the
    /// short way across, and never from a neighbouring icon), but only where there is ink, so whatever shows between
    /// the strokes stays as it was.
    func erase(_ r: PixelRect, polarity: Int) {
        let r = PixelRect(x0: max(0, r.x0), y0: max(0, r.y0), x1: min(width - 1, r.x1), y1: min(height - 4, r.y1))
        guard r.width > 0, r.height > 0 else { return }
        let hasAbove = r.y0 >= 3
        let ink: Float = fullRange ? (polarity > 0 ? 255 : 0) : (polarity > 0 ? 235 : 16)
        func median3(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> Float { Float(max(min(a, b), min(max(a, b), c))) }
        var strength = [Float](repeating: 0, count: r.width * r.height)
        for x in r.x0...r.x1 {
            let below = median3(yBase[(r.y1 + 1) * yStride + x], yBase[(r.y1 + 2) * yStride + x], yBase[(r.y1 + 3) * yStride + x])
            let above = hasAbove ? median3(yBase[(r.y0 - 1) * yStride + x], yBase[(r.y0 - 2) * yStride + x],
                                           yBase[(r.y0 - 3) * yStride + x]) : below
            for y in r.y0...r.y1 {
                let t = Float(y - r.y0 + 1) / Float(r.height + 1)
                let bg = above + (below - above) * t
                let i = y * yStride + x
                let value = Float(yBase[i])
                let span = ink - bg
                var s: Float
                if abs(span) > 24 { s = (value - bg) / span } else { s = abs(value - bg) > 24 ? 1 : 0 }
                s = min(1, max(0, s * 3))
                strength[(y - r.y0) * r.width + (x - r.x0)] = s
                yBase[i] = UInt8(max(0, min(255, (value + (bg - value) * s).rounded())))
            }
        }
        // Colour: the same, on the half-size chroma plane.
        let cx0 = r.x0 / 2, cx1 = r.x1 / 2, cy0 = r.y0 / 2, cy1 = r.y1 / 2
        guard cy1 + 2 < height / 2 else { return }
        let chromaAbove = cy0 >= 2
        for cx in cx0...cx1 {
            for channel in 0..<2 {
                let i = cx * 2 + channel
                let below = Float(Int(cBase[(cy1 + 1) * cStride + i]) + Int(cBase[(cy1 + 2) * cStride + i])) / 2
                let above = chromaAbove ? Float(Int(cBase[(cy0 - 1) * cStride + i]) + Int(cBase[(cy0 - 2) * cStride + i])) / 2 : below
                for cy in cy0...cy1 {
                    var s: Float = 0
                    for dy in 0..<2 { for dx in 0..<2 {
                        let px = cx * 2 + dx - r.x0, py = cy * 2 + dy - r.y0
                        if px >= 0, py >= 0, px < r.width, py < r.height { s = max(s, strength[py * r.width + px]) }
                    } }
                    guard s > 0 else { continue }
                    let t = Float(cy - cy0 + 1) / Float(cy1 - cy0 + 2)
                    let bg = above + (below - above) * t
                    let j = cy * cStride + i
                    let value = Float(cBase[j])
                    cBase[j] = UInt8(max(0, min(255, (value + (bg - value) * s).rounded())))
                }
            }
        }
    }

    /// Blends `sprite` in with its left edge at `x` and its ink's bottom row on `inkBottom`.
    func draw(_ sprite: Sprite, x: Int, inkBottom: Int) {
        let ox = x, oy = inkBottom - sprite.inkBottom
        let yScale: Float = fullRange ? 255 : 219, yOffset: Float = fullRange ? 0 : 16
        let cScale: Float = fullRange ? 255 : 224
        for sy in 0..<sprite.height {
            let fy = oy + sy
            guard fy >= 0, fy < height else { continue }
            let row = yBase + fy * yStride
            for sx in 0..<sprite.width {
                let fx = ox + sx
                guard fx >= 0, fx < width else { continue }
                let i = sy * sprite.width + sx
                let a = sprite.alpha[i]
                guard a > 0 else { continue }
                let target = yOffset + sprite.y[i] * yScale
                let value = Float(row[fx])
                row[fx] = UInt8(max(0, min(255, (value + (target - value) * a).rounded())))
            }
        }
        // Chroma: average coverage and colour over each 2x2 block.
        let cy0 = max(0, oy / 2), cy1 = min(height / 2 - 1, (oy + sprite.height) / 2)
        let cx0 = max(0, ox / 2), cx1 = min(width / 2 - 1, (ox + sprite.width) / 2)
        guard cy1 >= cy0, cx1 >= cx0 else { return }
        for cy in cy0...cy1 {
            let row = cBase + cy * cStride
            for cx in cx0...cx1 {
                var a: Float = 0, u: Float = 0, v: Float = 0
                for dy in 0..<2 { for dx in 0..<2 {
                    let sx = cx * 2 + dx - ox, sy = cy * 2 + dy - oy
                    guard sx >= 0, sy >= 0, sx < sprite.width, sy < sprite.height else { continue }
                    let i = sy * sprite.width + sx
                    a += sprite.alpha[i]; u += sprite.cb[i] * sprite.alpha[i]; v += sprite.cr[i] * sprite.alpha[i]
                } }
                guard a > 0 else { continue }
                let coverage = a / 4
                let tu = 128 + u / a * cScale, tv = 128 + v / a * cScale
                let ui = cx * 2, vi = cx * 2 + 1
                row[ui] = UInt8(max(0, min(255, (Float(row[ui]) + (tu - Float(row[ui])) * coverage).rounded())))
                row[vi] = UInt8(max(0, min(255, (Float(row[vi]) + (tv - Float(row[vi])) * coverage).rounded())))
            }
        }
    }
}
