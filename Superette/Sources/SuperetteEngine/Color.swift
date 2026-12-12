import Foundation

/// Per-scene colour: the automatic curves with the manual overrides applied.
/// A port of `color.adjust` and `color._s_curve` in the Python reference.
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
                if e != 0 { v = pow(v, pow(2, -0.65 * e)) }
                if c > 0 { v = sCurve(v, amount: min(c, 1), pivot: 0.45) }
                else if c < 0 { v = 0.45 + (v - 0.45) * (1 + 0.5 * c) }
                if w != 0 || t != 0 { v = pow(min(max(v, 0), 1), gammas[ch]) }
                return v
            }
        }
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
