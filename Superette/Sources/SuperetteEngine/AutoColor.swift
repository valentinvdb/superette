import Foundation

// Port of the automatic scene colour in the former Python tool (`color.scene_curves`,
// `color.frame_gains`): levels from the scene's histograms, per tone band curves
// that make the most neutral pixels grey, an exposure nudge, an automatic
// contrast S-curve and a soft highlight shoulder; then per-frame gains that
// even out exposure flicker within each scene.

public struct ColorParams: Sendable {
    public var blackClip = 0.3, whiteClip = 0.3  // % of pixels allowed to clip
    public var wbStrength = 0.8
    public var grayStrength = 1.0
    public var exposureStrength = 0.3
    public var target = 0.42
    public var saturation = 1.05
    public var headroom = 1.0
    public var shoulder = 0.8
    public var blackLift = 0.04
    public var maxShift = 0.2
    public var grayWorld = 0.9
    public var blueExtra = 1.5
    public var warmth = 0.02
    public var tint = 0.0
    public var white = 0.92
    public var contrast = 0.55
    public var deflicker = true
    public var deflickerWindow = 9
    public var deflickerMax = 0.12
    public init() {}
}

/// What the automatic colour found in a scene (used by the review flags).
public struct SceneColorInfo: Sendable {
    public struct Band: Sendable {
        public var castBGR: [Double]
        public var neutralChroma: Double
    }

    public var bands: [Band] = []
}

/// scipy's PchipInterpolator (monotone cubic), extrapolating with the end pieces.
struct Pchip {
    let x: [Double], y: [Double], d: [Double]

    init(_ x: [Double], _ y: [Double]) {
        self.x = x
        self.y = y
        let n = x.count
        let h = (0 ..< n - 1).map { x[$0 + 1] - x[$0] }
        let m = (0 ..< n - 1).map { (y[$0 + 1] - y[$0]) / h[$0] }
        var d = [Double](repeating: 0, count: n)
        if n == 2 {
            d = [m[0], m[0]]
        } else {
            for k in 1 ..< n - 1 {
                if m[k - 1].sign != m[k].sign || m[k - 1] == 0 || m[k] == 0 { continue }
                let w1 = 2 * h[k] + h[k - 1], w2 = h[k] + 2 * h[k - 1]
                d[k] = 1 / ((w1 / m[k - 1] + w2 / m[k]) / (w1 + w2))
            }
            func edge(_ h0: Double, _ h1: Double, _ m0: Double, _ m1: Double) -> Double {
                let v = ((2 * h0 + h1) * m0 - h0 * m1) / (h0 + h1)
                func sgn(_ a: Double) -> Double { a > 0 ? 1 : (a < 0 ? -1 : 0) }
                if sgn(v) != sgn(m0) { return 0 }
                if sgn(m0) != sgn(m1), abs(v) > 3 * abs(m0) { return 3 * m0 }
                return v
            }
            d[0] = edge(h[0], h[1], m[0], m[1])
            d[n - 1] = edge(h[n - 2], h[n - 3], m[n - 2], m[n - 3])
        }
        self.d = d
    }

    func callAsFunction(_ v: Double) -> Double {
        let n = x.count
        // interval: last k with x[k] <= v, clamped to the end pieces
        var k = 0
        while k < n - 2, v >= x[k + 1] { k += 1 }
        let h = x[k + 1] - x[k], t = (v - x[k]) / h
        let t2 = t * t, t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * y[k] + (t3 - 2 * t2 + t) * h * d[k] + (-2 * t3 + 3 * t2) * y[k + 1] + (t3 - t2) * h * d[k + 1]
    }
}

enum AutoColor {
    static let bands: [(Double, Double)] = [(0.06, 0.28), (0.28, 0.6), (0.6, 0.92)]

    /// `color._percentile`: first level where the cumulative share reaches pct.
    static func histPercentile(_ h: ArraySlice<Double>, _ pct: Double) -> Double {
        let total = max(h.reduce(0, +), 1)
        var acc = 0.0
        for (i, v) in h.enumerated() {
            acc += v
            if acc / total >= pct / 100 { return Double(i) }
        }
        return Double(h.count)
    }

    static func histMean(_ h: ArraySlice<Double>, _ lut: [Double]) -> Double {
        var s = 0.0, t = 0.0
        for (i, v) in h.enumerated() { s += v * lut[i]; t += v }
        return s / max(t, 1)
    }

    static func round3(_ v: Double) -> Double { (v * 1000).rounded(.toNearestOrEven) / 1000 }

    static func tone(_ x: Double, _ p: ColorParams) -> Double {
        let k = p.shoulder
        let y = x < k ? x : k + (1 - k) * tanh(1.6 * (x - k) / (1 - k)) / 0.97
        return p.blackLift + (p.white - p.blackLift) * min(max(y, 0), 1)
    }

    /// `color._band_curves`. q: pixels (B, G, R) in 0...~1.
    static func bandCurves(_ q: [SIMD3<Double>], _ p: ColorParams, bias: SIMD3<Double>) -> ([Pchip], [SceneColorInfo.Band]) {
        var pts: [[(Double, Double)]] = [[(0, 0)], [(0, 0)], [(0, 0)]]
        var info: [SceneColorInfo.Band] = []
        func mean3(_ v: SIMD3<Double>) -> Double { (v.x + v.y + v.z) / 3 }
        for (lo, hi) in bands {
            let qb = q.filter { let y = mean3($0); return y >= lo && y < hi }
            if qb.count < 150 { continue }
            let chroma = qb.map { v -> Double in
                let m = mean3(v)
                let d = v - SIMD3(repeating: m)
                return ((d * d).sum() / 3).squareRoot() / max(m, 1e-3)
            }
            let (c30, c60) = { let r = npPercentiles(chroma, [30, 60]); return (r[0], r[1]) }()
            var mn = SIMD3<Double>(), avg = SIMD3<Double>()
            var nm = 0.0, na = 0.0
            var chromaSel = 0.0
            for (v, c) in zip(qb, chroma) {
                if c <= c30 { mn += v; nm += 1; chromaSel += c }
                if c <= c60 { avg += v; na += 1 }
            }
            mn /= nm
            avg /= na
            let blue = min(max((avg.x - avg.z) / max(mean3(avg), 1e-3) / 0.1, 0), 1)
            let m = mn + p.grayWorld * blue * (avg * mean3(mn) / max(mean3(avg), 1e-3) - mn)
            let t = mean3(m) * bias
            let k = min(max((m.x - m.z) / max(mean3(m), 1e-3) / 0.15, 0), 1) * (p.blueExtra - 1)
            let cap = p.maxShift * (1 + k)
            let shift = p.grayStrength * (1 + 0.2 * k) * (t - m)
            let tgt = m + SIMD3(min(max(shift.x, -cap), cap), min(max(shift.y, -cap), cap), min(max(shift.z, -cap), cap))
            let cast = m - t
            info.append(.init(castBGR: [round3(cast.x), round3(cast.y), round3(cast.z)], neutralChroma: round3(chromaSel / nm)))
            for c in 0 ..< 3 { pts[c].append((m[c], tgt[c])) }
        }
        let curves = (0 ..< 3).map { c -> Pchip in
            let ps = (pts[c] + [(1, 1), (1.5, 1.5)]).sorted { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }
            var xs = [ps[0].0], ys = [ps[0].1]
            for (x, v) in ps.dropFirst() where x > xs.last! + 0.02 && v > ys.last! {
                xs.append(x)
                ys.append(v)
            }
            return Pchip(xs, ys)
        }
        return (curves, info)
    }

    /// `color.scene_curves`. hist: 3 x 256 summed BGR histograms (flat, 768 values);
    /// pixels: sample of the scene's thumbnails, BGR 8-bit. Returns a 3 x 256 LUT (B, G, R).
    static func sceneCurves(hist: [Double], pixels: [SIMD3<UInt8>], _ p: ColorParams) -> ([[Double]], SceneColorInfo) {
        let hs = (0 ..< 3).map { hist[$0 * 256 ..< ($0 + 1) * 256] }
        var lo = hs.map { min(histPercentile($0, p.blackClip), 80) }
        var hi = hs.map { histPercentile($0, 100 - p.whiteClip) }
        for c in 0 ..< 3 { hi[c] = max(hi[c], max(lo[c] + 60, 150)) }
        let s = p.wbStrength
        let loMean = lo.reduce(0, +) / 3, hiMean = hi.reduce(0, +) / 3
        lo = lo.map { s * $0 + (1 - s) * loMean }
        hi = hi.map { s * $0 + (1 - s) * hiMean }
        var lut = (0 ..< 3).map { c in (0 ..< 256).map { max((Double($0) - lo[c]) / (hi[c] - lo[c]), 0) * p.headroom } }

        func sample(_ lut: [[Double]]) -> [SIMD3<Double>] {
            pixels.map { SIMD3(lut[0][Int($0.x)], lut[1][Int($0.y)], lut[2][Int($0.z)]) }
        }
        var info = SceneColorInfo()
        let bias = SIMD3(1 - p.warmth + p.tint / 2, 1 - p.tint, 1 + p.warmth + p.tint / 2)
        for pass in 0 ..< 2 {  // second pass catches what the first one shifted
            let (curves, b) = bandCurves(sample(lut), p, bias: bias)
            lut = (0 ..< 3).map { c in lut[c].map { max(curves[c]($0), 0) } }
            if pass == 0 || info.bands.isEmpty { info.bands = b }
        }

        // exposure: common gamma towards the target mean brightness
        let meanAll = min(max((0 ..< 3).map { histMean(hs[$0], lut[$0]) }.reduce(0, +) / 3, 0.05), 0.95)
        let g = min(max(pow(log(p.target) / log(meanAll), p.exposureStrength), 0.75), 1.33)
        lut = lut.map { $0.map { pow($0, g) } }

        // contrast: more on flat scenes
        let q = sample(lut).map { ($0.x + $0.y + $0.z) / 3 }
        let pc = npPercentiles(q, [5, 50, 95])
        let flat = min(max(1 - (pc[2] - pc[0]) / 0.8, 0), 1)
        let amount = min(max(p.contrast * (0.4 + 1.2 * flat), 0), 1)
        let pivot = min(max(pc[1], 0.3), 0.6)
        lut = lut.map { $0.map { tone(SceneColor.sCurve($0, amount: amount, pivot: pivot), p) } }
        return (lut, info)
    }

    /// `color.frame_gains`: per-frame brightness gain evening out flicker within each scene.
    static func frameGains(hists: [Int32], frames n: Int, starts: [Int], luts: [[[Double]]], _ p: ColorParams) -> [Double] {
        var gains = [Double](repeating: 1, count: n)
        guard p.deflicker else { return gains }
        let ends = Array(starts.dropFirst()) + [n]
        let k = p.deflickerWindow / 2
        for (s, (a, b)) in zip(starts, ends).enumerated() {
            let lut = luts[s]
            let means = (a ..< b).map { i -> Double in
                var tot = 0.0
                for c in 0 ..< 3 {
                    var sum = 0.0, cnt = 0.0
                    let base = (i * 3 + c) * 256
                    for v in 0 ..< 256 {
                        let h = Double(hists[base + v])
                        sum += h * lut[c][v]
                        cnt += h
                    }
                    tot += sum / max(cnt, 1)
                }
                return tot / 3
            }
            let m = means.count
            // numpy pad: "reflect" (mirror without the edge) when long enough, else "edge"
            func at(_ j: Int) -> Double {
                if m > k { return means[reflect101(j, m)] }
                return means[min(max(j, 0), m - 1)]
            }
            for j in 0 ..< m {
                var sm = 0.0
                for t in j - k ... j + k { sm += at(t) }
                sm /= Double(2 * k + 1)
                gains[a + j] = min(max(sm / max(means[j], 1e-3), 1 - p.deflickerMax), 1 + p.deflickerMax)
            }
        }
        return gains
    }
}
