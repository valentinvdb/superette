import Foundation

// Port of pass 2's statistics in the former Python tool (`analyse`, `color.shrink`,
// `color.histograms`, `scenes.thumbnail`, `scenes.frame_diff`, `scenes.detect_cuts`):
// a small copy of the cropped picture per frame, its colour histograms, a 64 px
// thumbnail, and a difference score against the previous frame for cut detection.

/// Small 8-bit image, BGR interleaved (OpenCV channel order, as in the Python arrays).
public struct SmallImage: Sendable {
    public var width: Int
    public var height: Int
    public var bgr: [UInt8]
}

/// OpenCV INTER_AREA resize (area-weighted; exact average for integer ratios).
func areaResize(_ src: [Float], _ sw: Int, _ sh: Int, channels c: Int, to dw: Int, _ dh: Int) -> [Float] {
    func weights(_ s: Int, _ d: Int) -> [[(Int, Float)]] {
        let scale = Double(s) / Double(d)
        return (0 ..< d).map { j in
            let a = Double(j) * scale, b = Double(j + 1) * scale
            var w: [(Int, Float)] = []
            var x = Int(a.rounded(.down))
            while Double(x) < b - 1e-9, x < s {
                let lo = max(a, Double(x)), hi = min(b, Double(x + 1))
                if hi > lo { w.append((x, Float((hi - lo) / scale))) }
                x += 1
            }
            return w
        }
    }
    let wx = weights(sw, dw), wy = weights(sh, dh)
    var tmp = [Float](repeating: 0, count: dw * sh * c)
    for y in 0 ..< sh {
        for (j, ws) in wx.enumerated() {
            for ch in 0 ..< c {
                var s: Float = 0
                for (x, w) in ws { s += w * src[(y * sw + x) * c + ch] }
                tmp[(y * dw + j) * c + ch] = s
            }
        }
    }
    var out = [Float](repeating: 0, count: dw * dh * c)
    for (i, ws) in wy.enumerated() {
        for x in 0 ..< dw {
            for ch in 0 ..< c {
                var s: Float = 0
                for (y, w) in ws { s += w * tmp[(y * dw + x) * c + ch] }
                out[(i * dw + x) * c + ch] = s
            }
        }
    }
    return out
}

@inline(__always) func u8(_ v: Float) -> UInt8 { UInt8(max(0, min(255, v.rounded()))) }

/// `color.shrink(apply_crop(frame))`: the sprocket-anchored crop, subsampled and
/// area-averaged to 192 px wide. Only the pixels the subsampling keeps are interpolated.
public func shrinkCrop(_ f: ScanImage, crop: Crop, centre cy: Double, edge ex: Double, width: Int = 192) -> SmallImage {
    let (ox, oy) = crop.origin(centre: cy, edge: ex)
    let step = max(1, crop.w / (width * 2))
    let sw = (crop.w + step - 1) / step, sh = (crop.h + step - 1) / step
    var sub = [Float](repeating: 0, count: sw * sh * 3)
    // getRectSubPix: bilinear, replicated border, rounded to 8 bit
    let fx = ox - ox.rounded(.down), fy = oy - oy.rounded(.down)
    let ix = Int(ox.rounded(.down)), iy = Int(oy.rounded(.down))
    let W = f.width, H = f.height
    for i in 0 ..< sh {
        let y0 = min(max(iy + i * step, 0), H - 1), y1 = min(max(iy + i * step + 1, 0), H - 1)
        for j in 0 ..< sw {
            let x0 = min(max(ix + j * step, 0), W - 1), x1 = min(max(ix + j * step + 1, 0), W - 1)
            for ch in 0 ..< 3 {
                let rgb = 2 - ch  // BGR order from RGBA pixels
                let p00 = Double(f.pixels[f.offset(x0, y0) + rgb]), p01 = Double(f.pixels[f.offset(x1, y0) + rgb])
                let p10 = Double(f.pixels[f.offset(x0, y1) + rgb]), p11 = Double(f.pixels[f.offset(x1, y1) + rgb])
                let v = (1 - fy) * ((1 - fx) * p00 + fx * p01) + fy * ((1 - fx) * p10 + fx * p11)
                sub[(i * sw + j) * 3 + ch] = Float(u8(Float(v)))
            }
        }
    }
    let dh = Int((Double(width) * Double(sh) / Double(sw)).rounded(.toNearestOrEven))
    let small = areaResize(sub, sw, sh, channels: 3, to: width, dh)
    return SmallImage(width: width, height: dh, bgr: small.map(u8))
}

public func histograms(_ s: SmallImage) -> [[Int32]] {
    var h = [[Int32]](repeating: [Int32](repeating: 0, count: 256), count: 3)
    for p in 0 ..< s.width * s.height {
        for c in 0 ..< 3 { h[c][Int(s.bgr[p * 3 + c])] += 1 }
    }
    return h
}

/// The 64 px analysis thumbnail (BGR), as stored in the analysis.
public func analysisThumb(_ s: SmallImage, width: Int = 64) -> SmallImage {
    let dh = Int((Double(width) * Double(s.height) / Double(s.width)).rounded(.toNearestOrEven))
    let out = areaResize(s.bgr.map(Float.init), s.width, s.height, channels: 3, to: width, dh)
    return SmallImage(width: width, height: dh, bgr: out.map(u8))
}

/// sRGB -> CIE Lab as OpenCV does for 8-bit images (L scaled to 0...255, a and b offset by 128).
func lab8(_ b: UInt8, _ g: UInt8, _ r: UInt8) -> (Float, Float, Float) {
    func lin(_ v: UInt8) -> Double {
        let x = Double(v) / 255
        return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
    }
    let R = lin(r), G = lin(g), B = lin(b)
    let X = (0.412453 * R + 0.357580 * G + 0.180423 * B) / 0.950456
    let Y = 0.212671 * R + 0.715160 * G + 0.072169 * B
    let Z = (0.019334 * R + 0.119193 * G + 0.950227 * B) / 1.088754
    func f(_ t: Double) -> Double { t > 0.008856 ? cbrt(t) : 7.787 * t + 16.0 / 116 }
    let L = Y > 0.008856 ? 116 * cbrt(Y) - 16 : 903.3 * Y
    let a = 500 * (f(X) - f(Y)) + 128, bb = 200 * (f(Y) - f(Z)) + 128
    return (Float((L * 255 / 100).rounded()), Float(a.rounded()), Float(bb.rounded()))
}

/// `scenes.thumbnail`: 64 px wide, 3x3 Gaussian, Lab, for frame differences.
public func diffThumb(_ s: SmallImage) -> [Float] {
    let t = analysisThumb(s)
    return blurredLab(t.bgr, width: t.width, height: t.height)
}

/// A BGR thumbnail, 3x3 Gaussian, as Lab (8-bit scale).
public func blurredLab<C: RandomAccessCollection>(_ bgr: C, width w: Int, height h: Int) -> [Float] where C.Element == UInt8, C.Index == Int {
    let t = (bgr: bgr, base: bgr.startIndex)
    let k: [Float] = [0.25, 0.5, 0.25]
    var blurred = [UInt8](repeating: 0, count: w * h * 3)
    for y in 0 ..< h {
        for x in 0 ..< w {
            for c in 0 ..< 3 {
                var v: Float = 0
                for dy in -1 ... 1 {
                    for dx in -1 ... 1 {
                        v += k[dy + 1] * k[dx + 1] * Float(t.bgr[t.base + (reflect101(y + dy, h) * w + reflect101(x + dx, w)) * 3 + c])
                    }
                }
                blurred[(y * w + x) * 3 + c] = u8(v)
            }
        }
    }
    var lab = [Float](repeating: 0, count: w * h * 3)
    for p in 0 ..< w * h {
        let (L, a, b) = lab8(blurred[p * 3], blurred[p * 3 + 1], blurred[p * 3 + 2])
        lab[p * 3] = L
        lab[p * 3 + 1] = a
        lab[p * 3 + 2] = b
    }
    return lab
}

public func frameDiff(_ a: [Float], _ b: [Float]) -> Double {
    var s: Double = 0
    for i in a.indices { s += Double(abs(a[i] - b[i])) }
    return s / Double(a.count)
}

/// First frame of every scene (always starts with 0). A cut is a difference
/// score that is large in absolute terms and much larger than the scores
/// around it, so pans and flicker are not mistaken for cuts.
public func detectCuts(_ diff: [Double], minLength: Int = 10, ratio: Double = 3, minDiff: Double = 6, window: Int = 6) -> [Int] {
    let n = diff.count
    var cands: [(Double, Int)] = []
    for i in 1 ..< max(n, 1) {
        let lo = max(1, i - window), hi = min(n, i + window + 1)
        // compare with the calmer side, skipping direct neighbours (a flash frame makes two adjacent spikes)
        let before = lo < max(lo, i - 1) ? Array(diff[lo ..< max(lo, i - 1)]) : []
        let after = min(hi, i + 2) < hi ? Array(diff[min(hi, i + 2) ..< hi]) : []
        let sides = [before, after].filter { !$0.isEmpty }.map(median)
        let local = sides.min() ?? 0
        if diff[i] > minDiff, diff[i] > ratio * local + 1 { cands.append((diff[i] / (local + 1), i)) }
    }
    var cuts: [Int] = []
    // strongest first; ties broken by the later frame, as Python's reverse sort of tuples
    for (_, i) in cands.sorted(by: { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 > $1.1 }) {
        if i >= minLength, n - i >= minLength, cuts.allSatisfy({ abs(i - $0) >= minLength }) { cuts.append(i) }
    }
    return [0] + cuts.sorted()
}

public struct FrameStatistics: Codable, Sendable {
    public var diff: [Double]
    public var hists: [[[Int32]]]  // per frame: B, G, R histograms
    public var thumbs: [[UInt8]]  // per frame: 64 px BGR thumbnail
    public var thumbSize: [Int]
    /// per frame: camera motion since the previous frame (dx, dy, angle, quality); see MotionEstimator
    public var motion: [[Double]]
}

/// Pass 2 of the analysis: statistics, cut scores and camera motion.
public func analyseStatistics(_ source: FrameSource, converter: ScanConverter, geometry g: GeometryResult,
                              progress: (Int, Int) -> Void = { _, _ in }) throws -> FrameStatistics {
    var diff: [Double] = [], hists: [[[Int32]]] = [], thumbs: [[UInt8]] = []
    var prev: [Float]?
    var size = [0, 0]
    var motion: [[Double]] = []
    let est = MotionEstimator(width: g.crop.w, height: g.crop.h, sprocketSide: g.sprocket.side)
    let n = g.centers.count
    let reader = try source.reader(from: 0, to: n - 1)
    // frames are decoded in order, then processed in parallel batches: every
    // per-frame step and every frame pair's motion is independent of the others
    let batch = 16
    let correlators = (0 ..< batch).map { _ in PhaseCorrelator() }
    var lastGray: (Gray, Gray)?
    var images: [(Int, ScanImage)] = []

    func flush() {
        let k = images.count
        guard k > 0 else { return }
        var smalls = [SmallImage?](repeating: nil, count: k)
        var lab = [[Float]?](repeating: nil, count: k)
        var grays = [(Gray, Gray)?](repeating: nil, count: k)
        smalls.withUnsafeMutableBufferPointer { sm in
            lab.withUnsafeMutableBufferPointer { lb in
                grays.withUnsafeMutableBufferPointer { gr in
                    DispatchQueue.concurrentPerform(iterations: k) { j in
                        let (i, img) = images[j]
                        let small = shrinkCrop(img, crop: g.crop, centre: g.centers[i], edge: g.edges[i])
                        sm[j] = small
                        lb[j] = diffThumb(small)
                        let q = MotionEstimator.reducedCrop(img, crop: g.crop, centre: g.centers[i], edge: g.edges[i])
                        gr[j] = (q, pyrDown(q, round8: false))
                    }
                }
            }
        }
        var moves = [(Double, Double, Double, Int)](repeating: (0, 0, 0, 0), count: k)
        let previous = lastGray
        moves.withUnsafeMutableBufferPointer { mv in
            DispatchQueue.concurrentPerform(iterations: k) { j in
                guard let before = j == 0 ? previous : grays[j - 1] else { return }  // first frame: no motion
                mv[j] = est.estimate(previous: before, current: grays[j]!, phase: correlators[j])
            }
        }
        for j in 0 ..< k {
            let small = smalls[j]!
            diff.append(prev.map { frameDiff($0, lab[j]!) } ?? 0)
            prev = lab[j]
            hists.append(histograms(small))
            let th = analysisThumb(small)
            thumbs.append(th.bgr)
            size = [th.width, th.height]
            let (dx, dy, a, q) = moves[j]
            motion.append([dx, dy, a, Double(q)])
        }
        lastGray = grays[k - 1]
        progress(images.last!.0 + 1, n)
        images.removeAll(keepingCapacity: true)
    }

    while let (i, pb) = reader.next() {
        if Task.isCancelled { throw CancellationError() }
        guard i == diff.count + images.count else { throw EngineError("frame \(diff.count + images.count) missing (got \(i))") }
        images.append((i, try converter.convert(pb)))
        if images.count == batch { flush() }
    }
    flush()
    if let e = reader.error { throw e }
    return FrameStatistics(diff: diff, hists: hists, thumbs: thumbs, thumbSize: size, motion: motion)
}
