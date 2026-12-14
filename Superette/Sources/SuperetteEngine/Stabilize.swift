import Foundation

// Port of the camera-path planning in the former Python tool (`stabilize.py`):
// per scene, the steadiest camera path (least acceleration) that never strays
// further from the real one than the zoom margin can hide. The difference
// between the two paths is the per-frame correction.

/// Correction per frame: shift (px) and rotation (rad).
public struct Correction: Sendable, Equatable {
    public var dx = 0.0, dy = 0.0, angle = 0.0
}

/// `stabilize.clean_motion`: (dx, dy, angle) with implausible estimates replaced
/// by the local trend (rolling median of 7), and frames without a usable estimate too.
func cleanMotion(_ motion: [[Double]], window: Int = 7, minDev: Double = 30) -> [[Double]] {
    let n = motion.count
    var m = motion.map { [$0[0], $0[1], $0[2]] }
    var bad = motion.map { $0[3] < 15 }
    if n >= 3 {
        let k = window / 2
        var med = [[Double]](repeating: [0, 0], count: n)
        for i in 0 ..< n {
            for c in 0 ..< 2 {
                // edge-padded window
                let w = (i - k ... i + k).map { m[min(max($0, 0), n - 1)][c] }
                med[i][c] = median(w)
            }
        }
        for i in 0 ..< n {
            for c in 0 ..< 2 where abs(m[i][c] - med[i][c]) > max(minDev, 0.35 * abs(med[i][c])) { bad[i] = true }
        }
        for i in 0 ..< n where bad[i] { m[i][0] = med[i][0]; m[i][1] = med[i][1] }
    } else {
        for i in 0 ..< n where bad[i] { m[i][0] = 0; m[i][1] = 0 }
    }
    for i in 0 ..< n where bad[i] { m[i][2] = 0 }
    return m
}

/// Cholesky factor of a symmetric positive-definite pentadiagonal matrix
/// (diagonal d, first and second off-diagonals e, f).
struct BandedCholesky {
    var l0: [Double], l1: [Double], l2: [Double]  // L[i][i], L[i][i-1], L[i][i-2]

    init(diag d: [Double], off1 e: [Double], off2 f: [Double]) {
        let n = d.count
        l0 = [Double](repeating: 0, count: n)
        l1 = l0
        l2 = l0
        for i in 0 ..< n {
            if i >= 2 { l2[i] = f[i - 2] / l0[i - 2] }
            if i >= 1 { l1[i] = (e[i - 1] - (i >= 2 ? l2[i] * l1[i - 1] : 0)) / l0[i - 1] }
            l0[i] = (d[i] - l1[i] * l1[i] - l2[i] * l2[i]).squareRoot()
        }
    }

    func solve(_ b: [Double]) -> [Double] {
        let n = b.count
        var y = b
        for i in 0 ..< n {
            var v = y[i]
            if i >= 1 { v -= l1[i] * y[i - 1] }
            if i >= 2 { v -= l2[i] * y[i - 2] }
            y[i] = v / l0[i]
        }
        for i in stride(from: n - 1, through: 0, by: -1) {
            var v = y[i]
            if i + 1 < n { v -= l1[i + 1] * y[i + 1] }
            if i + 2 < n { v -= l2[i + 2] * y[i + 2] }
            y[i] = v / l0[i]
        }
        return y
    }
}

/// Correction c (lo <= c <= hi) so that the path t + c has minimal acceleration:
/// minimises 0.5|c|^2 + 0.5 lam |D2(t + c)|^2 with box constraints, by ADMM.
/// lam = strength^4, so `strength` acts like a smoothing width in frames.
func smoothInCorridor(_ t: [Double], lo: [Double], hi: [Double], strength: Double, iterations: Int = 500) -> [Double] {
    let n = t.count
    guard n >= 5, strength > 0 else { return [Double](repeating: 0, count: n) }
    let lam = pow(strength, 4)
    let rho = max(3 * pow(strength, 3), 1)
    var diag = [Double](repeating: 6, count: n)
    diag[0] = 1; diag[n - 1] = 1
    diag[1] = 5; diag[n - 2] = 5
    var off1 = [Double](repeating: -4, count: n - 1)
    off1[0] = -2; off1[n - 2] = -2
    let off2 = [Double](repeating: 1, count: n - 2)
    let chol = BandedCholesky(diag: diag.map { 1 + rho + lam * $0 }, off1: off1.map { lam * $0 }, off2: off2.map { lam * $0 })
    var base = [Double](repeating: 0, count: n)
    for i in 0 ..< n - 2 {
        let d = t[i + 2] - 2 * t[i + 1] + t[i]
        base[i] += d
        base[i + 1] -= 2 * d
        base[i + 2] += d
    }
    for i in 0 ..< n { base[i] *= -lam }
    var z = (0 ..< n).map { min(max(0, lo[$0]), hi[$0]) }
    var u = [Double](repeating: 0, count: n)
    var rhs = [Double](repeating: 0, count: n)
    for _ in 0 ..< iterations {
        for i in 0 ..< n { rhs[i] = base[i] + rho * (z[i] - u[i]) }
        let c = chol.solve(rhs)
        for i in 0 ..< n {
            z[i] = min(max(c[i] + u[i], lo[i]), hi[i])
            u[i] += c[i] - z[i]
        }
    }
    return z
}

/// Steadiest path the zoom margin `maxZoom` can hide, for one scene's cumulative trajectory.
func corridorPath(_ traj: [[Double]], strength: Double, maxZoom: Double, w: Int, h: Int, maxAngle: Double) -> [Correction] {
    let n = traj.count
    let hw = Double(w) / 2, hh = Double(h) / 2
    let ca = smoothInCorridor(traj.map { $0[2] }, lo: .init(repeating: -maxAngle, count: n), hi: .init(repeating: maxAngle, count: n), strength: strength)
    var bx = [Double](repeating: 0, count: n), by = bx
    for i in 0 ..< n {
        let c = cos(abs(ca[i])), s = sin(abs(ca[i]))
        bx[i] = max(hw - (hw * c + hh * s) / maxZoom, 0)
        by[i] = max(hh - (hw * s + hh * c) / maxZoom, 0)
    }
    let cx = smoothInCorridor(traj.map { $0[0] }, lo: bx.map { -$0 }, hi: bx, strength: strength)
    let cy = smoothInCorridor(traj.map { $0[1] }, lo: by.map { -$0 }, hi: by, strength: strength)
    return (0 ..< n).map { Correction(dx: cx[$0], dy: cy[$0], angle: ca[$0]) }
}

/// Zoom needed so a frame shifted by (cx, cy) and rotated by ca still covers w x h.
func neededZoom(_ c: Correction, w: Int, h: Int) -> Double {
    let hw = Double(w) / 2, hh = Double(h) / 2
    let co = cos(abs(c.angle)), si = sin(abs(c.angle))
    let ex = hw * co + hh * si, ey = hw * si + hh * co
    return max(ex / max(hw - abs(c.dx), 1), ey / max(hh - abs(c.dy), 1), 1)
}

/// `stabilize.plan`: corrections and zoom per frame. A scene with strength 0 is left alone.
/// With `zoomEdges` false (the default "fill" mode), zoom stays 1.
func planStabilization(motion: [[Double]], starts: [Int], w: Int, h: Int, strengths: [Double], maxZooms: [Double],
                       maxAngleDegrees: Double = 1.5, zoomEdges: Bool = false) -> ([Correction], [Double]) {
    let n = motion.count
    var corr = [Correction](repeating: Correction(), count: n)
    var zoom = [Double](repeating: 1, count: n)
    let ends = Array(starts.dropFirst()) + [n]
    // scenes are independent: solve them in parallel
    var results = [[Correction]?](repeating: nil, count: starts.count)
    results.withUnsafeMutableBufferPointer { res in
        DispatchQueue.concurrentPerform(iterations: starts.count) { k in
            let (a, b) = (starts[k], ends[k])
            guard strengths[k] > 0, b > a else { return }
            var m = cleanMotion(Array(motion[a ..< b]))
            m[0] = [0, 0, 0]  // first frame of a scene: no motion from the previous shot
            var traj = m
            for i in 1 ..< traj.count { for c in 0 ..< 3 { traj[i][c] += traj[i - 1][c] } }
            res[k] = corridorPath(traj, strength: strengths[k], maxZoom: maxZooms[k], w: w, h: h, maxAngle: maxAngleDegrees * .pi / 180)
        }
    }
    for (k, r) in results.enumerated() {
        guard let r else { continue }
        let a = starts[k]
        for (j, c) in r.enumerated() { corr[a + j] = c }
        if zoomEdges {
            let z = min(r.map { neededZoom($0, w: w, h: h) }.max() ?? 1, maxZooms[k])
            for j in r.indices { zoom[a + j] = z }
        }
    }
    return (corr, zoom)
}

/// `stabilize.matrix`: 2x3 forward matrix, scan -> output (crop at origin, correction, zoom), row-major.
func stabilizationMatrix(origin: (Double, Double), w: Int, h: Int, correction c: Correction, zoom: Double) -> [Double] {
    let cx = (Double(w) - 1) / 2, cy = (Double(h) - 1) / 2
    let co = cos(c.angle), si = sin(c.angle)
    let a = [zoom * co, -zoom * si, zoom * si, zoom * co]
    let px = origin.0 + cx, py = origin.1 + cy
    let bx = cx + zoom * c.dx - (a[0] * px + a[1] * py)
    let by = cy + zoom * c.dy - (a[2] * px + a[3] * py)
    return [a[0], a[1], bx, a[2], a[3], by]
}

/// numpy's default (linear) percentile.
func npPercentile(_ v: [Double], _ p: Double) -> Double {
    npPercentiles(v, [p])[0]
}

func npPercentiles(_ v: [Double], _ ps: [Double]) -> [Double] {
    guard !v.isEmpty else { return ps.map { _ in .nan } }
    let s = v.sorted()
    return ps.map { p in
        let x = p / 100 * Double(s.count - 1)
        let i = Int(x.rounded(.down)), f = x - Double(i)
        return i + 1 < s.count ? s[i] + f * (s[i + 1] - s[i]) : s[i]
    }
}

/// `stabilize.edge_trim`: per-side trim (px) covering `pct`% of the frames' shifts, at most `cap` of the size.
func edgeTrim(_ corr: [Correction], w: Int, h: Int, pct: Double = 98, cap: Double = 0.05) -> FilmPlan.Trim {
    func depth(_ f: (Correction) -> Double) -> Int { Int(npPercentile(corr.map(f), pct).rounded(.up)) }
    func rx(_ c: Correction) -> Double { abs(c.angle) * Double(h) / 4 }
    func ry(_ c: Correction) -> Double { abs(c.angle) * Double(w) / 4 }
    let lx = cap * Double(w), ly = cap * Double(h)
    return FilmPlan.Trim(
        left: Int(min(Double(depth { max($0.dx, 0) + rx($0) }), lx)),
        right: Int(min(Double(depth { max(-$0.dx, 0) + rx($0) }), lx)),
        top: Int(min(Double(depth { max($0.dy, 0) + ry($0) }), ly)),
        bottom: Int(min(Double(depth { max(-$0.dy, 0) + ry($0) }), ly)))
}
