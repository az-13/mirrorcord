import CoreMedia
import CoreVideo
import Foundation

/// While its screen is shared over Wi-Fi, a Home-button iPhone fills its whole status bar with a blue-purple bar
/// (white text and icons on top), the way a screen recording turns it red. It's drawn into the picture itself.
/// This takes the bar away, frame by frame, before the frame is shown: its background is replaced by the picture just
/// below it, and the text and icons stay, in white or black to suit what's now behind them, like an ordinary status
/// bar.
///
/// It only acts when the top of the picture really is that bar: an even band across the whole width, exactly a status
/// bar tall, bluer than what's under it. (The bar is see-through and fades in, so its own colour varies.) iPhones with
/// a notch or Dynamic Island show sharing as a small pill instead, and are left alone, as are other bars (a call's
/// green, a recording's red).
final class SharingBarRemover {
    private let lock = NSLock()
    private var sharedEnabled = true
    private var reported = false
    private var sharedLastBarChromaRows: Int?

    /// One of the top rows: its typical brightness and colour, and how much of it is that colour.
    private struct Band { var y: Int; var cb: Int; var cr: Int; var even: Double }

    private var lastBarChromaRows: Int? { lock.lock(); defer { lock.unlock() }; return sharedLastBarChromaRows }
    private func remember(_ rows: Int) { lock.lock(); sharedLastBarChromaRows = rows; lock.unlock() }
    private func forget() { lock.lock(); sharedLastBarChromaRows = nil; lock.unlock() }

    var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return sharedEnabled }
        set { lock.lock(); sharedEnabled = newValue; lock.unlock() }
    }

    /// Takes the bar out of `sampleBuffer`'s picture, in place. Call on the frames' own queue, before showing them.
    func clean(_ sampleBuffer: CMSampleBuffer) {
        guard enabled, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let format = CVPixelBufferGetPixelFormatType(pixels)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              CVPixelBufferGetPlaneCount(pixels) == 2 else { return }
        let fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        // The picture's own size (the decoded frame is padded to a multiple of 16 at the right and bottom).
        let clean = CVImageBufferGetCleanRect(pixels)
        let width = min(Int(clean.width.rounded()), CVPixelBufferGetWidth(pixels))
        let height = min(Int(clean.height.rounded()), CVPixelBufferGetHeight(pixels))
        guard width >= 64, height > width, Double(height) / Double(width) < 1.9 else { return }   // Home-button, portrait

        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)?.assumingMemoryBound(to: UInt8.self),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(pixels, 1)?.assumingMemoryBound(to: UInt8.self) else { return }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let cStride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 1)
        let cWidth = width / 2

        // 1. Each of the top rows' typical colour (one colour row covers two picture rows), across the width.
        let maxChromaRows = height * 45 / 1000 / 2   // 4.5 % of the height: 30 on a 1334-pixel picture
        guard maxChromaRows >= 8, maxChromaRows + 4 < height / 2 else { return }
        var rows: [Band] = []
        rows.reserveCapacity(maxChromaRows + 4)
        var ys: [Int] = [], bs: [Int] = [], rs: [Int] = []
        for cy in 0..<(maxChromaRows + 4) {
            ys.removeAll(keepingCapacity: true); bs.removeAll(keepingCapacity: true); rs.removeAll(keepingCapacity: true)
            for cx in stride(from: 2, to: cWidth - 2, by: 3) {
                let i = cy * cStride + cx * 2
                bs.append(Int(cBase[i])); rs.append(Int(cBase[i + 1])); ys.append(Int(yBase[cy * 2 * yStride + cx * 2]))
            }
            let cb = median(bs), cr = median(rs)
            let even = Double(zip(bs, rs).filter { abs($0 - cb) <= 6 && abs($1 - cr) <= 6 }.count) / Double(bs.count)
            rows.append(Band(y: median(ys), cb: cb, cr: cr, even: even))
        }

        // 2. The bar: the top rows all one colour across the width (the bar shows through text-free parts of every row)
        // down to a clear edge at a status bar's height (20 points: 3 % of the picture), bluer than what's under it.
        // It's see-through and fades in, so its colour depends on what's beneath; how much bluer it is doesn't.
        // (The very top row can be a little off, at the picture's edge.)
        let bar = rows[2]
        guard rows[1].even >= 0.6, rows[2].even >= 0.6, rows[3].even >= 0.6,
              abs(rows[0].cb - bar.cb) <= 10, abs(rows[0].cr - bar.cr) <= 10 else { forget(); return }
        var barChromaRows = 1
        for cy in 1...maxChromaRows {
            let row = rows[cy]
            guard abs(row.cb - bar.cb) <= 4, abs(row.cr - bar.cr) <= 4, abs(row.y - bar.y) <= 8 else { break }
            barChromaRows = cy + 1
        }
        let lowest = height * 24 / 1000 / 2, highest = height * 36 / 1000 / 2 + 1   // 2.4-3.6 %
        guard (lowest...highest).contains(barChromaRows) else { forget(); return }
        // What's under it: a few rows below its soft lower edge.
        let under = rows[(barChromaRows + 2)...(barChromaRows + 4)]
        let underCb = median(under.map(\.cb)), underCr = median(under.map(\.cr))
        // Once it's been seen at this height, a smaller difference will do, so it doesn't come and go with the picture.
        let seen = lastBarChromaRows.map { abs($0 - barChromaRows) <= 1 } ?? false
        guard bar.cb >= 136, bar.cb - underCb >= (seen ? 6 : 10), bar.cr <= underCr + 6 else { forget(); return }
        remember(barChromaRows)
        // Its soft lower edge too: the next row or two, while they're still tinted.
        var edge = barChromaRows
        while edge < barChromaRows + 2, abs(rows[edge].cb - underCb) > 3 || abs(rows[edge].cr - underCr) > 3 { edge += 1 }
        let barRows = min(edge * 2 + 1, height - 4)

        let barY = bar.y
        let white = fullRange ? 255 : 235, black = fullRange ? 0 : 16
        guard white - barY >= 30 else { return }
        let barCb = bar.cb, barCr = bar.cr

        // 3. What goes behind the text: the picture just under the bar, softened sideways so nothing streaks.
        let sourceRow = min(barRows + 1, height - 1)
        let sourceChromaRow = min(sourceRow / 2 + 1, height / 2 - 1)
        var srcY = [Int](repeating: 0, count: width)
        for x in 0..<width { srcY[x] = Int(yBase[sourceRow * yStride + x]) }
        var srcCb = [Int](repeating: 128, count: cWidth), srcCr = [Int](repeating: 128, count: cWidth)
        for cx in 0..<cWidth {
            let i = sourceChromaRow * cStride + cx * 2
            srcCb[cx] = Int(cBase[i]); srcCr[cx] = Int(cBase[i + 1])
        }
        srcY = boxBlur(srcY, radius: 8)
        srcCb = boxBlur(srcCb, radius: 4)
        srcCr = boxBlur(srcCr, radius: 4)
        // Black text on a light background, white on a dark one, like iOS.
        let average = srcY.reduce(0, +) / max(1, srcY.count)
        let glyph = average > (fullRange ? 165 : 150) ? black : white

        // 4. Repaint: each pixel is part bar, part text (how much brighter than the bar it is).
        let span = Double(white - barY)
        // The text never reaches the bar's last few rows: there, only the bar's soft lower edge, which is all replaced.
        let textRows = barRows - max(3, barRows / 10)
        var alpha = [Double](repeating: 0, count: width * barRows)
        for y in 0..<barRows {
            let row = yBase + y * yStride
            for x in 0..<width {
                let a = y < textRows ? min(max(Double(Int(row[x]) - barY) / span, 0), 1) : 0
                alpha[y * width + x] = a
                row[x] = UInt8(clamping: Int((Double(srcY[x]) * (1 - a) + Double(glyph) * a).rounded()))
            }
        }
        for cy in 0..<((barRows + 1) / 2) {
            let row = cBase + cy * cStride
            for cx in 0..<cWidth {
                // The text's share of this 2 x 2 block.
                let y0 = cy * 2, x0 = cx * 2
                var a = alpha[y0 * width + x0] + alpha[y0 * width + x0 + 1]
                var n = 2.0
                if y0 + 1 < barRows { a += alpha[(y0 + 1) * width + x0] + alpha[(y0 + 1) * width + x0 + 1]; n = 4 }
                a /= n
                row[cx * 2] = UInt8(clamping: Int((Double(srcCb[cx]) * (1 - a) + 128 * a).rounded()))
                row[cx * 2 + 1] = UInt8(clamping: Int((Double(srcCr[cx]) * (1 - a) + 128 * a).rounded()))
            }
        }

        lock.lock()
        let first = !reported
        reported = true
        lock.unlock()
        if first {
            Log.info("Wi-Fi: removed iOS's screen-sharing bar (\(barRows) rows, colour Y\(barY) Cb\(barCb) Cr\(barCr), \(glyph == white ? "white" : "black") text)")
        }
    }

    private func median(_ values: [Int]) -> Int { values.sorted()[values.count / 2] }

    private func boxBlur(_ values: [Int], radius: Int) -> [Int] {
        guard values.count > 1 else { return values }
        var out = values
        var sum = 0
        let n = values.count
        // Running sum over a window that's clamped at the ends.
        func at(_ i: Int) -> Int { values[min(max(i, 0), n - 1)] }
        for i in -radius...radius { sum += at(i) }
        for i in 0..<n {
            out[i] = sum / (2 * radius + 1)
            sum += at(i + radius + 1) - at(i - radius)
        }
        return out
    }
}
