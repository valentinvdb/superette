import Foundation

/// Per-scene colour: the automatic curves with the manual overrides applied.
/// A port of `color.adjust` and `color._s_curve` in the former Python tool.
public enum SceneColor {
    /// Contrast S-curve through (0,0), (pivot,pivot), (1,1); amount 0...1 blends from identity.
    static func sCurve(_ x: Double, amount: Double, pivot: Double, slope: Double = 7) -> Double {
        guard amount > 0 else { return x }
        if x > 1 { return x }  // highlight headroom is left to the shoulder
        func sig(_ v: Double) -> Double { 1 / (1 + exp(-slope * (v - pivot))) }
        let lo = sig(0), hi = sig(1)
        let xc = min(max(x, 0), 1)
        var s = (sig(xc) - lo) / (hi - lo)
        let sp = (sig(pivot) - lo) / (hi - lo)
        s = x <= pivot ? s * pivot / sp : pivot + (s - sp) * (1 - pivot) / (1 - sp)
        return x + amount * (s - xc)
    }

    /// `lut`: 3 x 256 in B, G, R order (as in the plan). Returns the same layout.
    public static func adjust(_ lut: [[Double]], _ o: Overrides) -> [[Double]] {
        let s = o.strength ?? 1
        let e = o.exposure ?? 0, c = o.contrast ?? 0
        let w = o.warmth ?? 0, t = o.tint ?? 0
        let gammas = [1 + 0.2 * w + 0.1 * t, 1 + 0.2 * t, 1 - 0.2 * w + 0.1 * t].map { min(max($0, 0.5), 2) }
        return (0 ..< 3).map { ch in
            (0 ..< 256).map { i in
                var v = lut[ch][i]
                if s != 1 { v = s * v + (1 - s) * Double(i) / 255 }
                v = max(v, 0)
                v = light(v, o)
                if e != 0 { v = pow(v, pow(2, -0.65 * e)) }
                v = tones(v, o)
                if c > 0 { v = sCurve(v, amount: min(c, 1), pivot: 0.45) }
                else if c < 0 { v = 0.45 + (v - 0.45) * (1 + 0.5 * c) }
                if w != 0 || t != 0 { v = pow(min(max(v, 0), 1), gammas[ch]) }
                // curves last: all channels, then this one (the LUT is B, G, R)
                if let cv = o.curves {
                    if let p = cv["rgb"] { v = ToneCurve.apply(p, v) }
                    if let p = cv[["b", "g", "r"][ch]] { v = ToneCurve.apply(p, v) }
                }
                return v
            }
        }
    }

    /// Black point, before exposure: + crushes up to 10% of the darkest tones to black, - lifts black.
    static func light(_ v: Double, _ o: Overrides) -> Double {
        guard let b = o.blackPoint, b != 0 else { return v }
        let bp = 0.1 * b
        return max((v - bp) / (1 - bp), 0)
    }

    /// Brilliance, highlights, shadows and brightness: smooth curves that keep black and white
    /// where they are and never fold over (each moves its tones by up to about 0.15).
    static func tones(_ v: Double, _ o: Overrides) -> Double {
        let br = o.brilliance ?? 0, h = o.highlights ?? 0, s = o.shadows ?? 0, b = o.brightness ?? 0
        guard br != 0 || h != 0 || s != 0 || b != 0 else { return v }
        let x = min(max(v, 0), 1)
        let low = x * (1 - x) * (1 - x)   // peaks at 1/3: the shadows
        let high = x * x * (1 - x)        // peaks at 2/3: the highlights
        let mid = x * (1 - x)             // peaks at 1/2
        // brilliance: shadows up, highlights down (more detail at both ends), as a global curve
        let d = s * low + h * high + br * (0.7 * low - 0.5 * high) + b * 0.6 * mid
        return v + d
    }

    /// Texture data for the GPU: 256 RGBA float texels (R, G, B, 1).
    public static func texels(_ lut: [[Double]]) -> [Float] {
        var out = [Float](repeating: 1, count: 256 * 4)
        for i in 0 ..< 256 {
            out[4 * i] = Float(lut[2][i])
            out[4 * i + 1] = Float(lut[1][i])
            out[4 * i + 2] = Float(lut[0][i])
        }
        return out
    }

    public static let identity: [[Double]] = Array(repeating: (0 ..< 256).map { Double($0) / 255 }, count: 3)
}

/// A tone curve through points (x, y in 0...1), as in Photos' Curves: smooth, never folding over
/// (monotone cubic interpolation), flat beyond its first and last points.
public enum ToneCurve {
    public static let identity: [[Double]] = [[0, 0], [1, 1]]

    public static func isIdentity(_ p: [[Double]]) -> Bool {
        p.allSatisfy { $0.count == 2 && abs($0[0] - $0[1]) < 1e-6 }
    }

    /// The curve's value at `v` (values above 1, highlight headroom, keep their excess).
    public static func apply(_ points: [[Double]], _ v: Double) -> Double {
        let p = points.filter { $0.count == 2 }.sorted { $0[0] < $1[0] }
        guard p.count >= 2 else { return v }
        let excess = max(v - 1, 0)
        let x = min(max(v, 0), 1)
        if x <= p[0][0] { return p[0][1] + excess }
        if x >= p[p.count - 1][0] { return p[p.count - 1][1] + excess }
        let n = p.count
        // Fritsch-Carlson tangents
        var dk = [Double](repeating: 0, count: n - 1)
        for i in 0 ..< n - 1 { dk[i] = (p[i + 1][1] - p[i][1]) / max(p[i + 1][0] - p[i][0], 1e-9) }
        var m = [Double](repeating: 0, count: n)
        m[0] = dk[0]
        m[n - 1] = dk[n - 2]
        for i in 1 ..< n - 1 { m[i] = dk[i - 1] * dk[i] <= 0 ? 0 : (dk[i - 1] + dk[i]) / 2 }
        for i in 0 ..< n - 1 where dk[i] == 0 {
            m[i] = 0
            m[i + 1] = 0
        }
        for i in 0 ..< n - 1 where dk[i] != 0 {
            let a = m[i] / dk[i], b = m[i + 1] / dk[i]
            let r = a * a + b * b
            if r > 9 {
                let t = 3 / r.squareRoot()
                m[i] = t * a * dk[i]
                m[i + 1] = t * b * dk[i]
            }
        }
        let i = (0 ..< n - 1).last { p[$0][0] <= x } ?? 0
        let h = p[i + 1][0] - p[i][0]
        let t = (x - p[i][0]) / max(h, 1e-9)
        let t2 = t * t, t3 = t2 * t
        let y = (2 * t3 - 3 * t2 + 1) * p[i][1] + (t3 - 2 * t2 + t) * h * m[i]
            + (-2 * t3 + 3 * t2) * p[i + 1][1] + (t3 - t2) * h * m[i + 1]
        return y + excess
    }
}
