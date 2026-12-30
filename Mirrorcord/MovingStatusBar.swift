import CoreGraphics
import QuartzCore

/// When an app opens or closes, iOS shows it as a card that grows to fill the screen or shrinks away, with the status bar
/// on it: for about half a second iOS's demo time and battery are smaller than usual and somewhere else. This finds them
/// there, by their learned shapes. Only while that can be happening: it looks through a good part of the picture.
struct MovingStatusBar {
    /// Where the card is: its top left corner, in pixels, and its size, 1 being the whole screen.
    struct Place {
        var scale: Int   // in hundredths
        var x: CGFloat, y: CGFloat

        func point(_ x: Int, _ y: Int) -> (x: Int, y: Int) {
            let s = CGFloat(scale) / 100
            return (Int((self.x + CGFloat(x) * s).rounded()), Int((self.y + CGFloat(y) * s).rounded()))
        }
    }

    /// One of iOS's items where it normally is: its mask, and where the mask's top left corner goes.
    struct Item {
        let template: Template
        let x: Int, y: Int
        private var smaller: [Int: Template] = [:]
        private var fine: [Int: Coarse] = [:]

        init(_ template: Template, x: Int, y: Int) { self.template = template; self.x = x; self.y = y }

        mutating func at(_ scale: Int) -> Template {
            if scale == 100 { return template }
            if let made = smaller[scale] { return made }
            let made = template.scaled(CGFloat(scale) / 100)
            smaller[scale] = made
            return made
        }

        /// Every other pixel of that mask.
        fileprivate mutating func half(_ scale: Int) -> Coarse {
            if let made = fine[scale] { return made }
            let made = Coarse(at(scale), cell: 2, whole: false)
            fine[scale] = made
            return made
        }
    }

    struct Spot {
        var x: Int, y: Int
        var scale: Int
        var polarity: Int
    }

    struct Found {
        var place: Place
        /// Where the masks' corners are now, and which way they're drawn. nil: that one can't be made out.
        var time: Spot?
        var battery: Spot?
    }

    var time: Item, battery: Item
    private var last: (place: Place, at: CFTimeInterval)?
    /// How far it moved from the one before that, which is about how far it will move next.
    private var step: (scale: Int, x: CGFloat, y: CGFloat) = (0, 0, 0)
    /// Where it was first found, or when it last had moved, and when that was.
    private var rest: (place: Place, at: CFTimeInterval, moved: Bool)?
    /// The time's mask for the first, rough look, for each size.
    private var rough: [(scale: Int, mask: Coarse)] = []
    /// That look goes by cells of this many pixels: about two points, which is a digit's stroke.
    private let cell: Int

    private static let smallest = 72

    init(time: Item, battery: Item, pixelsPerPoint k: CGFloat) {
        self.time = time; self.battery = battery
        cell = max(4, Int((2 * k).rounded(.down)))
        rough = stride(from: 100, through: Self.smallest, by: -4).map { ($0, Coarse(self.time.at($0), cell: cell, whole: true)) }
    }

    /// Whether it was found just now, so it's worth following.
    var isFollowing: Bool { last.map { CACurrentMediaTime() - $0.at < 0.15 } ?? false }
    /// It moves, or did until a moment ago: that's a card. A picture of a phone, which nearly always says 9:41 too, stays put.
    var isMoving: Bool { isFollowing && rest.map { $0.moved && CACurrentMediaTime() - $0.at < 1 } ?? false }
    /// Found so recently that it can't be told yet.
    var isNew: Bool { isFollowing && rest.map { !$0.moved && CACurrentMediaTime() - $0.at < 0.12 } ?? false }

    /// One of the two is where it belongs already (and drawn over), so the other one is all but there too.
    enum Settling { case time, battery }

    mutating func find(in frame: Frame, settling: Settling? = nil) -> Found? {
        switch settling {
        case .battery:
            let place = Place(scale: 99, x: 0, y: 0)
            return power(at: place, in: frame).map { Found(place: place, time: nil, battery: $0) }
        case .time:
            // Unless it was moving, it's as likely that the app shows another time there.
            guard let f = refine(Place(scale: 100, x: 0, y: 0), reach: 6, in: frame), isMoving || f.score > 0.93 else { return nil }
            return follow(Found(place: f.place, time: spot(f.place, in: frame), battery: nil))
        case nil:
            if isFollowing, let near = last?.place {
                let next = Place(scale: min(100, max(Self.smallest, near.scale + step.scale)), x: near.x + step.x, y: near.y + step.y)
                for start in [next, near] {
                    if let f = refine(start, reach: 8, in: frame), let found = whole(f, in: frame) { return follow(found) }
                }
            }
            var best: (found: Found, score: Float)?
            for start in look(in: frame) {
                if let f = refine(start, reach: cell, in: frame), f.score > best?.score ?? 0, let found = whole(f, in: frame) { best = (found, f.score) }
            }
            return best.map { follow($0.found) }
        }
    }

    /// With the battery: that's on the same card, so it has to be where the time's place says, or it's some other "9:41".
    private mutating func whole(_ f: (place: Place, score: Float), in frame: Frame) -> Found? {
        let battery = power(at: f.place, in: frame)
        guard battery != nil || f.score > 0.93 else { return nil }
        return Found(place: f.place, time: spot(f.place, in: frame), battery: battery)
    }

    private mutating func spot(_ place: Place, in frame: Frame) -> Spot {
        let at = place.point(time.x, time.y)
        return Spot(x: at.x, y: at.y, scale: place.scale, polarity: frame.match(time.at(place.scale), x: at.x, y: at.y).polarity)
    }

    private mutating func follow(_ found: Found) -> Found {
        let now = CACurrentMediaTime()
        if isFollowing, let before = last?.place, let from = rest?.place {
            step = (found.place.scale - before.scale, found.place.x - before.x, found.place.y - before.y)
            if abs(found.place.scale - from.scale) > 1 || abs(found.place.x - from.x) > 2 || abs(found.place.y - from.y) > 2 {
                rest = (found.place, now, true)
            }
        } else {
            step = (0, 0, 0)
            rest = (found.place, now, false)
        }
        last = (found.place, now)
        return found
    }

    /// Where the battery is when the card is about there. It's far from the time, so half a hundredth in the size makes a few
    /// pixels.
    private mutating func power(at place: Place, in frame: Frame) -> Spot? {
        var near: (spot: Spot, score: Float)?
        for scale in place.scale - 1...min(101, place.scale + 1) {
            let half = battery.half(scale), expected = place.point(battery.x, battery.y)
            for dy in -4...4 { for dx in -14...14 {
                let score = half.match(frame, x: expected.x + dx, y: expected.y + dy)
                if score > near?.score ?? 0 { near = (Spot(x: expected.x + dx, y: expected.y + dy, scale: scale, polarity: 0), score) }
            } }
        }
        guard let near = near?.spot else { return nil }
        let mask = battery.at(near.scale)
        var best: (spot: Spot, score: Float)?
        for dy in -1...1 { for dx in -1...1 {
            let m = frame.match(mask, x: near.x + dx, y: near.y + dy)
            if m.score > best?.score ?? 0.8, m.worst > 0.5, m.contrast > 24 {
                best = (Spot(x: near.x + dx, y: near.y + dy, scale: near.scale, polarity: m.polarity), m.score)
            }
        } }
        return best?.spot
    }

    /// The place near `start` where the time fits best, if it fits.
    private mutating func refine(_ start: Place, reach: Int, in frame: Frame) -> (place: Place, score: Float)? {
        var best = start, top: Float = 0
        func corner(_ p: Place) -> (x: Int, y: Int) { p.point(time.x, time.y) }
        /// The card's corner, for the time at this place in this size.
        func place(_ scale: Int, _ x: Int, _ y: Int) -> Place {
            let s = CGFloat(scale) / 100
            return Place(scale: scale, x: CGFloat(x) - CGFloat(time.x) * s, y: CGFloat(y) - CGFloat(time.y) * s)
        }
        for (quick, step, reach, sizes) in [(true, 2, reach, 2), (false, 1, 1, 1)] {
            let from = best, at = corner(from)
            top = 0
            for scale in max(Self.smallest - 2, from.scale - sizes)...min(101, from.scale + sizes) {
                let mask = time.at(scale), half = time.half(scale)
                // Its middle stays where it is when it's tried in another size.
                let cx = at.x + (Int(CGFloat(time.template.width) * CGFloat(from.scale) / 100) - mask.width) / 2
                let cy = at.y + (Int(CGFloat(time.template.height) * CGFloat(from.scale) / 100) - mask.height) / 2
                for dy in stride(from: -reach, through: reach, by: step) { for dx in stride(from: -reach, through: reach, by: step) {
                    let score = quick ? half.match(frame, x: cx + dx, y: cy + dy) : frame.match(mask, x: cx + dx, y: cy + dy).score
                    if score > top { top = score; best = place(scale, cx + dx, cy + dy) }
                } }
            }
            guard top > 0.5 else { return nil }
        }
        let at = corner(best), m = frame.match(time.at(best.scale), x: at.x, y: at.y)
        return m.score > 0.8 && m.worst > 0.68 && m.contrast > 24 ? (best, m.score) : nil
    }

    // MARK: The first look

    /// A mask in cells of a few pixels, less its average.
    fileprivate struct Coarse {
        let width: Int, height: Int, cell: Int
        let values: [Float]
        let size: Float

        /// `whole`: each cell is the average of its pixels, not just its first one.
        init(_ t: Template, cell n: Int, whole: Bool) {
            cell = n; width = t.width / n; height = t.height / n
            var v = [Float](repeating: 0, count: width * height)
            for y in 0..<height { for x in 0..<width {
                var sum: Float = 0
                for dy in 0..<(whole ? n : 1) { for dx in 0..<(whole ? n : 1) { sum += t.alpha[(y * n + dy) * t.width + x * n + dx] } }
                v[y * width + x] = sum
            } }
            let average = v.reduce(0, +) / Float(max(1, v.count))
            values = v.map { $0 - average }
            size = values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        }

        /// How much the picture at `x`, `y` is like it (0...1), whatever is behind it. Quicker than Frame.match, and less exact.
        func match(_ frame: Frame, x: Int, y: Int) -> Float {
            guard x >= 0, y >= 0, x + width * cell <= frame.width, y + height * cell <= frame.height, size > 0 else { return 0 }
            var dot: Float = 0, sum = 0, squares = 0
            values.withUnsafeBufferPointer { values in
                for r in 0..<height {
                    let row = frame.yBase + (y + r * cell) * frame.yStride + x, mine = values.baseAddress! + r * width
                    for c in 0..<width { let v = Int(row[c * cell]); dot += Float(v) * mine[c]; sum += v; squares += v * v }
                }
            }
            let n = Float(width * height), spread = Float(squares) - Float(sum) * Float(sum) / n
            return spread > 60 * n ? abs(dot) / (size * spread.squareRoot()) : 0
        }
    }

    /// Where the time could be, the likeliest first.
    private func look(in frame: Frame) -> [Place] {
        let n = cell, half = n / 2, away = 1 - CGFloat(Self.smallest) / 100
        let w = frame.width / n, h = min(frame.height / n, Int(CGFloat(frame.height) * away) / n + (time.y + time.template.height) / n + 2)
        guard w > 8, h > 8 else { return [] }
        // The top of the picture in cells, and sums over it: of the values and of their squares.
        var cells = [Float](repeating: 0, count: w * h)
        var sums = [Float](repeating: 0, count: (w + 1) * (h + 1)), squares = [Double](repeating: 0, count: (w + 1) * (h + 1))
        for y in 0..<h {
            let a = frame.yBase + (y * n) * frame.yStride, b = frame.yBase + (y * n + half) * frame.yStride
            var row: Float = 0, rowSquares: Double = 0
            for x in 0..<w {
                let i = x * n
                let v = Float(Int(a[i]) + Int(a[i + half]) + Int(b[i]) + Int(b[i + half])) / 4 - 128
                cells[y * w + x] = v
                row += v; rowSquares += Double(v * v)
                sums[(y + 1) * (w + 1) + x + 1] = sums[y * (w + 1) + x + 1] + row
                squares[(y + 1) * (w + 1) + x + 1] = squares[y * (w + 1) + x + 1] + rowSquares
            }
        }
        var found: [(place: Place, score: Float)] = []
        for (scale, mask) in rough {
            let s = CGFloat(scale) / 100, free = 1 - s, left = CGFloat(time.x) * s, top = CGFloat(time.y) * s
            // The card stays on the screen.
            let x0 = max(0, Int(left) / n - 1), x1 = min(w - mask.width, Int(left + CGFloat(frame.width) * free) / n + 1)
            let y0 = max(0, Int(top) / n - 1), y1 = min(h - mask.height, Int(top + CGFloat(frame.height) * free) / n + 1)
            guard x1 >= x0, y1 >= y0, mask.size > 0 else { continue }
            var best: (x: Int, y: Int, score: Float) = (0, 0, 0.55)
            let count = Float(mask.width * mask.height)
            cells.withUnsafeBufferPointer { cells in mask.values.withUnsafeBufferPointer { values in
                sums.withUnsafeBufferPointer { sums in squares.withUnsafeBufferPointer { squares in
                    for y in y0...y1 { for x in x0...x1 {
                        let a = y * (w + 1) + x, b = a + mask.height * (w + 1), e = mask.width
                        let total = sums[b + e] - sums[a + e] - sums[b] + sums[a]
                        let spread = Float(squares[b + e] - squares[a + e] - squares[b] + squares[a]) - total * total / count
                        guard spread > 60 * count else { continue }   // nothing stands out here
                        var dot = SIMD8<Float>.zero, rest: Float = 0
                        for r in 0..<mask.height {
                            let theirs = UnsafeRawPointer(cells.baseAddress! + (y + r) * w + x), mine = UnsafeRawPointer(values.baseAddress! + r * mask.width)
                            var c = 0
                            while c + 8 <= mask.width {
                                dot += theirs.loadUnaligned(fromByteOffset: c * 4, as: SIMD8<Float>.self) * mine.loadUnaligned(fromByteOffset: c * 4, as: SIMD8<Float>.self)
                                c += 8
                            }
                            while c < mask.width { rest += cells[(y + r) * w + x + c] * values[r * mask.width + c]; c += 1 }
                        }
                        let score = abs(dot.sum() + rest) / (mask.size * spread.squareRoot())
                        if score > best.score { best = (x, y, score) }
                    } }
                } }
            } }
            if best.score > 0.55 {
                found.append((Place(scale: scale, x: CGFloat(best.x * n) - left, y: CGFloat(best.y * n) - top), best.score))
            }
        }
        return found.sorted { $0.score > $1.score }.prefix(3).map(\.place)
    }
}

extension Template {
    /// The same mask, smaller or a little larger.
    func scaled(_ s: CGFloat) -> Template {
        let w = max(1, Int((CGFloat(width) * s).rounded())), h = max(1, Int((CGFloat(height) * s).rounded()))
        return Template(width: w, height: h, alpha: Sprite.resample(alpha, width, height, to: w, h, by: s))
    }
}

extension Sprite {
    func scaled(_ s: CGFloat) -> Sprite {
        let w = max(1, Int((CGFloat(width) * s).rounded())), h = max(1, Int((CGFloat(height) * s).rounded()))
        let a = Self.resample(alpha, width, height, to: w, h, by: s)
        // Colours count as much as they cover.
        func colour(_ c: [Float]) -> [Float] {
            zip(Self.resample(zip(c, alpha).map { $0 * $1 }, width, height, to: w, h, by: s), a).map { $1 > 0 ? $0 / $1 : 0 }
        }
        func at(_ v: Int) -> Int { Int((CGFloat(v) * s).rounded()) }
        return Sprite(width: w, height: h, alpha: a, y: colour(y), cb: colour(cb), cr: colour(cr),
                      inkX: at(inkX), inkWidth: at(inkWidth), inkBottom: at(inkBottom))
    }

    /// Each new pixel is the average of what it covers of the old ones.
    static func resample(_ v: [Float], _ width: Int, _ height: Int, to w: Int, _ h: Int, by s: CGFloat) -> [Float] {
        func parts(_ i: Int, _ count: Int) -> [(Int, Float)] {
            let reach = max(1, 1 / s), middle = (CGFloat(i) + 0.5) / s, from = middle - reach / 2, to = middle + reach / 2
            var all: [(Int, Float)] = []
            for j in Int(from.rounded(.down))...Int(to.rounded(.down)) where j >= 0 && j < count {
                let part = min(to, CGFloat(j + 1)) - max(from, CGFloat(j))
                if part > 0 { all.append((j, Float(part / reach))) }
            }
            return all
        }
        let columns = (0..<w).map { parts($0, width) }
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for (r, a) in parts(y, height) { for x in 0..<w { for (c, b) in columns[x] { out[y * w + x] += v[r * width + c] * a * b } } } }
        return out
    }
}
