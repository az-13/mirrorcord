import AppKit
import CoreText

/// How the iPad's clock is written: read from iOS's own "9:41" when that settles it, or set by hand (Window > iPad
/// Status Bar), because iPadOS doesn't reliably report the setting.
enum PadClock: String, CaseIterable {
    case automatic, twentyFour, twelve, twelveWithMarker

    static let key = "padClock"
    static let hidesDateKey = "padClockHidesDate"
    static var chosen: PadClock { UserDefaults.standard.string(forKey: key).flatMap(PadClock.init) ?? .automatic }
}

/// The iPad's half of StatusBarPainter. An iPad's bar has more in it than an iPhone's (the time, maybe AM or PM, the
/// date, a percentage beside the battery), and arrives smaller: 1200 pixels across on an 11-inch iPad Pro, so a digit
/// is 12 pixels tall. So this works differently:
///
/// - It learns each of iOS's demo items once, as a mask of how it covers its pixels, and then looks for that mask in
///   every frame. That holds whatever is behind the bar and whether the text is black or white, so the real time is
///   there from an app's first frame, and nothing is painted where the bar isn't shown.
/// - It reads iOS's own demo time by drawing the ways it can be written, in the iPad's language, and comparing. That
///   gives the text size (which depends on the iPadOS version and on Settings > Display > Display Zoom), and tells
///   24-hour time, AM/PM and whether there's a date.
/// - The time and the date are drawn separately, on the same baseline: "月", "(" and "," reach below the digits.
final class PadStatusBar {
    /// One of iOS's demo items: its mask, and where the mask's top left corner goes.
    private struct Item {
        var template: Template
        var x: Int, y: Int
        var showing = false
        /// How light the picture was around it when it was last clearly there, since when it's there, and since when not.
        var around: [Float] = [], shown: CFTimeInterval = 0, lost: CFTimeInterval = 0

        mutating func show() {
            let now = CACurrentMediaTime()
            if !showing, now - lost > 0.25 { shown = now }   // a short gap doesn't count: a light app gave way to a dark one
            showing = true
        }

        mutating func lose() {
            if showing { lost = CACurrentMediaTime() }
            showing = false
        }
    }

    private struct Clock {
        var item: Item
        var kind: Texts.Kind
        /// What iOS puts between the time and AM or PM.
        var space: String
        var font: Sprite.Font
        /// Where the time is written from, from the mask's top left corner.
        var pen: Pen
        /// From the end of the time to the start of the date. nil: iOS shows no date.
        var dateGap: CGFloat?
        var dateStyle = Texts.DateStyle()
        let learned = CACurrentMediaTime()
        /// Frames in a row in which a part of it didn't fit.
        var doubts = 0
    }

    private struct Percent {
        var item: Item
        /// How "100" is written as a percentage: "100%", "100 %", "%100".
        var hundred: String
        var font: Sprite.Font
        /// Where the text ends, from the mask's top left corner.
        var end: Pen
    }

    /// Something that has stayed the same for a few frames.
    private struct Steady {
        var rect: PixelRect, count: Int, frames = 1

        mutating func see(_ f: Frame.Found) -> Bool {
            if rect.isClose(to: f.rect, tolerance: 1), abs(count - f.count) <= max(6, count / 5) { frames += 1 } else {
                self = Steady(rect: f.rect, count: f.count)
            }
            return frames >= Self.needed
        }

        static let needed = 4
    }

    /// Reading text takes a few frames' worth of time, so it's done in the background: the picture mustn't wait for it.
    final class Reading<Item> {
        let rect: PixelRect
        private let lock = NSLock()
        private var answer: Item??

        init(_ rect: PixelRect, on queue: DispatchQueue, _ read: @escaping () -> Item?) {
            self.rect = rect
            queue.async { [self] in
                let item = read()
                lock.lock(); answer = .some(item); lock.unlock()
            }
        }

        /// nil until it's done, then what it found, if anything.
        var result: Item?? { lock.lock(); defer { lock.unlock() }; return answer }
    }

    /// What has been learned for one picture size: portrait and landscape are kept apart, so turning the iPad back
    /// doesn't start over.
    private struct Learned {
        var clock: Clock?
        /// The ways iOS wrote it before: with AM or PM, in 24-hour time, without the date. One of them may come back.
        var otherClocks: [Clock] = []
        var battery: Item?
        var percent: Percent?
        var clockSteady: Steady?, batterySteady: Steady?, percentSteady: Steady?
        /// Being read, off the video's thread.
        var clockReading: Reading<Clock>?, percentReading: Reading<Percent>?
        /// A steady thing that turned out not to be the time or percentage: not looked at again for a while.
        var notClock: (PixelRect, CFTimeInterval)?, notPercent: (PixelRect, CFTimeInterval)?
        var readsInVain = 0
        /// The time with what's beside it, where that was read already. When it's an app's text (not AM, PM or a date),
        /// it mustn't be read over and over.
        var readBeside: [PixelRect] = [], readInVain: CFTimeInterval = 0
        var batteryMisses = 0
        /// The picture's width and its pixels per point.
        var width = 0, scale: CGFloat = 0
        /// Frames spent looking for the time and for the battery.
        var clockLooks = 0, batteryLooks = 0
    }

    /// How far down to look, in points: the bar is 20 to 24 points tall, 32 since iPadOS 26, and Display Zoom makes that
    /// more or less. What's below it belongs to the app, so each is tried for a few frames in turn.
    private static let depths: [CGFloat] = [24, 32, 20, 40]

    private static func depth(_ box: PixelRect, _ looks: Int, k: CGFloat) -> PixelRect {
        var box = box
        box.y1 = min(box.y1, Int(depths[looks / 8 % depths.count] * k))
        return box
    }

    /// The time can be over a narrow sidebar, with something lighter or darker beside it: then only a narrow box tells the
    /// text from its background. Every other round of depths tries that.
    private static func isNarrow(_ looks: Int) -> Bool { looks / 8 / depths.count % 2 == 1 }

    private let reader = DispatchQueue(label: "io.github.az-13.mirrorcord.padstatusbar", qos: .userInitiated)
    private var learned: [String: Learned] = [:]
    private var texts = Texts()
    private var sprites: [String: Sprite] = [:]
    private var batteryKey = "", batterySprite: Sprite?

    /// Draws the real time, date, percentage and battery into the frame. `k`: pixels per point.
    func paint(_ frame: Frame, geometry: StatusBarPainter.Geometry, info: DeviceInfo, percent: Int, scale k: CGFloat) {
        let key = "\(frame.width)x\(frame.height) \(geometry.width)"
        var now = learned[key] ?? Learned()
        now.width = frame.width; now.scale = k
        paintClock(frame, box: frame.pixelRect(geometry.timeSearch, scale: k), digitHeight: geometry.digitHeight * k,
                   info: info, k: k, &now)
        paintBattery(frame, box: frame.pixelRect(geometry.batterySearch, scale: k), info: info, percent: percent, k: k, &now)
        learned[key] = now
    }

    // MARK: Time and date

    private func paintClock(_ frame: Frame, box: PixelRect, digitHeight: CGFloat, info: DeviceInfo, k: CGFloat, _ l: inout Learned) {
        switchBack(frame, k: k, &l)
        if var clock = l.clock, let ink = showing(&clock.item, in: frame) ?? find(&clock.item, in: frame, box: box, k: k) ?? fading(&clock.item, in: frame) {
            // iOS's demo time never changes. A game's or a video's own timer that just passed 9:41 does, within a second.
            if CACurrentMediaTime() - clock.learned < 2, clock.item.showing {
                clock.doubts = frame.match(clock.item.template, x: clock.item.x, y: clock.item.y).worst < 0.8 ? clock.doubts + 1 : 0
                if clock.doubts >= 6 { l.clock = nil; return }
            }
            let more = clock.dateGap == nil && hasMore(after: clock.item, in: frame, k: k)
            l.clock = clock
            if more {
                // Something follows the time now: AM or PM, or the date, if that was just turned on.
                if learnClock(frame, box: box, digitHeight: digitHeight, info: info, k: k, &l), let new = l.clock {
                    if new.kind != clock.kind || new.dateGap != nil {
                        return paintClock(frame, box: box, digitHeight: digitHeight, info: info, k: k, &l)
                    }
                    l.clock = clock
                    l.readInVain = CACurrentMediaTime()
                }
            } else {
                l.clockSteady = nil; l.clockReading = nil; l.readBeside = []; l.readsInVain = 0
            }
            frame.erase(clock.item.template, x: clock.item.x, y: clock.item.y)
            let text = texts.now(info: info, kind: clock.kind, space: clock.space, date: clock.dateGap != nil ? clock.dateStyle : nil)
            let pen = clock.pen.moved(CGFloat(clock.item.x), CGFloat(clock.item.y))
            let end = draw(text.time, clock.font, white: ink > 0, at: pen, in: frame)
            if let gap = clock.dateGap, let date = text.date {
                draw(date, clock.font, white: ink > 0, at: pen.moved(end - pen.x + gap, 0), in: frame)
            }
            return
        }
        l.clock?.item.lose()
        // Not there, or it looks different now (the 24-hour setting changed): learn it, keeping what's known until then.
        learnClock(frame, box: box, digitHeight: digitHeight, info: info, k: k, &l)
    }

    /// When iOS's time isn't as it was, but as it was before that (24-hour time, AM/PM or the date was switched back), there's
    /// no need to read it again.
    private func switchBack(_ frame: Frame, k: CGFloat, _ l: inout Learned) {
        func shows(_ clock: Clock) -> Bool {
            var item = clock.item
            return showing(&item, in: frame) != nil && (clock.dateGap != nil || !hasMore(after: item, in: frame, k: k))
        }
        guard !l.otherClocks.isEmpty, !(l.clock.map(shows) ?? false) else { return }
        for i in l.otherClocks.indices.reversed() {
            l.otherClocks[i].item.showing = false
            guard shows(l.otherClocks[i]) else { continue }
            let back = l.otherClocks.remove(at: i)
            if let now = l.clock { l.otherClocks.append(now) }
            l.clock = back
            return
        }
    }

    /// True when the time was just read: `l.clock` is new then.
    @discardableResult
    private func learnClock(_ frame: Frame, box: PixelRect, digitHeight: CGFloat, info: DeviceInfo, k: CGFloat, _ l: inout Learned) -> Bool {
        if let reading = l.clockReading {
            guard let result = reading.result else { return false }
            l.clockReading = nil
            l.readBeside = l.readBeside.suffix(7) + [reading.rect]
            guard let clock = result else {
                // Read while it was changing, perhaps: soon again, then less and less often.
                l.readsInVain += 1
                l.notClock = (reading.rect, CACurrentMediaTime() + min(3, 0.2 * pow(2, Double(l.readsInVain - 1))))
                return false
            }
            l.readsInVain = 0
            if let old = l.clock { l.otherClocks = l.otherClocks.suffix(4) + [old] }
            l.clock = clock
            return true
        }
        l.clockLooks += 1
        var search = Self.depth(box, l.clockLooks, k: k)
        let narrow = Self.isNarrow(l.clockLooks)
        if narrow { search.x1 = min(search.x1, search.x0 + Int(180 * k)) }
        guard let all = frame.leading(in: search, gap: Int(6 * k), beside: !narrow),
              Double(all.rect.height) > Double(digitHeight) * 0.6, Double(all.rect.height) < Double(digitHeight) * 2.6,
              all.rect.width >= all.rect.height * 2 else { return false }
        if let (rect, until) = l.notClock, rect.isClose(to: all.rect, tolerance: 1), CACurrentMediaTime() < until { return false }
        if l.clock?.item.showing == true,
           CACurrentMediaTime() - l.readInVain < 3 || l.readBeside.contains(where: { $0.isClose(to: all.rect, tolerance: 1) }) { return false }
        if l.clockSteady == nil { l.clockSteady = Steady(rect: all.rect, count: all.count); return false }
        guard l.clockSteady!.see(all) else { return false }
        l.clockSteady = nil
        let item = frame.item(all)
        l.clockReading = Reading(all.rect, on: reader) { Self.readClock(item, info: info, k: k) }
        return false
    }

    /// Reads iOS's demo time: which way it is written, and in what size. nil when it isn't that time at all.
    private static func readClock(_ found: (template: Template, x: Int, y: Int), info: DeviceInfo, k: CGFloat) -> Clock? {
        let t = found.template
        // The time is one of the first texts: "◀ Safari" can come before it, a date or an app's name after it.
        let gap = Int(CGFloat(t.height) * 0.6)
        var runs: [ClosedRange<Int>] = []
        while runs.count < 6, let next = t.run(from: runs.last.map { $0.upperBound + 1 } ?? 0, gap: gap) { runs.append(next) }
        let demo = Texts.demoTimes(info: info)
        for (i, run) in runs.enumerated() {
            let times = fits(demo.map(\.text), in: t, columns: run, k: k).filter { $0.fit.score > 0.85 && $0.fit.worst > 0.7 }
            guard var time = times.first, isDemo(demo[time.index].text, time, in: t, columns: run, k: k) else { continue }
            var last = run.upperBound, gapToDate: CGFloat?, style = Texts.DateStyle(), note = "no date"
            if i + 1 < runs.count {
                // The date in the iPad's language; if that isn't it, in any other (what the iPad reports may be missing or
                // wrong). It's in the time's font, so it also settles which of the likely ones that is.
                func read(_ styles: [Texts.DateStyle], _ times: ArraySlice<TextFit>, above least: Float) -> Bool {
                    var seen = Set<String>()
                    let all = styles.map { ($0, Texts.demoDate(info: info, style: $0)) }.filter { seen.insert($0.1).inserted }
                    let both = times.compactMap { time in
                        fits(all.map(\.1), in: t, columns: runs[i + 1], k: k, font: time.font).first.map { (time: time, date: $0) }
                    }
                    guard let best = both.max(by: { $0.time.fit.score + $0.date.fit.score < $1.time.fit.score + $1.date.fit.score }),
                          best.date.fit.score > least else { return false }
                    time = best.time; style = all[best.date.index].0; last = runs[i + 1].upperBound
                    let end = time.fit.pen.x + Sprite.advance(demo[time.index].text, font: time.font)
                    gapToDate = best.date.fit.pen.x - end
                    note = String(format: "date %.1f px after it, fits %.2f", best.date.fit.pen.x - end, best.date.fit.score)
                        + (style.language.map { " in \($0)" } ?? "")
                    return true
                }
                let likely = times.filter { $0.fit.score > times[0].fit.score - 0.06 }.prefix(6)
                let own = [false, true].flatMap { commas in Texts.spaces.map { Texts.DateStyle(commas: commas, space: $0) } }
                let others = Texts.languages.flatMap { language in Texts.spaces.map { Texts.DateStyle(space: $0, language: language) } }
                if !read(own, likely, above: 0.75), !read(others, times.prefix(1), above: 0.9) { note = "something else after it" }
            }
            let written = demo[time.index]
            let columns = max(0, run.lowerBound - 1)...min(t.width - 1, last + 1)
            Log.info("status bar: iPad time is \(written.kind), \(time.font), fits \(String(format: "%.2f", time.fit.score)); \(note)")
            return Clock(item: Item(template: t.columns(columns), x: found.x + columns.lowerBound, y: found.y),
                         kind: written.kind, space: written.space, font: time.font,
                         pen: time.fit.pen.moved(-CGFloat(columns.lowerBound), 0), dateGap: gapToDate, dateStyle: style)
        }
        return nil
    }

    /// iOS's demo time with AM or PM, as Home button iPhones have it in 12-hour time.
    static func readMarker(_ t: Template, info: DeviceInfo, k: CGFloat) -> (font: Sprite.Font, space: String, pen: Pen)? {
        let demo = Texts.demoTimes(info: info).filter { $0.kind == .marker }
        guard let columns = t.run(from: 0, gap: t.width), let best = fits(demo.map(\.text), in: t, columns: columns, k: k).first,
              best.fit.score > 0.85, best.fit.worst > 0.7 else { return nil }
        return (best.font, demo[best.index].space, best.fit.pen)
    }

    /// Whether it says 9:41 and not something close: "0:41" in a game's timer fits "9:41" nearly as well as the real one
    /// does. So no other digit may fit better.
    private static func isDemo(_ text: String, _ found: TextFit, in t: Template, columns: ClosedRange<Int>, k: CGFloat) -> Bool {
        var others: [String] = []
        for i in text.indices {
            guard let digit = text[i].wholeNumberValue, let scalar = text[i].unicodeScalars.first else { continue }
            for other in 0...9 where other != digit {
                guard let new = Unicode.Scalar(scalar.value - UInt32(digit) + UInt32(other)) else { continue }
                others.append(text.replacingCharacters(in: i...i, with: String(Character(new))))
            }
        }
        guard let best = fits(others, in: t, columns: columns, k: k, font: found.font).first else { return true }
        return best.fit.score < found.fit.score
    }

    private typealias TextFit = (index: Int, font: Sprite.Font, fit: Fit)

    /// Which of `texts` fit a mask's columns, best first: in which font, and where it's written from. The width of the ink
    /// gives the size. `font`: the font is known already.
    private static func fits(_ texts: [String], in t: Template, columns: ClosedRange<Int>, k: CGFloat,
                                font known: Sprite.Font? = nil) -> [TextFit] {
        var all: [TextFit] = []
        let inked = CGFloat(columns.count)
        let rows = (0..<t.height).filter { y in columns.contains { t.alpha[y * t.width + $0] > 0.3 } }.count
        func attempt(_ i: Int, _ font: Sprite.Font) {
            let big = Sprite.BigText(texts[i], font: font)
            guard abs(big.inkWidth - inked) < 2 + inked * 0.08, abs(big.inkHeight - CGFloat(rows)) < 2.5 + big.inkHeight * 0.12 else { return }
            if let fit = t.fit(big, columns: columns) { all.append((i, font, fit)) }
        }
        func sorted() -> [TextFit] { all.sorted { $0.fit.score > $1.fit.score } }
        if let known { texts.indices.forEach { attempt($0, known) }; return sorted() }
        // iPadOS's text is 12 points, 14 since iPadOS 26, before Display Zoom: that shapes the letters and their spacing.
        for i in texts.indices { for points in [CGFloat(12), 14] { for weight in [NSFont.Weight.medium, .semibold] {
            let natural = Sprite.BigText(texts[i], font: Sprite.Font(size: points * k, weight: weight, points: points))
            attempt(i, Sprite.Font(size: points * k * inked / max(1, natural.inkWidth), weight: weight, points: points))
        } } }
        guard let first = sorted().first else { return [] }
        // Pixels at the ink's ends are only partly covered, so its width can be half a pixel off.
        for step in [-0.5, 0.5] as [CGFloat] {
            attempt(first.index, Sprite.Font(size: first.font.size * (1 + step / inked), weight: first.font.weight, points: first.font.points))
        }
        for weight in [NSFont.Weight.regular, .bold] {
            attempt(first.index, Sprite.Font(size: first.font.size, weight: weight, points: first.font.points))
        }
        return sorted()
    }

    // MARK: Battery and percentage

    private func paintBattery(_ frame: Frame, box: PixelRect, info: DeviceInfo, percent: Int, k: CGFloat, _ l: inout Learned) {
        // The tip counts as part of the battery, and "100%" as one item.
        let gap = max(3, Int((2.8 * k).rounded()))
        if l.battery == nil { turn(frame, k: k, &l) }
        // With the time in the picture, it's iOS's status bar. Without it, a photo or video that fills the screen could look
        // like a battery for a moment.
        let alone = l.clock?.item.showing != true
        if var battery = l.battery, let ink = showing(&battery, in: frame, alone: alone) ?? fading(&battery, in: frame) {
            l.battery = battery
            l.batteryMisses = 0
            if var label = l.percent, let ink = showing(&label.item, in: frame) ?? fading(&label.item, in: frame) {
                l.percent = label
                frame.erase(label.item.template, x: label.item.x, y: label.item.y)
                let text = Texts.percentage(percent, like: label.hundred)
                let pen = label.end.moved(CGFloat(label.item.x) - Sprite.advance(text, font: label.font), CGFloat(label.item.y))
                draw(text, label.font, white: ink > 0, at: pen, in: frame)
            } else {
                l.percent?.item.lose()
                learnPercent(frame, box: box, left: battery.x, gap: gap, info: info, k: k, &l)
            }
            frame.erase(battery.template, x: battery.x, y: battery.y)
            let s = batterySprite(battery.template, percent: percent,
                                  charging: info.charging || (info.fullyCharged && percent >= 99), white: ink > 0)
            frame.draw(s, x: battery.x, inkBottom: battery.y + s.inkBottom)
            return
        }
        l.battery?.lose()
        l.batteryMisses += 1
        l.batteryLooks += 1
        // Learned again only where iOS's bar is showing (the time is there): not from what a full-screen app has there.
        guard l.battery == nil || (l.batteryMisses > 90 && l.clock?.item.showing == true),
              let found = frame.find(in: Self.depth(box, l.batteryLooks, k: k), gap: gap, pick: .rightmost, faint: true) else { return }
        let h = CGFloat(found.rect.height), w = CGFloat(found.rect.width)
        // iOS's battery is full: a solid block, wider than tall.
        guard h > 5 * k, h < 20 * k, w / h > 1.6, w / h < 3.2, CGFloat(found.count) > w * h * 0.6 else { return }
        if l.batterySteady == nil { l.batterySteady = Steady(rect: found.rect, count: found.count); return }
        guard l.batterySteady!.see(found) else { return }
        l.batterySteady = nil
        guard let item = frame.battery(at: found) else { return }
        l.battery = Item(template: item.template, x: item.x, y: item.y)
        l.percent = nil
        l.percentReading = nil
        batterySprite = nil
    }

    /// The iPad was turned: iOS's battery and percentage are the same then, as far from the right edge. They can be found
    /// over a wallpaper that they couldn't be learned on.
    private func turn(_ frame: Frame, k: CGFloat, _ l: inout Learned) {
        func found(_ item: Item, _ other: Learned, alone: Bool = false) -> Item? {
            var best: (item: Item, score: Float)?
            for dy in -2...2 { for dx in -2...2 {
                let x = frame.width - other.width + item.x + dx, y = item.y + dy, m = frame.match(item.template, x: x, y: y)
                if m.score > best?.score ?? 0.85, m.worst > 0.5, m.contrast > 24,
                   !alone || m.score > 0.92 || frame.endsBeside(item.template, x: x, y: y, contrast: m.contrast) {
                    best = (Item(template: item.template, x: x, y: y), m.score)
                }
            } }
            return best?.item
        }
        for other in learned.values where other.width != frame.width && abs(other.scale - k) < k * 0.01 {
            guard let old = other.battery, let battery = found(old, other, alone: true) else { continue }
            l.battery = battery
            l.percent = other.percent.flatMap { p in found(p.item, other).map { Percent(item: $0, hundred: p.hundred, font: p.font, end: p.end) } }
            l.percentReading = nil
            batterySprite = nil
            return
        }
    }

    private func learnPercent(_ frame: Frame, box: PixelRect, left: Int, gap: Int, info: DeviceInfo, k: CGFloat, _ l: inout Learned) {
        var box = box
        box.x1 = left - 1
        if let reading = l.percentReading {
            guard let result = reading.result else { return }
            l.percentReading = nil
            if let percent = result { l.percent = percent } else { l.notPercent = (reading.rect, CACurrentMediaTime() + 3) }
            return
        }
        // As far down as the battery and a little more.
        if let battery = l.battery { box.y1 = min(box.y1, battery.y + battery.template.height + Int(3 * k)) }
        guard box.width > 4, let ink = frame.ink(in: box, gap: gap, faint: true), let last = ink.items.last, var found = frame.measure(last, in: box, ink) else { return }
        let hundreds = Texts.hundreds(info: info)
        if hundreds[0].contains("\u{A0}"), ink.items.count > 1, found.rect.width < found.rect.height * 2 {
            // Only the "%" of "100 %": take what's before it too.
            let before = ink.items[ink.items.count - 2]
            if last.0 - before.1 < Int(7 * k), let both = frame.measure((before.0, last.1), in: box, ink) { found = both }
        }
        guard found.rect.width > found.rect.height else { return }
        if let (rect, until) = l.notPercent, rect.isClose(to: found.rect, tolerance: 1), CACurrentMediaTime() < until { return }
        if l.percentSteady == nil { l.percentSteady = Steady(rect: found.rect, count: found.count); return }
        guard l.percentSteady!.see(found) else { return }
        l.percentSteady = nil
        let item = frame.item(found)
        l.percentReading = Reading(found.rect, on: reader) { Self.readPercent(item, hundreds, k: k) }
    }

    /// It's the percentage if "100%" fits; with the percentage off, the Wi-Fi symbol is here.
    private static func readPercent(_ item: (template: Template, x: Int, y: Int), _ hundreds: [String], k: CGFloat) -> Percent? {
        guard let columns = item.template.run(from: 0, gap: item.template.width),
              let best = fits(hundreds, in: item.template, columns: columns, k: k).first, best.fit.score > 0.8 else { return nil }
        Log.info("status bar: iPad percentage is \(best.font), fits \(String(format: "%.2f", best.fit.score))")
        return Percent(item: Item(template: item.template, x: item.x, y: item.y), hundred: hundreds[best.index], font: best.font,
                       end: best.fit.pen.moved(Sprite.advance(hundreds[best.index], font: best.font), 0))
    }

    // MARK: Helpers

    /// Which way the item is drawn in this frame (1: light, -1: dark), or nil when it isn't there. Once it has been
    /// seen, a weaker match will do, so it doesn't flicker while an app's picture moves behind it. But every part of it
    /// has to be there: "9:41 Tue Jan 9" isn't "9:41 AM Tue Jan 9". `alone`: unless it's all but
    /// exactly the item, nothing may touch it on the left or right.
    private func showing(_ item: inout Item, in frame: Frame, alone: Bool = false) -> Int? {
        let m = frame.match(item.template, x: item.x, y: item.y)
        guard m.score > (item.showing ? 0.55 : 0.75), m.worst > (item.showing ? 0.3 : 0.5), m.contrast > 24,
              !alone || m.score > 0.92 || frame.endsBeside(item.template, x: item.x, y: item.y, contrast: m.contrast) else { item.lose(); return nil }
        item.show()
        item.around = frame.around(item.template, x: item.x, y: item.y)
        return m.polarity
    }

    /// While a light app gives way to a dark one, iOS's item can't be made out for a few frames, but it's still there. So
    /// for a moment it's taken to be where it was: only while the picture around it changes (when that stays the same, the
    /// text itself is new: a setting was changed), and while something stands out there. And only when it had been there
    /// for a while: a full-screen photo can look like it for a frame.
    private func fading(_ item: inout Item, in frame: Frame) -> Int? {
        guard CACurrentMediaTime() - item.lost < 0.25, item.lost - item.shown > 0.25 else { return nil }
        let around = frame.around(item.template, x: item.x, y: item.y)
        guard zip(around, item.around).contains(where: { abs($0 - $1) > 12 }) else { return nil }
        let m = frame.match(item.template, x: item.x, y: item.y)
        guard m.contrast > 16 else { return nil }
        return m.polarity
    }

    /// The time isn't where it was: "◀ Safari" (one app opened another) comes before it and pushes it to the right.
    private func find(_ item: inout Item, in frame: Frame, box: PixelRect, k: CGFloat) -> Int? {
        let wide = PixelRect(x0: box.x0, y0: item.y, x1: min(frame.width / 2, box.x0 + Int(320 * k)), y1: item.y + item.template.height - 1)
        var best: (x: Int, score: Float, polarity: Int)?
        // Only after a gap: "09:41" isn't part of "上午9:41".
        let starts = frame.starts(in: wide, gap: Int(k * 4))
        guard starts.count < 12 else { return nil }   // a busy picture, not a status bar
        for start in starts { for x in (start - 2)...start {
            let m = frame.match(item.template, x: x, y: item.y)
            if m.score > best?.score ?? 0.85, m.worst > 0.5, m.contrast > 24 { best = (x, m.score, m.polarity) }
        } }
        guard let best else { return nil }
        item.x = best.x
        item.show()
        return best.polarity
    }

    /// Whether something follows closely after the item: the date, when it had none before.
    private func hasMore(after item: Item, in frame: Frame, k: CGFloat) -> Bool {
        let x = item.x + item.template.width + 1
        let box = PixelRect(x0: x, y0: item.y, x1: min(frame.width - 1, x + Int(16 * k)), y1: item.y + item.template.height - 1)
        return !frame.starts(in: box, gap: 1).isEmpty
    }

    /// Writes `text` from `pen`, to a quarter of a pixel. Returns where it ends.
    @discardableResult
    private func draw(_ text: String, _ font: Sprite.Font, white: Bool, at pen: Pen, in frame: Frame) -> CGFloat {
        let p = pen.split
        let key = "\(text) \(font.size) \(font.weight.rawValue) \(white) \(p.shiftX) \(p.shiftY)"
        var s: Sprite! = sprites[key]
        if s == nil {
            if sprites.count > 24 { sprites.removeAll() }
            s = Sprite.BigText(text, font: font).sprite(shiftX: p.shiftX, shiftY: p.shiftY, white: white)
            sprites[key] = s
        }
        frame.draw(s, x: p.x - s.inkX, inkBottom: p.y - 1)
        return pen.x + Sprite.advance(text, font: font)
    }

    private func batterySprite(_ t: Template, percent: Int, charging: Bool, white: Bool) -> Sprite {
        let key = "\(percent) \(charging) \(white) \(t.width)x\(t.height)"
        if key != batteryKey || batterySprite == nil {
            batteryKey = key
            batterySprite = Sprite.battery(from: t, percent: percent, charging: charging, white: white, numberInside: false)
        }
        return batterySprite!
    }
}

// MARK: - What the bar says

extension PadStatusBar {
    /// The status bar's time and date, in the iPad's own language and time zone.
    struct Texts {
        /// How iOS wrote its demo time: "9:41", "09:41", or with AM (or 上午) as well.
        enum Kind { case plain, leadingZero, marker }

        struct DateStyle: Equatable {
            /// With the punctuation iPadOS normally leaves out.
            var commas = false
            /// What iOS puts before "(", as in "1月9日 (火)".
            var space = ""
            /// Another language than the iPad's reported one.
            var language: String?
        }

        private var key = "", checked: CFTimeInterval = 0
        private var time = "", date = ""
        private let formatter = DateFormatter()

        /// The time and date to show now. `kind` and `space`: how iOS wrote its demo time.
        mutating func now(info: DeviceInfo, kind: Kind, space: String, date style: DateStyle?) -> (time: String, date: String?) {
            let choice = PadClock.chosen
            let key = "\(info.timeZone.identifier) \(info.locale.identifier) \(info.language ?? "") \(info.uses24HourClock) "
                + "\(info.clockOffset) \(kind) \(space) \(choice) \(style?.commas ?? false) \(style?.space ?? "") \(style?.language ?? "")"
            let clock = CACurrentMediaTime()
            if key != self.key || clock - checked > 0.5 {
                self.key = key
                checked = clock
                let at = Date().addingTimeInterval(info.clockOffset)
                time = Self.write(at, Self.timeFormat(Self.style(choice, kind: kind, info: info), info: info, space: space), info: info, formatter)
                date = style.map { Self.date(at, info: info, style: $0, formatter) } ?? ""
            }
            return (time, style != nil && !UserDefaults.standard.bool(forKey: PadClock.hidesDateKey) ? date : nil)
        }

        private static func write(_ at: Date, _ format: String, info: DeviceInfo, _ f: DateFormatter = DateFormatter()) -> String {
            f.locale = info.locale
            f.timeZone = info.timeZone
            f.formattingContext = .standalone   // "Mardi", not "mardi"
            f.dateFormat = format
            return f.string(from: at)
        }

        enum Style { case twentyFour, twelve, twelveWithMarker }

        static func style(_ choice: PadClock, kind: Kind, info: DeviceInfo) -> Style {
            switch choice {
            case .twentyFour: return .twentyFour
            case .twelve: return .twelve
            case .twelveWithMarker: return .twelveWithMarker
            case .automatic:
                switch kind {
                case .marker: return .twelveWithMarker
                case .leadingZero: return .twentyFour
                // Where 24-hour time has a leading zero, that would show. Elsewhere (Japanese, Spanish, Czech) "9:41" is 24-hour
                // time, or 12-hour time with AM and PM switched off, which few people do there. What iPadOS reports doesn't
                // settle it: 26.7.5 still says 12-hour after switching to 24.
                case .plain: return timeFormat(.twentyFour, info: info, space: "").contains("HH") ? .twelve : .twentyFour
                }
            }
        }

        /// `space` goes between the time and AM or PM; nil: iOS's narrow one, in the languages that have one there.
        static func timeFormat(_ style: Style, info: DeviceInfo, space: String?) -> String {
            let spaces = CharacterSet(charactersIn: " \u{202F}\u{00A0}\u{2009}")
            func format(_ template: String) -> String { DateFormatter.dateFormat(fromTemplate: template, options: 0, locale: info.locale) ?? template }
            switch style {
            case .twentyFour: return format("Hmm")
            case .twelve: return format("hmm").filter { !"abB".contains($0) }.trimmingCharacters(in: spaces)
            case .twelveWithMarker:
                let all = format("hmm")
                guard let first = all.firstIndex(where: "abB".contains), let last = all.lastIndex(where: "abB".contains) else { return all }
                let parts = [all[..<first], all[first...last], all[all.index(after: last)...]].map { $0.trimmingCharacters(in: spaces) }.filter { !$0.isEmpty }
                return parts.joined(separator: space ?? (parts.joined().count < all.count ? "\u{202F}" : ""))
            }
        }

        /// iPadOS's own order for the bar's date in each language (as in 17.2): a format template, and the punctuation it
        /// leaves out. "Tue Jan 9", "Dienstag 9. Jan.", "1月9日周二".
        private static let dates: [String: (String, String)] = [
            "ar": ("dMMMEEEE", "،"), "bg": ("EEEEEE, d MMM", ","), "ca": ("EEEEMMMd", ","), "cs": ("EEEMMMd", ","),
            "da": ("EEEdMMM", ","), "de": ("EEEEMMMd", ","), "el": ("dMMMEEE", ","), "en": ("EEEMMMd", ","),
            "en_AU": ("EEEMMMd", ","), "en_GB": ("dMMMEEE", ","), "en_IN": ("dMMMEEE", ","), "es": ("EEEEMMMMd", ","),
            "es_419": ("EEEMMMd", ","), "fi": ("E d.M.", ","), "fr": ("EEEEdMMMM", ","), "fr_CA": ("EEE d MMM", ","),
            "he": ("EEEMMMd", "\u{200F},"), "hi": ("dEEEMMM", ","), "hr": ("EEEMMMd", ","), "hu": ("MMM d., EEE", ","),
            "id": ("EEEdMMM", ","), "it": ("dMMMEEE", ","), "ja": ("EEEMMMd", "、"), "kk": ("EEEMMMd", ","),
            "ko": ("EEEEMMMd", ","), "ms": ("EEEMMMd", ","), "nl": ("EEEMMMd", ","), "no": ("EEEMMMd", ","),
            "pl": ("EEEMMMd", ","), "pt": ("EEEEdMMMM", ","), "pt_PT": ("EEEE, d 'de' MMMM", ""),
            "ro": ("EEEMMMd", ","), "ru": ("EEEEEE, d MMM", ","), "sk": ("EEEdMMM", ","), "sv": ("EEEdMMM", ","),
            "th": ("dMMMEEE", ","), "tr": ("EEEMMMd", ","), "uk": ("EEEddMMM", ","), "vi": ("EEEdMMM", ","),
            "zh_CN": ("EEEMMMd", " "), "zh_HK": ("EEEMMMd", "、"), "zh_TW": ("EEEMMMd", "、")
        ]

        /// "100%" as the iPad's region has it, and the ways others write it.
        static func hundreds(info: DeviceInfo) -> [String] {
            let f = NumberFormatter()
            f.numberStyle = .percent
            f.locale = info.locale
            var all: [String] = []
            let own = f.string(from: 1) ?? ""
            let bare = String(String.UnicodeScalarView(own.unicodeScalars.filter { !"\u{61C}\u{200E}\u{200F}".unicodeScalars.contains($0) }))
            for text in [own, bare, "100%", "100\u{A0}%", "%100"] where !text.isEmpty && !all.contains(text) { all.append(text) }
            return all
        }

        /// `percent` written the way `hundred` is, in the same digits: "63 %", "٦٣٪".
        static func percentage(_ percent: Int, like hundred: String) -> String {
            guard let first = hundred.firstIndex(where: { $0.wholeNumberValue != nil }),
                  let last = hundred.lastIndex(where: { $0.wholeNumberValue != nil }),
                  let one = hundred[first].unicodeScalars.first, hundred[first].wholeNumberValue == 1 else { return hundred }
            let digits = "\(percent)".compactMap { $0.wholeNumberValue }.compactMap { Unicode.Scalar(one.value - 1 + UInt32($0)) }
            return hundred.replacingCharacters(in: first...last, with: String(String.UnicodeScalarView(digits)))
        }

        static var languages: [String] { dates.keys.sorted() }

        static func date(_ at: Date, info: DeviceInfo, style: DateStyle, _ f: DateFormatter = DateFormatter()) -> String {
            var info = info
            if let language = style.language { info.language = language; info.locale = Locale(identifier: language) }
            return write(at, dateFormat(info: info, commas: style.commas).replacingOccurrences(of: "(", with: style.space + "("), info: info, f)
        }

        private static func dateFormat(info: DeviceInfo, commas: Bool) -> String {
            // "zh-Hant-HK", "en-GB", "es-MX": the most exact entry there is.
            let id = Locale(identifier: info.language ?? info.locale.identifier)
            let language = id.languageCode ?? "en", region = id.regionCode ?? info.locale.regionCode ?? ""
            var name = language
            switch language {
            case "zh": name = ["HK", "MO"].contains(region) ? "zh_HK" : id.scriptCode == "Hant" || region == "TW" ? "zh_TW" : "zh_CN"
            case "nb", "nn": name = "no"
            case "es" where region != "ES" && region != "": name = "es_419"
            default: if dates["\(language)_\(region)"] != nil { name = "\(language)_\(region)" }
            }
            let (template, left) = dates[name] ?? ("EEEMMMd", ",")
            let full = DateFormatter.dateFormat(fromTemplate: template, options: 0, locale: info.locale) ?? template
            return commas || left.isEmpty ? full : full.replacingOccurrences(of: left, with: "")
        }

        /// iOS's demo moment: Tuesday 9 January 2007, 9:41.
        private static func demo(_ info: DeviceInfo) -> Date {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = info.timeZone
            return calendar.date(from: DateComponents(year: 2007, month: 1, day: 9, hour: 9, minute: 41)) ?? Date()
        }

        /// The spaces iOS may put beside AM or PM, or before "(".
        static let spaces = ["\u{202F}", " ", "\u{2009}", "\u{200A}", ""]

        /// The ways iOS can write it.
        static func demoTimes(info: DeviceInfo) -> [(kind: Kind, space: String, text: String)] {
            let plain = write(demo(info), timeFormat(.twelve, info: info, space: " "), info: info)
            let hours24 = timeFormat(.twentyFour, info: info, space: "")
            let zero = write(demo(info), hours24.contains("HH") ? hours24 : hours24.replacingOccurrences(of: "H", with: "HH"), info: info)
            var all: [(kind: Kind, space: String, text: String)] = [(.plain, " ", plain), (.leadingZero, " ", zero)]
            for space in spaces {
                let text = write(demo(info), timeFormat(.twelveWithMarker, info: info, space: space), info: info)
                if !all.contains(where: { $0.text == text }) { all.append((.marker, space, text)) }
            }
            return all
        }

        static func demoDate(info: DeviceInfo, style: DateStyle) -> String { date(demo(info), info: info, style: style) }
    }
}

// MARK: - Comparing drawn text with the picture

extension PadStatusBar {
    /// Where text is written from: the left end of its baseline, in pixels from the top left corner.
    struct Pen {
        var x: CGFloat, y: CGFloat

        func moved(_ dx: CGFloat, _ dy: CGFloat) -> Pen { Pen(x: x + dx, y: y + dy) }

        /// Whole pixels, and the quarters left over.
        var split: (x: Int, y: Int, shiftX: Int, shiftY: Int) {
            let n = Sprite.BigText.scale
            let qx = Int((x * CGFloat(n)).rounded()), qy = Int((y * CGFloat(n)).rounded())
            let px = Int((Double(qx) / Double(n)).rounded(.down)), py = Int((Double(qy) / Double(n)).rounded(.down))
            return (px, py, qx - px * n, qy - py * n)
        }
    }

    /// How well text matches a part of a mask, and where it's written from there (in the mask's pixels).
    struct Fit {
        /// 0...1: over the whole text, and over the worse of its two halves.
        var score: Float, worst: Float
        var pen: Pen
    }
}

extension Sprite {
    /// How far a text reaches, in pixels: where the next one would start.
    static func advance(_ text: String, font: Font) -> CGFloat {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font.ctFont(times: 1)]))
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    /// Text drawn four times too large, to be scaled down at any quarter of a pixel: iPadOS's text doesn't start on
    /// whole pixels in the picture, which is scaled down too, and one pixel is a lot when a digit is 12 of them.
    struct BigText {
        static let scale = 4
        private static let pad = 3   // around it, in pixels

        let width: Int, height: Int   // in pixels
        /// The baseline's row, and the ink's edges from the pen, in pixels.
        let baseline: Int, inkLeft: CGFloat, inkWidth: CGFloat, inkHeight: CGFloat, inkBelow: CGFloat
        private let big: [Float]

        init(_ text: String, font: Font) {
            let n = Self.scale, f = font.ctFont(times: CGFloat(n))
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                .font: f, .foregroundColor: NSColor.white]))
            let ink = CTLineGetImageBounds(line, nil), s = CGFloat(n)
            inkLeft = ink.minX / s; inkWidth = ink.width / s; inkHeight = ink.height / s; inkBelow = -ink.minY / s
            let ascent = Int(ceil(max(CTFontGetAscent(f), ink.maxY) / s)), descent = Int(ceil(max(CTFontGetDescent(f), -ink.minY) / s))
            width = Int(ceil(ink.maxX / s)) + 2 * Self.pad
            height = ascent + descent + 2 * Self.pad
            baseline = Self.pad + ascent
            let y = baseline * n
            big = Sprite.render(width: width * n, height: height * n) { ctx in
                ctx.translateBy(x: CGFloat(Self.pad * n), y: CGFloat(y))
                ctx.scaleBy(x: 1, y: -1)   // CoreText draws y up
                ctx.textPosition = .zero
                CTLineDraw(line, ctx)
            }.alpha
        }

        /// How it covers each pixel, moved right and down by some quarters of a pixel.
        func alpha(shiftX: Int, shiftY: Int) -> [Float] {
            let n = Self.scale, w = width * n
            var out = [Float](repeating: 0, count: width * height)
            big.withUnsafeBufferPointer { big in out.withUnsafeMutableBufferPointer { out in
                for y in 0..<(height * n - shiftY) { for x in 0..<(w - shiftX) {
                    out[(y + shiftY) / n * width + (x + shiftX) / n] += big[y * w + x]
                } }
                let share = 1 / Float(n * n)
                for i in 0..<out.count { out[i] *= share }
            } }
            return out
        }

        /// The finished text. Its inkX is the pen's place in it, and its inkBottom the last row above the baseline.
        func sprite(shiftX: Int, shiftY: Int, white: Bool) -> Sprite {
            let c: Float = white ? 1 : 0
            return Sprite.make(width: width, height: height, alpha: alpha(shiftX: shiftX, shiftY: shiftY), color: { _ in (c, c, c) },
                               inkX: Self.pad, inkWidth: Int(ceil(inkWidth)), inkBottom: baseline - 1)
        }

        static var penX: Int { pad }
    }
}

extension Sprite {
    /// The system font at `size` pixels, shaped for its size in points on the iPad (San Francisco's small-text design).
    struct Font {
        var size: CGFloat, weight: NSFont.Weight, points: CGFloat
    }
}

extension Sprite.Font: CustomStringConvertible {
    func ctFont(times n: CGFloat) -> CTFont {
        let optical = CTFontDescriptorCreateWithAttributes([kCTFontOpticalSizeAttribute: points] as CFDictionary)
        return CTFontCreateCopyWithAttributes(NSFont.systemFont(ofSize: size * n, weight: weight) as CTFont, size * n, nil, optical)
    }

    var description: String { String(format: "%.1f px (%.0f pt) weight %.2f", size, points, weight.rawValue) }
}

extension Template {
    /// The columns with ink from column `x` on, up to the first gap wider than `gap`.
    func run(from x: Int, gap: Int) -> ClosedRange<Int>? {
        guard x < width else { return nil }
        var first: Int?, last = 0
        for c in x..<width where (0..<height).contains(where: { alpha[$0 * width + c] > 0.3 }) {
            if first == nil { first = c } else if c - last > gap + 1 { break }
            last = c
        }
        return first.map { $0...last }
    }

    func columns(_ r: ClosedRange<Int>) -> Template {
        Template(width: r.count, height: height, alpha: (0..<height).flatMap { y in alpha[(y * width + r.lowerBound)...(y * width + r.upperBound)] })
    }

    /// Lays `text` over the ink in these columns of the mask and compares, for each place it could be (to a quarter of a
    /// pixel). nil when nothing's there.
    func fit(_ text: Sprite.BigText, columns: ClosedRange<Int>) -> PadStatusBar.Fit? {
        guard let bottom = (0..<height).last(where: { y in columns.contains { alpha[y * width + $0] > 0.5 } }) else { return nil }
        let n = Sprite.BigText.scale, pad = Sprite.BigText.penX
        let from = max(0, columns.lowerBound - 2), to = min(width - 1, columns.upperBound + 2), middle = (from + to) / 2
        var shifted: [Int: [Float]] = [:]
        func attempt(_ qx: Int, _ qy: Int) -> PadStatusBar.Fit {
            let pen = PadStatusBar.Pen(x: CGFloat(qx) / CGFloat(n), y: CGFloat(qy) / CGFloat(n)), p = pen.split
            let key = p.shiftY * n + p.shiftX
            let mine = shifted[key] ?? text.alpha(shiftX: p.shiftX, shiftY: p.shiftY)
            shifted[key] = mine
            let ox = p.x - pad, oy = p.y - text.baseline
            // In two halves, so that a text that's right only at its start doesn't pass.
            var dot: (Float, Float) = (0, 0), a2 = dot, b2 = dot
            alpha.withUnsafeBufferPointer { theirs in mine.withUnsafeBufferPointer { mine in
                for y in 0..<height { for x in from...to {
                    let sx = x - ox, sy = y - oy
                    let b = sx >= 0 && sy >= 0 && sx < text.width && sy < text.height ? mine[sy * text.width + sx] : 0
                    let a = theirs[y * width + x]
                    if x <= middle { dot.0 += a * b; a2.0 += a * a; b2.0 += b * b } else { dot.1 += a * b; a2.1 += a * a; b2.1 += b * b }
                } }
            } }
            func cosine(_ d: Float, _ a: Float, _ b: Float) -> Float { a > 0 && b > 0 ? d / (a * b).squareRoot() : 0 }
            return PadStatusBar.Fit(score: cosine(dot.0 + dot.1, a2.0 + a2.1, b2.0 + b2.1),
                                    worst: min(cosine(dot.0, a2.0, b2.0), cosine(dot.1, a2.1, b2.1)), pen: pen)
        }
        // First to half a pixel around where the ink is, then to a quarter.
        let x0 = Int(((CGFloat(columns.lowerBound) - text.inkLeft) * CGFloat(n)).rounded())
        let y0 = Int(((CGFloat(bottom + 1) - text.inkBelow) * CGFloat(n)).rounded())
        var best = attempt(x0, y0), at = (x0, y0)
        for dy in stride(from: -6, through: 6, by: 2) { for dx in stride(from: -4, through: 4, by: 2) where (dx, dy) != (0, 0) {
            let f = attempt(x0 + dx, y0 + dy)
            if f.score > best.score { best = f; at = (x0 + dx, y0 + dy) }
        } }
        let middleAt = at
        for dy in -1...1 { for dx in -1...1 where (dx, dy) != (0, 0) {
            let f = attempt(middleAt.0 + dx, middleAt.1 + dy)
            if f.score > best.score { best = f }
        } }
        return best
    }
}

extension Frame {
    /// The first few things in `box` as one: the time, and the date and an app's name if they're there. nil when one is cut
    /// off at the top or bottom: then the bar isn't this tall, or it isn't a bar.
    func leading(in box: PixelRect, gap: Int, beside: Bool) -> Found? {
        guard let ink = ink(in: box, gap: gap, beside: beside, faint: true) else { return nil }
        var all: Found?
        for item in ink.items.prefix(4) {
            if item.0 == 0 || item.1 == box.width - 1 { break }
            guard let f = measure(item, in: box, ink) else { return nil }
            all = all.map { Found(rect: PixelRect(x0: $0.rect.x0, y0: min($0.rect.y0, f.rect.y0), x1: f.rect.x1, y1: max($0.rect.y1, f.rect.y1)),
                                  count: $0.count + f.count, polarity: f.polarity) } ?? f
        }
        return all
    }

    /// The first column of everything in `box`.
    func starts(in box: PixelRect, gap: Int) -> [Int] { ink(in: box, gap: gap)?.items.map { box.x0 + $0.0 } ?? [] }

    /// The item's mask, and where its top left corner is.
    func item(_ f: Found) -> (template: Template, x: Int, y: Int) {
        (template(of: f.rect, polarity: f.polarity), max(0, f.rect.x0 - 1), max(3, f.rect.y0 - 1))
    }

    /// iOS's full battery, from the solid block found where it should be. An iPad's is a 20 x 8 point block in an outline
    /// with a tip, both so faint that they may not have been found. nil when it's something else: a button, a badge.
    func battery(at f: Found) -> (template: Template, x: Int, y: Int)? {
        let first = item(f), t = first.template
        var core = PixelRect(x0: t.width, y0: t.height, x1: -1, y1: -1)
        for y in 0..<t.height { for x in 0..<t.width where t.alpha[y * t.width + x] > 0.85 {
            core = PixelRect(x0: min(core.x0, x), y0: min(core.y0, y), x1: max(core.x1, x), y1: max(core.y1, y))
        } }
        guard core.height > 4, core.width > core.height * 2, core.width < core.height * 3 else { return nil }
        let point = CGFloat(core.width) / 20
        func away(_ points: CGFloat) -> Int { Int((points * point).rounded(.up)) }
        let x0 = first.x + core.x0, y0 = first.y + core.y0
        let rect = PixelRect(x0: x0 - away(2), y0: y0 - away(2), x1: x0 + core.width - 1 + away(4.5), y1: y0 + core.height - 1 + away(2))
        guard rect.x0 > 0, rect.y0 >= 3, rect.x1 < width - 1, rect.y1 < height - 4 else { return nil }
        let all = item(Found(rect: rect, count: f.count, polarity: f.polarity)), b = all.template
        // Where the block is in it.
        let cx = CGFloat(x0 - all.x), cy = CGFloat(y0 - all.y), cw = CGFloat(core.width), ch = CGFloat(core.height)
        func mean(_ x: ClosedRange<CGFloat>, _ y: ClosedRange<CGFloat>) -> Float {
            var sum: Float = 0, n: Float = 0
            for r in max(0, Int(y.lowerBound.rounded()))...min(b.height - 1, Int(y.upperBound.rounded())) {
                for c in max(0, Int(x.lowerBound.rounded()))...min(b.width - 1, Int(x.upperBound.rounded())) { sum += b.alpha[r * b.width + c]; n += 1 }
            }
            return n > 0 ? sum / n : 0
        }
        var solid = 0
        for r in (core.y0 + 1)..<core.y1 { for c in (core.x0 + 1)..<core.x1 where t.alpha[r * t.width + c] > 0.8 { solid += 1 } }
        let whole = CGFloat(solid) > CGFloat((core.width - 2) * (core.height - 2)) * 0.95
        let middleX = (cx + cw * 0.3)...(cx + cw * 0.7), middleY = (cy + ch * 0.35)...(cy + ch * 0.65)
        // The outline and, beyond it, the tip: wherever they are strongest, because how far out they are depends on the iPadOS
        // version and on how the picture is scaled. The first pixel out is the block's own soft edge.
        func strongest(_ out: ClosedRange<Int>, _ at: (CGFloat) -> Float) -> Float { out.map { at(CGFloat($0)) }.max() ?? 0 }
        let near = 2...(away(2) + 1), far = (away(2) + 2)...(away(4.5) + 1)
        let sides = [strongest(near) { mean((cx - $0)...(cx - $0), middleY) }, strongest(near) { mean(middleX, max(0, cy - $0)...max(0, cy - $0)) },
                     strongest(near) { mean(middleX, (cy + ch - 1 + $0)...(cy + ch - 1 + $0)) }]
        let tip = strongest(far) { mean((cx + cw - 1 + $0)...(cx + cw - 1 + $0), middleY) }
        let ok = whole && (sides.allSatisfy { (0.12...0.75).contains($0) } || (0.12...0.75).contains(tip) && sides.allSatisfy { $0 < 0.75 })
        Log.info("status bar: \(ok ? "iPad battery" : "not a battery"): \(core.width)x\(core.height), solid \(whole), outline "
                 + sides.map { String(format: "%.2f", $0) }.joined(separator: " ") + String(format: ", tip %.2f", tip))
        return ok ? all : nil
    }

    /// The background behind column `x` of an item `h` rows tall at `y`: from just above it to just below.
    @inline(__always) private func ends(_ base: UnsafeMutablePointer<UInt8>, _ stride: Int, _ x: Int, _ y: Int, _ h: Int) -> (Float, Float) {
        func median3(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> Float { Float(max(min(a, b), min(max(a, b), c))) }
        return (median3(base[(y - 1) * stride + x], base[(y - 2) * stride + x], base[(y - 3) * stride + x]),
                median3(base[(y + h) * stride + x], base[(y + h + 1) * stride + x], base[(y + h + 2) * stride + x]))
    }

    /// How light the picture is just above and just below an item, in four parts of its width.
    func around(_ t: Template, x: Int, y: Int) -> [Float] {
        guard x >= 0, y >= 3, x + t.width <= width, y + t.height + 3 <= height else { return [] }
        var sums = [Float](repeating: 0, count: 8), n = sums
        for c in 0..<t.width {
            let (above, below) = ends(yBase, yStride, x + c, y, t.height), part = c * 4 / t.width
            sums[part] += above; sums[part + 4] += below; n[part] += 1; n[part + 4] += 1
        }
        return zip(sums, n).map { $1 > 0 ? $0 / $1 : 0 }
    }

    /// Whether the item with mask `t` is at `x`, `y`: how closely the picture there follows the mask (0...1), overall and
    /// in the worst quarter of its width, whether it is lighter (1) or darker (-1) than what's behind it, and by how much.
    func match(_ t: Template, x: Int, y: Int) -> (score: Float, worst: Float, polarity: Int, contrast: Float) {
        guard x >= 0, y >= 3, x + t.width <= width, y + t.height + 3 <= height else { return (0, 0, 1, 0) }
        var parts = [(dot: Float, mask: Float, picture: Float)](repeating: (0, 0, 0), count: 4)
        for c in 0..<t.width {
            let (above, below) = ends(yBase, yStride, x + c, y, t.height)
            var dot: Float = 0, mask: Float = 0, picture: Float = 0
            for r in 0..<t.height {
                let a = t.alpha[r * t.width + c]
                let d = Float(yBase[(y + r) * yStride + x + c]) - (above + (below - above) * Float(r + 1) / Float(t.height + 1))
                dot += a * d; mask += a * a; picture += d * d
            }
            let part = c * 4 / t.width
            parts[part].dot += dot; parts[part].mask += mask; parts[part].picture += picture
        }
        var all: (dot: Float, mask: Float, picture: Float) = (0, 0, 0)
        for part in parts { all.dot += part.dot; all.mask += part.mask; all.picture += part.picture }
        guard all.mask > 0, all.picture > 0 else { return (0, 0, 1, 0) }
        let sign: Float = all.dot >= 0 ? 1 : -1
        let worst = parts.filter { $0.mask > all.mask / 20 }
            .map { $0.picture > 0 ? sign * $0.dot / ($0.mask * $0.picture).squareRoot() : 0 }.min() ?? 0
        return (abs(all.dot) / (all.mask * all.picture).squareRoot(), worst, Int(sign), abs(all.dot) / all.mask)
    }

    /// Whether the battery with mask `t` stops at its left and right side. `match` only looks up and down, and there a band
    /// that runs across an app's picture is much like a battery: but it goes on beside it.
    func endsBeside(_ t: Template, x: Int, y: Int, contrast: Float) -> Bool {
        guard x >= 3, y >= 3, y + t.height + 3 <= height else { return false }
        for side in [x - 3, x + t.width] where side + 3 <= width {
            var sum: Float = 0, n: Float = 0
            for c in side..<(side + 3) {
                let (above, below) = ends(yBase, yStride, c, y, t.height)
                for r in (t.height / 4)..<(t.height * 3 / 4) {
                    sum += Float(yBase[(y + r) * yStride + c]) - (above + (below - above) * Float(r + 1) / Float(t.height + 1)); n += 1
                }
            }
            if n == 0 || abs(sum / n) >= contrast / 2 { return false }
        }
        return true
    }

    /// Removes the item with mask `t`: every pixel it touches, soft edges included, is filled in from the background
    /// above and below. The pixels between the strokes stay as they are.
    func erase(_ t: Template, x: Int, y: Int) {
        // A scaled and compressed picture has a faint ring around the strokes: take two more pixels all round, also just
        // outside the mask. The background is read past those.
        let ring = 2, w = t.width + 2 * ring, h = t.height + 2 * ring, x0 = x - ring, y0 = y - ring
        guard x0 >= 0, x0 + w <= width, y0 >= 3, y0 + h + 3 <= height else { return }
        var touched = [Bool](repeating: false, count: w * h)
        for r in 0..<t.height { for c in 0..<t.width where t.alpha[r * t.width + c] > 0.04 {
            for rr in r...(r + 2 * ring) { for cc in c...(c + 2 * ring) { touched[rr * w + cc] = true } }
        } }
        for c in 0..<w {
            let (above, below) = ends(yBase, yStride, x0 + c, y0, h)
            for r in 0..<h where touched[r * w + c] {
                yBase[(y0 + r) * yStride + x0 + c] = UInt8((above + (below - above) * Float(r + 1) / Float(h + 1)).rounded())
            }
        }
        let cy0 = y0 / 2, cy1 = (y0 + h - 1) / 2
        for cx in (x0 / 2)...((x0 + w - 1) / 2) { for channel in 0..<2 {
            let i = cx * 2 + channel
            let above = Float(cBase[(cy0 - 1) * cStride + i]), below = Float(cBase[(cy1 + 1) * cStride + i])
            for cy in cy0...cy1 {
                let covered = (0..<4).contains { n in
                    let c = cx * 2 + n % 2 - x0, r = cy * 2 + n / 2 - y0
                    return c >= 0 && r >= 0 && c < w && r < h && touched[r * w + c]
                }
                if covered { cBase[cy * cStride + i] = UInt8((above + (below - above) * Float(cy - cy0 + 1) / Float(cy1 - cy0 + 2)).rounded()) }
            }
        } }
    }
}
