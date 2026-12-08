import CoreVideo
import Foundation
import QuartzCore

/// Rolling latency numbers so we can tell the user, honestly, how fast control is.
final class LatencyStats {
    private let lock = NSLock()
    private var samples: [String: [Double]] = [:]   // milliseconds, newest last
    private let keep = 200

    func record(_ kind: String, ms: Double) {
        lock.lock(); defer { lock.unlock() }
        var list = samples[kind, default: []]
        list.append(ms)
        if list.count > keep { list.removeFirst(list.count - keep) }
        samples[kind] = list
    }

    func summary(_ kind: String) -> (count: Int, median: Double, p90: Double)? {
        lock.lock(); let list = samples[kind] ?? []; lock.unlock()
        guard !list.isEmpty else { return nil }
        let sorted = list.sorted()
        func pct(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p + 0.5))] }
        return (sorted.count, pct(0.5), pct(0.9))
    }

    var kinds: [String] { lock.lock(); defer { lock.unlock() }; return samples.keys.sorted() }

    func report() -> String {
        let names = [
            "tap": "Tap (Mac sends -> iPhone done)",
            "touch": "Touch (Mac sends -> iPhone takes it)",
            "tap→screen": "Let go of a click -> iPhone screen changes in window",
            "swipe": "Swipe (sent after you let go)",
            "type": "Typing",
            "button": "Buttons",
            "frame interval": "Video frame interval",
        ]
        var lines: [String] = []
        for kind in kinds {
            guard let s = summary(kind) else { continue }
            let label = names[kind] ?? kind
            lines.append("\(label): median \(Int(s.median.rounded())) ms, 90% under \(Int(s.p90.rounded())) ms  (n=\(s.count))")
        }
        return lines.isEmpty ? "No measurements yet. Click on the iPhone screen a few times." : lines.joined(separator: "\n")
    }
}

/// Measures "click -> visible change": after a tap is sent, watches incoming video frames for the first one that
/// really differs from the first frame after the tap. Small video-compression shimmer doesn't count: a change means at
/// least 0.5% of a 48x48 grid of brightness samples moved by more than 40 levels.
final class FrameChangeProbe {
    static let grid = 48
    private let lock = NSLock()
    private var armedAt: CFTimeInterval?
    private var baseline: [UInt8]?
    private var lastFrameTime: CFTimeInterval = 0
    var onMeasured: ((Double) -> Void)?
    var onFrameInterval: ((Double) -> Void)?

    func arm() {
        lock.lock(); armedAt = CACurrentMediaTime(); baseline = nil; lock.unlock()
    }

    func frame(at time: CFTimeInterval, buffer: CVPixelBuffer) {
        lock.lock()
        let interval = lastFrameTime > 0 ? (time - lastFrameTime) * 1000 : nil
        lastFrameTime = time
        guard let start = armedAt else { lock.unlock(); if let interval { onFrameInterval?(interval) }; return }
        lock.unlock()
        if let interval { onFrameInterval?(interval) }
        let samples = Self.samples(buffer)
        lock.lock(); defer { lock.unlock() }
        guard armedAt == start else { return }
        if time - start > 2 { armedAt = nil; return }   // nothing visibly changed (tap on empty space)
        guard let base = baseline else { baseline = samples; return }
        if Self.changedFraction(base, samples) >= 0.005 {
            armedAt = nil
            onMeasured?((time - start) * 1000)
        }
    }

    static func changedFraction(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        var changed = 0
        for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > 40 { changed += 1 }
        return Double(changed) / Double(a.count)
    }

    /// A grid x grid array of brightness samples from the first plane (luma for YUV streams).
    static func samples(_ buffer: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let planar = CVPixelBufferIsPlanar(buffer)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : CVPixelBufferGetBaseAddress(buffer) else { return [] }
        let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, 0) : CVPixelBufferGetWidth(buffer)
        let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, 0) : CVPixelBufferGetHeight(buffer)
        let rowBytes = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) : CVPixelBufferGetBytesPerRow(buffer)
        let bytesPerPixel = max(1, rowBytes / max(1, width))
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 0, count: grid * grid)
        for gy in 0..<grid {
            let y = (gy * 2 + 1) * height / (grid * 2)
            for gx in 0..<grid {
                let x = (gx * 2 + 1) * width / (grid * 2)
                out[gy * grid + gx] = bytes[y * rowBytes + x * bytesPerPixel + (bytesPerPixel > 1 ? 1 : 0)]
            }
        }
        return out
    }
}
