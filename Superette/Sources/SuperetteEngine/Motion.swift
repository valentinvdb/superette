import Accelerate
import Foundation

// Port of `stabilize.MotionEstimator` in the former Python tool: the camera's
// motion between consecutive (already sprocket-registered) frames, from
// feature points tracked with pyramidal Lucas-Kanade and a RANSAC fit of
// translation + rotation, started from a coarse phase-correlation shift so
// fast pans are followed. The OpenCV routines it used are reimplemented here.

/// Single-channel float image.
struct Gray {
    var w: Int, h: Int
    var px: [Float]

    init(w: Int, h: Int, px: [Float]) {
        self.w = w
        self.h = h
        self.px = px
    }

    init(w: Int, h: Int) { self.init(w: w, h: h, px: [Float](repeating: 0, count: w * h)) }

    @inline(__always) subscript(x: Int, y: Int) -> Float { px[y * w + x] }

    /// Bilinear sample; nil outside the image.
    @inline(__always) func sample(_ x: Float, _ y: Float) -> Float {
        let x0 = Int(x.rounded(.down)), y0 = Int(y.rounded(.down))
        let fx = x - Float(x0), fy = y - Float(y0)
        let xa = min(max(x0, 0), w - 1), xb = min(max(x0 + 1, 0), w - 1)
        let ya = min(max(y0, 0), h - 1), yb = min(max(y0 + 1, 0), h - 1)
        let a = px[ya * w + xa], b = px[ya * w + xb], c = px[yb * w + xa], d = px[yb * w + xb]
        return (1 - fy) * ((1 - fx) * a + fx * b) + fy * ((1 - fx) * c + fx * d)
    }
}

/// OpenCV pyrDown: 5x5 Gaussian ([1 4 6 4 1]/16), every second pixel, reflected border.
func pyrDown(_ s: Gray, round8: Bool) -> Gray {
    let dw = (s.w + 1) / 2, dh = (s.h + 1) / 2
    let k: [Float] = [1, 4, 6, 4, 1].map { $0 / 16 }
    var tmp = Gray(w: dw, h: s.h)
    for y in 0 ..< s.h {
        let row = y * s.w
        for x in 0 ..< dw {
            var v: Float = 0
            for j in -2 ... 2 { v += k[j + 2] * s.px[row + reflect101(2 * x + j, s.w)] }
            tmp.px[y * dw + x] = v
        }
    }
    var out = Gray(w: dw, h: dh)
    for y in 0 ..< dh {
        for x in 0 ..< dw {
            var v: Float = 0
            for j in -2 ... 2 { v += k[j + 2] * tmp.px[reflect101(2 * y + j, s.h) * dw + x] }
            out.px[y * dw + x] = round8 ? min(max(v.rounded(), 0), 255) : v
        }
    }
    return out
}

// MARK: - phase correlation

/// cv2.phaseCorrelate with a Hanning window: shift of `b` relative to `a`, and the peak response.
final class PhaseCorrelator {
    let n = 256  // FFT size (images are zero-padded; the window makes the padding harmless)
    let setup: vDSP_DFT_Setup
    var window: [Float] = []
    var windowSize = (0, 0)

    init() {
        setup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(256), .FORWARD)!
    }

    deinit { vDSP_DFT_DestroySetup(setup) }

    private func fft2(_ re: inout [Float], _ im: inout [Float], inverse: Bool) {
        let n = self.n
        var rr = [Float](repeating: 0, count: n), ri = rr, or = rr, oi = rr
        // conj(FFT(conj(x))) = IFFT(x) * n
        if inverse { for i in im.indices { im[i] = -im[i] } }
        for pass in 0 ..< 2 {
            for line in 0 ..< n {
                for i in 0 ..< n {
                    let idx = pass == 0 ? line * n + i : i * n + line
                    rr[i] = re[idx]
                    ri[i] = im[idx]
                }
                vDSP_DFT_Execute(setup, rr, ri, &or, &oi)
                for i in 0 ..< n {
                    let idx = pass == 0 ? line * n + i : i * n + line
                    re[idx] = or[i]
                    im[idx] = oi[i]
                }
            }
        }
        if inverse {
            let s = 1 / Float(n * n)
            for i in re.indices {
                re[i] *= s
                im[i] = -im[i] * s
            }
        }
    }

    func correlate(_ a: Gray, _ b: Gray) -> (Double, Double, Double) {
        let n = self.n
        if windowSize != (a.w, a.h) {
            let hx = (0 ..< a.w).map { 0.5 * (1 - cos(2 * Float.pi * Float($0) / Float(a.w - 1))) }
            let hy = (0 ..< a.h).map { 0.5 * (1 - cos(2 * Float.pi * Float($0) / Float(a.h - 1))) }
            window = (0 ..< a.w * a.h).map { hy[$0 / a.w] * hx[$0 % a.w] }
            windowSize = (a.w, a.h)
        }
        func spectrum(_ g: Gray) -> ([Float], [Float]) {
            var re = [Float](repeating: 0, count: n * n), im = re
            for y in 0 ..< min(g.h, n) {
                for x in 0 ..< min(g.w, n) { re[y * n + x] = g.px[y * g.w + x] * window[y * g.w + x] }
            }
            fft2(&re, &im, inverse: false)
            return (re, im)
        }
        let (ar, ai) = spectrum(a)
        let (br, bi) = spectrum(b)
        // normalized cross-power spectrum B * conj(A) / |B * conj(A)|
        var cr = [Float](repeating: 0, count: n * n), ci = cr
        for i in 0 ..< n * n {
            let r = br[i] * ar[i] + bi[i] * ai[i]
            let m = bi[i] * ar[i] - br[i] * ai[i]
            let mag = max(sqrt(r * r + m * m), 1e-12)
            cr[i] = r / mag
            ci[i] = m / mag
        }
        fft2(&cr, &ci, inverse: true)
        var best = 0
        for i in 1 ..< n * n where cr[i] > cr[best] { best = i }
        let px = best % n, py = best / n
        // weighted centroid of the 5x5 neighbourhood (wrapping), as OpenCV
        var sx: Double = 0, sy: Double = 0, sum: Double = 0
        for dy in -2 ... 2 {
            for dx in -2 ... 2 {
                let v = Double(cr[((py + dy + n) % n) * n + (px + dx + n) % n])
                sx += v * Double(px + dx)
                sy += v * Double(py + dy)
                sum += v
            }
        }
        var x = sum != 0 ? sx / sum : Double(px), y = sum != 0 ? sy / sum : Double(py)
        if x > Double(n) / 2 { x -= Double(n) }
        if y > Double(n) / 2 { y -= Double(n) }
        return (x, y, sum)
    }
}

// MARK: - corners

/// cv2.goodFeaturesToTrack (Shi-Tomasi minimum eigenvalue, block size 7, Sobel 3x3).
func goodFeatures(_ g: Gray, mask: (Int, Int) -> Bool, maxCorners: Int = 300, quality: Float = 0.01, minDistance: Float = 10) -> [SIMD2<Float>] {
    let w = g.w, h = g.h
    var dxx = [Float](repeating: 0, count: w * h), dxy = dxx, dyy = dxx
    for y in 0 ..< h {
        let ym = reflect101(y - 1, h), yp = reflect101(y + 1, h)
        for x in 0 ..< w {
            let xm = reflect101(x - 1, w), xp = reflect101(x + 1, w)
            let gx = (g[xp, ym] - g[xm, ym]) + 2 * (g[xp, y] - g[xm, y]) + (g[xp, yp] - g[xm, yp])
            let gy = (g[xm, yp] - g[xm, ym]) + 2 * (g[x, yp] - g[x, ym]) + (g[xp, yp] - g[xp, ym])
            dxx[y * w + x] = gx * gx
            dxy[y * w + x] = gx * gy
            dyy[y * w + x] = gy * gy
        }
    }
    // 7x7 box sums (reflected border), separable
    func box(_ a: [Float]) -> [Float] {
        var t = [Float](repeating: 0, count: w * h), o = t
        for y in 0 ..< h { for x in 0 ..< w { var s: Float = 0; for j in -3 ... 3 { s += a[y * w + reflect101(x + j, w)] }; t[y * w + x] = s } }
        for y in 0 ..< h { for x in 0 ..< w { var s: Float = 0; for j in -3 ... 3 { s += t[reflect101(y + j, h) * w + x] }; o[y * w + x] = s } }
        return o
    }
    let a = box(dxx), b = box(dxy), c = box(dyy)
    var eig = [Float](repeating: 0, count: w * h)
    var maxEig: Float = 0
    for i in 0 ..< w * h {
        let p = a[i] * 0.5, q = c[i] * 0.5
        let e = (p + q) - sqrt((p - q) * (p - q) + b[i] * b[i])
        eig[i] = e
        maxEig = max(maxEig, e)
    }
    let thr = maxEig * quality
    var cands: [(Float, Int, Int)] = []
    for y in 1 ..< h - 1 {
        for x in 1 ..< w - 1 where mask(x, y) {
            let e = eig[y * w + x]
            guard e >= thr, e > 0 else { continue }
            var isMax = true
            for dy in -1 ... 1 { for dx in -1 ... 1 where eig[(y + dy) * w + x + dx] > e { isMax = false } }
            if isMax { cands.append((e, x, y)) }
        }
    }
    cands.sort { $0.0 != $1.0 ? $0.0 > $1.0 : ($0.2 != $1.2 ? $0.2 < $1.2 : $0.1 < $1.1) }
    var out: [SIMD2<Float>] = []
    let cell = Int(minDistance)
    let gw = (w + cell - 1) / cell, gh = (h + cell - 1) / cell
    var grid = [[SIMD2<Float>]](repeating: [], count: gw * gh)
    for (_, x, y) in cands {
        let p = SIMD2<Float>(Float(x), Float(y))
        let cx = x / cell, cy = y / cell
        var ok = true
        search: for yy in max(cy - 1, 0) ... min(cy + 1, gh - 1) {
            for xx in max(cx - 1, 0) ... min(cx + 1, gw - 1) {
                for q in grid[yy * gw + xx] {
                    let d = q - p
                    if d.x * d.x + d.y * d.y < minDistance * minDistance { ok = false; break search }
                }
            }
        }
        if ok {
            grid[cy * gw + cx].append(p)
            out.append(p)
            if out.count >= maxCorners { break }
        }
    }
    return out
}

// MARK: - Lucas-Kanade

/// cv2.calcOpticalFlowPyrLK (window 21x21, 3 extra pyramid levels, initial flow given).
func trackLK(prev: [Gray], next: [Gray], points: [SIMD2<Float>], guesses: [SIMD2<Float>],
             half: Int = 10, iterations: Int = 30, epsilon: Float = 0.01) -> [SIMD2<Float>?] {
    let levels = prev.count - 1
    // Scharr derivatives of each level of the previous frame (per unit intensity step)
    let derivs: [(Gray, Gray)] = prev.map { g in
        var ix = Gray(w: g.w, h: g.h), iy = Gray(w: g.w, h: g.h)
        for y in 0 ..< g.h {
            let ym = reflect101(y - 1, g.h), yp = reflect101(y + 1, g.h)
            for x in 0 ..< g.w {
                let xm = reflect101(x - 1, g.w), xp = reflect101(x + 1, g.w)
                ix.px[y * g.w + x] = (3 * (g[xp, ym] - g[xm, ym]) + 10 * (g[xp, y] - g[xm, y]) + 3 * (g[xp, yp] - g[xm, yp])) / 32
                iy.px[y * g.w + x] = (3 * (g[xm, yp] - g[xm, ym]) + 10 * (g[x, yp] - g[x, ym]) + 3 * (g[xp, yp] - g[xp, ym])) / 32
            }
        }
        return (ix, iy)
    }
    let side = 2 * half + 1, area = Float(side * side)
    var result: [SIMD2<Float>?] = []
    var tI = [Float](repeating: 0, count: side * side), tX = tI, tY = tI
    for (p0, guess) in zip(points, guesses) {
        var v = guess / Float(1 << levels)
        var ok = true
        for level in stride(from: levels, through: 0, by: -1) {
            let I = prev[level], J = next[level], (IX, IY) = derivs[level]
            let s = Float(1 << level)
            let p = p0 / s
            if level != levels { v *= 2 }
            // window of the previous frame at p
            if p.x - Float(half) < -1 || p.y - Float(half) < -1 || p.x + Float(half) > Float(I.w) || p.y + Float(half) > Float(I.h) {
                if level == 0 { ok = false }
                continue
            }
            var a11: Float = 0, a12: Float = 0, a22: Float = 0
            var k = 0
            for dy in -half ... half {
                for dx in -half ... half {
                    let x = p.x + Float(dx), y = p.y + Float(dy)
                    let gx = IX.sample(x, y), gy = IY.sample(x, y)
                    tI[k] = I.sample(x, y)
                    tX[k] = gx
                    tY[k] = gy
                    a11 += gx * gx
                    a12 += gx * gy
                    a22 += gy * gy
                    k += 1
                }
            }
            let det = a11 * a22 - a12 * a12
            let minEig = (a22 + a11 - sqrt((a11 - a22) * (a11 - a22) + 4 * a12 * a12)) / (2 * area)
            // OpenCV's 1e-4 threshold is in its fixed-point units: 1e-4 * 1024 in intensity units
            if minEig < 1e-4 * 1024 || det < 1e-6 {  // too flat to track
                if level == 0 { ok = false }
                continue
            }
            var prevDelta = SIMD2<Float>(0, 0)
            for it in 0 ..< iterations {
                let q = v
                if q.x - Float(half) < -1 || q.y - Float(half) < -1 || q.x + Float(half) > Float(J.w) || q.y + Float(half) > Float(J.h) {
                    if level == 0 { ok = false }
                    break
                }
                var b1: Float = 0, b2: Float = 0
                k = 0
                for dy in -half ... half {
                    for dx in -half ... half {
                        let d = J.sample(q.x + Float(dx), q.y + Float(dy)) - tI[k]
                        b1 += d * tX[k]
                        b2 += d * tY[k]
                        k += 1
                    }
                }
                let delta = SIMD2<Float>(-(a22 * b1 - a12 * b2) / det, -(a11 * b2 - a12 * b1) / det)
                v += delta
                if delta.x * delta.x + delta.y * delta.y <= epsilon * epsilon { break }
                if it > 0, abs(delta.x + prevDelta.x) < epsilon, abs(delta.y + prevDelta.y) < epsilon {
                    v -= delta * 0.5  // oscillating: settle in the middle
                    break
                }
                prevDelta = delta
            }
            if !ok { break }
        }
        result.append(ok ? v : nil)
    }
    return result
}

// MARK: - RANSAC similarity fit

/// Least-squares similarity transform (rotation, uniform scale, translation): q = [a -b; b a] p + t.
func fitSimilarity(_ p: [SIMD2<Double>], _ q: [SIMD2<Double>]) -> (Double, Double, Double, Double)? {
    let n = Double(p.count)
    guard p.count >= 2 else { return nil }
    let mp = p.reduce(.zero, +) / n, mq = q.reduce(.zero, +) / n
    var sxx: Double = 0, sxy: Double = 0, spp: Double = 0
    for (a, b) in zip(p, q) {
        let u = a - mp, v = b - mq
        sxx += u.x * v.x + u.y * v.y
        sxy += u.x * v.y - u.y * v.x
        spp += u.x * u.x + u.y * u.y
    }
    guard spp > 1e-12 else { return nil }
    let a = sxx / spp, b = sxy / spp
    return (a, b, mq.x - (a * mp.x - b * mp.y), mq.y - (b * mp.x + a * mp.y))
}

/// cv2.estimateAffinePartial2D with RANSAC (threshold 1 px, confidence 0.99), refined on the inliers.
func ransacSimilarity(_ p: [SIMD2<Double>], _ q: [SIMD2<Double>], threshold: Double = 1, maxIterations: Int = 2000) -> ((Double, Double, Double, Double), Int)? {
    let n = p.count
    guard n >= 2 else { return nil }
    var rng = SplitMix64(seed: 0x5EED)
    var best: (Double, Double, Double, Double)?
    var bestCount = 0
    var iterations = maxIterations
    var it = 0
    func inliers(_ m: (Double, Double, Double, Double)) -> [Bool] {
        let (a, b, tx, ty) = m
        return (0 ..< n).map { i in
            let x = a * p[i].x - b * p[i].y + tx - q[i].x, y = b * p[i].x + a * p[i].y + ty - q[i].y
            return x * x + y * y <= threshold * threshold
        }
    }
    while it < iterations {
        it += 1
        let i = Int(rng.next() % UInt64(n))
        var j = Int(rng.next() % UInt64(n - 1))
        if j >= i { j += 1 }
        guard (p[i] - p[j]).x * (p[i] - p[j]).x + (p[i] - p[j]).y * (p[i] - p[j]).y > 1,
              let m = fitSimilarity([p[i], p[j]], [q[i], q[j]]) else { continue }
        let c = inliers(m).filter { $0 }.count
        if c > bestCount {
            bestCount = c
            best = m
            // adaptive number of iterations (as OpenCV's RANSACUpdateNumIters, 2-point model)
            let ratio = Double(c) / Double(n)
            let denom = log(max(1 - ratio * ratio, 1e-12))
            if denom < 0 { iterations = min(iterations, Int((log(0.01) / denom).rounded(.up))) }
        }
    }
    guard let m = best else { return nil }
    let mask = inliers(m)
    let pi = (0 ..< n).filter { mask[$0] }
    guard let refined = fitSimilarity(pi.map { p[$0] }, pi.map { q[$0] }) else { return (m, bestCount) }
    return (refined, bestCount)
}

struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - estimator

/// Camera motion between consecutive sprocket-registered frames.
public final class MotionEstimator {
    static let scale = 4  // motion is estimated on frames reduced 4x (two pyrDowns)
    let maskRect: (Int, Int, Int, Int)  // x0, y0, x1, y1 at 1/4 resolution
    var prev: (Gray, Gray)?
    let phase = PhaseCorrelator()

    public init(width w: Int, height h: Int, sprocketSide: String) {
        let sw = w / Self.scale, sh = h / Self.scale
        let mx = Int(Double(sw) * 0.06), my = Int(Double(sh) * 0.06)
        // skip the borders and the (now static) sprocket hole side
        let lx = sprocketSide == "left" ? Int(Double(sw) * 0.12) : mx
        let rx = sw - (sprocketSide == "right" ? Int(Double(sw) * 0.12) : mx)
        maskRect = (lx, my, rx, sh - my)
    }

    /// The sprocket-anchored crop as 8-bit grey (getRectSubPix + BGR2GRAY), then reduced 4x.
    static func reducedCrop(_ f: ScanImage, crop: Crop, centre cy: Double, edge ex: Double) -> Gray {
        let (ox, oy) = crop.origin(centre: cy, edge: ex)
        let ix = Int(ox.rounded(.down)), iy = Int(oy.rounded(.down))
        let fx = Float(ox - ox.rounded(.down)), fy = Float(oy - oy.rounded(.down))
        // grey plane of the needed area, then bilinear at the sub-pixel offset
        let W = f.width, H = f.height
        var g = Gray(w: crop.w, h: crop.h)
        var r0 = [Float](repeating: 0, count: crop.w + 1), r1 = r0
        func row(_ y: Int, into r: inout [Float]) {
            let yy = min(max(y, 0), H - 1)
            for x in 0 ... crop.w { r[x] = Float(f.gray(min(max(ix + x, 0), W - 1), yy)) }
        }
        row(iy, into: &r0)
        for y in 0 ..< crop.h {
            row(iy + y + 1, into: &r1)
            for x in 0 ..< crop.w {
                let v = (1 - fy) * ((1 - fx) * r0[x] + fx * r0[x + 1]) + fy * ((1 - fx) * r1[x] + fx * r1[x + 1])
                g.px[y * crop.w + x] = min(max(v.rounded(), 0), 255)
            }
            swap(&r0, &r1)
        }
        return pyrDown(pyrDown(g, round8: true), round8: true)
    }

    /// (dx, dy, angle, quality) of the content since the previous frame, in full-resolution px.
    /// quality: RANSAC inliers, or 15 when only the coarse estimate was usable, or 0 when nothing was.
    func step(_ g: Gray) -> (Double, Double, Double, Int) {
        let gc = pyrDown(g, round8: false)
        defer { prev = (g, gc) }
        guard let (pg, pc) = prev else { return (0, 0, 0, 0) }
        return estimate(previous: (pg, pc), current: (g, gc), phase: phase)
    }

    /// Motion from frame `previous` to `current`, each given as (1/4-res grey, its pyrDown).
    /// Independent of other frame pairs, so pairs can be estimated in parallel
    /// (each thread with its own PhaseCorrelator).
    func estimate(previous: (Gray, Gray), current: (Gray, Gray), phase: PhaseCorrelator) -> (Double, Double, Double, Int) {
        let (pg, pc) = previous, (g, gc) = current
        let (cx, cy, resp) = phase.correlate(pc, gc)
        let sx = cx * 2, sy = cy * 2  // 1/8 -> 1/4 resolution
        let s = Double(Self.scale)
        let coarse = (sx * s, sy * s, 0.0, resp > 0.05 ? 15 : 0)
        let (x0, y0, x1, y1) = maskRect
        let p0 = goodFeatures(pg, mask: { x, y in x >= x0 && x < x1 && y >= y0 && y < y1 })
        guard p0.count >= 20 else { return coarse }
        let shift = SIMD2<Float>(Float(sx), Float(sy))
        // pyramids: the 1/4-res frame and 3 levels above it
        var pp = [pg], pn = [g]
        for _ in 0 ..< 3 {
            pp.append(pyrDown(pp.last!, round8: true))
            pn.append(pyrDown(pn.last!, round8: true))
        }
        let tracked = trackLK(prev: pp, next: pn, points: p0, guesses: p0.map { $0 + shift })
        var a: [SIMD2<Double>] = [], b: [SIMD2<Double>] = []
        for (p, t) in zip(p0, tracked) {
            if let t {
                a.append(SIMD2(Double(p.x), Double(p.y)))
                b.append(SIMD2(Double(t.x), Double(t.y)))
            }
        }
        guard a.count >= 20, let (m, inl) = ransacSimilarity(a, b), inl >= 15 else { return coarse }
        let (ma, mb, tx, ty) = m
        let angle = atan2(mb, ma)
        // as rotation about the frame centre + translation
        let c = SIMD2<Double>(Double(g.w) / 2, Double(g.h) / 2)
        let t = SIMD2<Double>(tx + ma * c.x - mb * c.y - c.x, ty + mb * c.x + ma * c.y - c.y)
        return (t.x * s, t.y * s, angle, inl)
    }
}
