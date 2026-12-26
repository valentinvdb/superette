import Foundation

// Port of the former Python tool `geometry.py`: find the sprocket hole, track it
// on every frame with sub-pixel precision (the anchor that removes film
// jitter), and find the picture borders from edge profiles averaged over many
// sprocket-aligned frames, so picture content cancels out.

public struct Sprocket: Codable, Sendable, Equatable {
    public var side: String  // "left" or "right"
    public var x0: Int  // columns of the hole
    public var x1: Int
    public var height: Int  // hole height in px
    public var center: Double  // typical vertical centre
    public var threshold: Double  // fraction of the frame's peak brightness considered "hole"
}

/// Crop rectangle relative to the sprocket anchor (inner edge x, centre y).
public struct Crop: Codable, Sendable, Equatable {
    public var x: Int
    public var w: Int
    public var top: Int
    public var h: Int
    public var frameTop: Int
    public var frameBottom: Int
    public var frameLeft: Int
    public var frameRight: Int
    public var borderFound: Bool

    enum CodingKeys: String, CodingKey {
        case x, w, top, h
        case frameTop = "frame_top", frameBottom = "frame_bottom", frameLeft = "frame_left", frameRight = "frame_right"
        case borderFound = "border_found"
    }

    /// Top-left corner of the crop in scan coordinates.
    public func origin(centre cy: Double, edge ex: Double) -> (Double, Double) { (ex + Double(x), cy + Double(top)) }

    /// The crop with another safety margin inside the picture's borders (fractions of their height;
    /// the analysis leaves 0.01). Negative: past them.
    public func with(margin: Double, sides: Double) -> Crop {
        let m = pyRound(margin * Double(frameBottom - frameTop)), s = pyRound(sides * Double(frameBottom - frameTop))
        var c = self
        c.x = frameLeft + s
        c.w = (frameRight - frameLeft - 2 * s) / 2 * 2
        c.top = frameTop + m
        c.h = (frameBottom - frameTop - 2 * m) / 2 * 2
        return c
    }

    /// How far (left, right) the crop reaches into the sprocket hole, or closer than `gap` to it:
    /// even numbers, so that the width stays even without these columns.
    func intoHole(side: String, gap: Int = 10) -> (left: Int, right: Int) {
        let d = max(side == "left" ? gap - x : x + w + gap, 0)
        let even = (d + 1) / 2 * 2
        return side == "left" ? (even, 0) : (0, even)
    }
}

// MARK: - numpy-compatible helpers

/// numpy.percentile (linear interpolation) of values given as a 256-bin histogram.
func percentile(histogram: [Int], _ pct: Double) -> Double {
    let n = histogram.reduce(0, +)
    guard n > 0 else { return 0 }
    let pos = pct / 100 * Double(n - 1)
    let lo = Int(pos.rounded(.down)), frac = pos - Double(lo)
    func value(at k: Int) -> Double {
        var c = 0
        for (v, cnt) in histogram.enumerated() {
            c += cnt
            if c > k { return Double(v) }
        }
        return 255
    }
    let a = value(at: lo)
    return frac > 0 ? a + frac * (value(at: min(lo + 1, n - 1)) - a) : a
}

/// numpy.median.
func median(_ v: [Double]) -> Double {
    guard !v.isEmpty else { return .nan }
    let s = v.sorted(), n = s.count
    return n % 2 == 1 ? s[n / 2] : (s[n / 2 - 1] + s[n / 2]) / 2
}

/// Half-open runs [a, b) where `mask` is true.
func runs(_ mask: [Bool]) -> [(Int, Int)] {
    var out: [(Int, Int)] = []
    var start: Int?
    for (i, m) in mask.enumerated() {
        if m, start == nil { start = i }
        if !m, let s = start { out.append((s, i)); start = nil }
    }
    if let s = start { out.append((s, mask.count)) }
    return out
}

/// numpy.gradient (central differences, one-sided at the ends).
func gradient(_ v: [Double]) -> [Double] {
    let n = v.count
    guard n > 1 else { return [Double](repeating: 0, count: n) }
    var g = [Double](repeating: 0, count: n)
    g[0] = v[1] - v[0]
    g[n - 1] = v[n - 1] - v[n - 2]
    for i in 1 ..< n - 1 { g[i] = (v[i + 1] - v[i - 1]) / 2 }
    return g
}

/// Python's round(): half to even.
func pyRound(_ x: Double) -> Int { Int(x.rounded(.toNearestOrEven)) }

/// OpenCV BORDER_REFLECT_101 index.
@inline(__always) func reflect101(_ i: Int, _ n: Int) -> Int {
    var i = i
    while i < 0 || i >= n { i = i < 0 ? -i : 2 * n - 2 - i }
    return i
}

/// Sub-pixel position of a dark->bright (rising) or bright->dark edge in profile[a..<b].
func subpixelEdge(_ profile: [Double], _ a: Int, _ b: Int, rising: Bool) -> Double {
    let a = max(a, 0), b = min(b, profile.count)
    guard b > a else { return Double(a + b) / 2 }
    let seg = profile[a ..< b]
    let lo = seg.min()!, hi = seg.max()!
    if hi - lo < 1e-6 { return Double(a + b) / 2 }
    let s = seg.reduce(0) { $0 + ($1 - lo) / (hi - lo) }
    return rising ? Double(b) - s : Double(a) + s
}

// MARK: - sprocket

public enum GeometryError: Error, LocalizedError {
    case noSprocket, noSprocketHeight
    public var errorDescription: String? {
        switch self {
        case .noSprocket: "Could not find a sprocket hole near the left or right edge"
        case .noSprocketHeight: "Sprocket hole found but its height could not be measured"
        }
    }
}

public func findSprocket(_ frames: [ScanImage]) throws -> Sprocket {
    let w = frames[0].width, h = frames[0].height
    let zone = Int(Double(w) * 0.15)
    let thr = 0.9
    // per frame: the hole mask (brightest channel >= 90% of the frame's bright reference;
    // normalised per frame because scanners often white-balance per scene)
    var masks: [[Bool]] = []
    for f in frames {
        var hist = [Int](repeating: 0, count: 256)
        for y in 0 ..< h {
            for x in 0 ..< zone { hist[Int(f.maxChannel(x, y))] += 1 }
            for x in w - zone ..< w { hist[Int(f.maxChannel(x, y))] += 1 }
        }
        let ref = Float(max(percentile(histogram: hist, 99.5), 1))
        var m = [Bool](repeating: false, count: w * h)
        for y in 0 ..< h {
            for x in 0 ..< w { m[y * w + x] = Float(f.maxChannel(x, y)) / ref >= Float(thr) }
        }
        masks.append(m)
    }
    let midA = Int(Double(h) * 0.3), midB = Int(Double(h) * 0.7)
    var colfrac = [Double](repeating: 0, count: w)
    for x in 0 ..< w {
        let per = masks.map { m in Double((midA ..< midB).reduce(0) { $0 + (m[$1 * w + x] ? 1 : 0) }) / Double(midB - midA) }
        colfrac[x] = median(per)
    }

    // Candidates: bright columns near an edge. A bright wall or dress in the picture can look like
    // that too, so what counts first is behaving like a hole: one clean run of the same height at the
    // same place in as many frames as possible.
    var best: (steady: Double, score: Double, sprocket: Sprocket)?
    var candidates = false
    for (side, lo, hi) in [("left", 0, zone), ("right", w - zone, w)] {
        let sl = Array(colfrac[lo ..< hi])
        for (a, b) in runs(sl.map { $0 > 0.3 }) {
            guard Double(b - a) >= 0.004 * Double(w), Double(b - a) <= 0.1 * Double(w) else { continue }
            candidates = true
            let (x0, x1) = (a + lo, b + lo)
            // vertical size and position from frames where the hole is one clean run
            let ia = x0 + (x1 - x0) / 4, ib = x1 - (x1 - x0) / 4
            var heights: [Double] = [], centers: [Double] = []
            for m in masks {
                let prof = (0 ..< h).map { y in Double((ia ..< ib).reduce(0) { $0 + (m[y * w + $1] ? 1 : 0) }) / Double(ib - ia) > 0.8 }
                let rs = runs(prof).filter { 0.1 * Double(h) < Double($0.1 - $0.0) && Double($0.1 - $0.0) < 0.45 * Double(h) }
                if rs.count == 1 {
                    heights.append(Double(rs[0].1 - rs[0].0))
                    centers.append(Double(rs[0].0 + rs[0].1) / 2)
                }
            }
            guard heights.count >= 3 else { continue }
            let mh = median(heights), mc = median(centers)
            let same = zip(heights, centers).filter { abs($0 - mh) < 0.02 * Double(h) && abs($1 - mc) < 0.08 * Double(h) }.count
            let steady = Double(same) / Double(masks.count), score = sl[a ..< b].reduce(0, +)
            if best == nil || (steady, score) > (best!.steady, best!.score) {
                best = (steady, score, Sprocket(side: side, x0: x0, x1: x1, height: Int(mh), center: mc, threshold: thr))
            }
        }
    }
    guard let best else { throw candidates ? GeometryError.noSprocketHeight : GeometryError.noSprocket }
    return best.sprocket
}

/// Per-frame sprocket position: box matched filter, then sub-pixel edges.
public struct SprocketTracker {
    let spr: Sprocket
    let c0: Int, c1: Int  // hole columns used for the vertical profile
    let search: Int
    let h: Int, w: Int
    let edgeX: Int
    let xwin: Int

    public init(_ spr: Sprocket, height: Int, width: Int) {
        self.spr = spr
        let q = (spr.x1 - spr.x0) / 4
        c0 = spr.x0 + q
        c1 = spr.x1 - q
        search = Int(Double(height) * 0.08)
        h = height
        w = width
        edgeX = spr.side == "left" ? spr.x1 : spr.x0
        xwin = max(12, (spr.x1 - spr.x0) / 2)
    }

    /// One frame's reading. `edges`: sharp top or bottom edges that could be the hole's (bright picture
    /// touching it can hide one of them).
    public struct Reading: Sendable {
        public var centre: Double
        public var edge: Double  // inner edge x
        public var confidence: Double  // 0...1; around 0.5 only one edge is visible
        public var height: Double
        public var edges: [Edge] = []

        public struct Edge: Sendable {
            public var y: Double
            public var isTop: Bool
            public var edge: Double
        }
    }

    public func locate(_ f: ScanImage) -> Reading {
        let nc = c1 - c0
        var hist = [Int](repeating: 0, count: 256)
        var strip = [UInt8](repeating: 0, count: h * nc)
        for y in 0 ..< h {
            for j in 0 ..< nc {
                let v = f.maxChannel(c0 + j, y)
                strip[y * nc + j] = v
                hist[Int(v)] += 1
            }
        }
        let peak = max(percentile(histogram: hist, 99.5), 1)
        let cut = peak * spr.threshold
        var cs = [Double](repeating: 0, count: h + 1)
        var rows = [Double](repeating: 0, count: h)
        for y in 0 ..< h {
            var bright = 0, sum = 0
            for j in 0 ..< nc {
                let v = strip[y * nc + j]
                if Double(v) >= cut { bright += 1 }
                sum += Int(v)
            }
            cs[y + 1] = cs[y] + Double(bright) / Double(nc)
            rows[y] = Double(sum) / Double(nc) / peak
        }
        let H0 = spr.height
        var best = (score: -1.0, y: Int(spr.center - Double(H0) / 2), H: H0)
        let m = max(H0 / 6, 4)
        for H in stride(from: H0 - 8, through: H0 + 8, by: 2) {
            let lo = max(Int(spr.center - Double(H) / 2 - Double(search)), m)
            let hi = min(Int(spr.center - Double(H) / 2 + Double(search)), h - H - m)
            guard hi > lo else { continue }
            var bs = -Double.infinity, by = lo
            for y in lo ..< hi {
                let inside = (cs[y + H] - cs[y]) / Double(H)
                let above = (cs[y] - cs[y - m]) / Double(m)
                let below = (cs[y + H + m] - cs[y + H]) / Double(m)
                let s = inside - 0.5 * (above + below)
                if s > bs { bs = s; by = y }
            }
            if bs > best.score { best = (bs, by, H) }
        }
        let (conf, y0, H) = best
        let e = 6
        let top = subpixelEdge(rows, y0 - e, y0 + e, rising: true)
        let bot = subpixelEdge(rows, y0 + H - e, y0 + H + e, rising: false)
        let cy = (top + bot) / 2

        /// Inner edge of the hole, from the rows around its centre.
        func innerEdge(_ cy: Double, _ H: Int) -> Double {
            let r0 = max(Int(cy - Double(H) * 0.3), 0), r1 = max(Int(cy + Double(H) * 0.3), 1)
            let a = max(edgeX - xwin, 0), b = min(edgeX + xwin, w)
            var cols = [Double](repeating: 0, count: b - a)
            for x in a ..< b {
                var s = 0
                for y in r0 ..< min(r1, h) { s += Int(f.maxChannel(x, y)) }
                cols[x - a] = Double(s) / Double(max(min(r1, h) - r0, 1)) / peak
            }
            return Double(a) + subpixelEdge(cols, 0, cols.count, rising: spr.side == "right")
        }

        var reading = Reading(centre: cy, edge: innerEdge(cy, H), confidence: conf, height: bot - top)
        do {
            // single edges: dark on one side, bright all the way across a hole's height on the other
            let k = max(H0 / 12, 4), gap = 3
            for isTop in [true, false] {
                let mid = Int(spr.center) + (isTop ? -H0 / 2 : H0 / 2)
                var peakAt: (score: Double, y: Int)?
                func keep() {
                    guard let p = peakAt else { return }
                    let y = subpixelEdge(rows, p.y - e, p.y + e, rising: isTop)
                    let c = y + Double(isTop ? H0 : -H0) / 2
                    reading.edges.append(.init(y: y, isTop: isTop, edge: innerEdge(c, H0)))
                    peakAt = nil
                }
                for y in max(mid - search, k + gap) ..< min(mid + search, h - k - gap) {
                    let a = (cs[y - gap] - cs[y - gap - k]) / Double(k), b = (cs[y + gap + k] - cs[y + gap]) / Double(k)
                    let from = isTop ? y + gap : max(y - H0 + 8, 0), to = isTop ? min(y + H0 - 8, h) : y - gap
                    let inside = (cs[to] - cs[from]) / Double(max(to - from, 1))
                    let score = isTop ? b - a : a - b
                    if score > 0.7, inside > 0.85 {
                        if score > (peakAt?.score ?? 0) { peakAt = (score, y) }
                    } else {
                        keep()
                    }
                }
                keep()
            }
        }
        return reading
    }

    /// From this confidence both edges of the hole are clearly visible.
    static let sure = 0.8

    /// The hole's track over the film. Where bright picture touches the hole, the best match can slide along it:
    /// the edges nearest to where the sure frames around put the hole count instead, and one is enough.
    /// The hole looks taller where it glows (dark scenes), so its height is followed too.
    static func resolve(_ readings: [Reading], reach: Double = 45) -> (centers: [Double], edges: [Double], valid: [Bool]) {
        var ys = readings.map(\.centre), xs = readings.map(\.edge), valid = readings.map { $0.confidence >= 0.5 }
        var sureFrames = readings.map { $0.confidence >= sure }
        guard sureFrames.filter({ $0 }).count > 5 else { return (ys, xs, valid) }
        let H = median(readings.indices.filter { sureFrames[$0] }.map { readings[$0].height })
        let expected = cleanTrack(ys, valid: &sureFrames, maxDev: 25)

        /// The top and bottom edge that go together as a hole where it is expected.
        func pair(_ i: Int, _ heights: ClosedRange<Double>) -> (t: Reading.Edge, b: Reading.Edge)? {
            var best: (d: Double, t: Reading.Edge, b: Reading.Edge)?
            for t in readings[i].edges where t.isTop {
                for b in readings[i].edges where !b.isTop && heights.contains(b.y - t.y) {
                    let d = abs((t.y + b.y) / 2 - expected[i])
                    if d < (best?.d ?? reach) { best = (d, t, b) }
                }
            }
            return best.map { ($0.t, $0.b) }
        }
        // the hole's height around each frame: running median over the frames that show both edges
        let seen = readings.indices.compactMap { i in pair(i, H - 10 ... H * 1.14).map { (i, $0.b.y - $0.t.y) } }
        var height = [Double](repeating: H, count: readings.count)
        if seen.count > 20 {
            let k = 40
            let smooth = seen.indices.map { j in median(seen[max(j - k, 0) ... min(j + k, seen.count - 1)].map(\.1)) }
            var j = 0
            for i in height.indices {
                while j + 1 < seen.count, abs(seen[j + 1].0 - i) <= abs(seen[j].0 - i) { j += 1 }
                height[i] = smooth[j]
            }
        }

        for i in readings.indices {
            let r = readings[i], h = height[i]
            if let p = pair(i, h - 10 ... h + 10) {
                (ys[i], xs[i], valid[i]) = ((p.t.y + p.b.y) / 2, (p.t.edge + p.b.edge) / 2, true)
                continue
            }
            if r.confidence >= sure { continue }
            let one = r.edges.map { (y: $0.y + ($0.isTop ? h : -h) / 2, x: $0.edge) }
                .min { abs($0.y - expected[i]) < abs($1.y - expected[i]) }
            if let one, abs(one.y - expected[i]) < reach {
                (ys[i], xs[i], valid[i]) = (one.y, one.x, true)
            } else {
                valid[i] = valid[i] && abs(r.centre - expected[i]) < reach
            }
        }
        return (ys, xs, valid)
    }
}

/// Replace unreliable or outlying detections by interpolation. Updates `valid`.
public func cleanTrack(_ values: [Double], valid: inout [Bool], maxDev: Double) -> [Double] {
    let n = values.count
    if valid.filter({ $0 }).count > 5 {
        let idx = valid.indices.filter { valid[$0] }
        let vals = idx.map { values[$0] }
        let k = 7
        for (j, i) in idx.enumerated() {
            let window = (j - k ... j + k).map { vals[min(max($0, 0), vals.count - 1)] }
            if abs(vals[j] - median(window)) > maxDev { valid[i] = false }
        }
    }
    let idx = valid.indices.filter { valid[$0] }
    guard !idx.isEmpty else { return [Double](repeating: median(values), count: n) }
    // numpy.interp: linear between valid points, constant beyond the ends
    var out = [Double](repeating: 0, count: n)
    var j = 0
    for i in 0 ..< n {
        if i <= idx[0] { out[i] = values[idx[0]]; continue }
        if i >= idx[idx.count - 1] { out[i] = values[idx[idx.count - 1]]; continue }
        while idx[j + 1] < i { j += 1 }
        let a = idx[j], b = idx[j + 1]
        out[i] = values[a] + (values[b] - values[a]) * Double(i - a) / Double(b - a)
    }
    return out
}

/// Averages anchor-aligned row and column gradient profiles over many frames.
public final class EdgeAccumulator {
    let h: Int, w: Int, spr: Sprocket
    var rows: [Double], rcount: [Double], cols: [Double], ccount: [Double]
    var n = 0
    static let kernel: [Double] = [1, 4, 6, 4, 1].map { $0 / 16 }  // OpenCV's 5-tap Gaussian (sigma 0)

    public init(height: Int, width: Int, sprocket: Sprocket) {
        h = height
        w = width
        spr = sprocket
        rows = [Double](repeating: 0, count: 2 * h)
        rcount = rows
        cols = [Double](repeating: 0, count: 2 * w)
        ccount = cols
    }

    /// Equivalent to blurring the grey frame (5x5 Gaussian) and averaging rows
    /// and columns, computed on the averages: the blur is separable and linear.
    public func add(_ f: ScanImage, centre cy: Double, edge ex: Double) {
        let k = Self.kernel
        let a = Int(Double(w) * 0.15), b = Int(Double(w) * 0.85)
        // rows to average for the column profile: away from the sprocket hole
        var keep = [Bool](repeating: true, count: h)
        for y in 0 ..< Int(Double(h) * 0.1) { keep[y] = false }
        for y in Int(Double(h) * 0.9) ..< h { keep[y] = false }
        let s0 = max(Int(cy - Double(spr.height) * 0.8), 0), s1 = min(Int(cy + Double(spr.height) * 0.8), h)
        if s1 > s0 { for y in s0 ..< s1 { keep[y] = false } }
        let nkeep = Double(keep.filter { $0 }.count)
        // weight of each source row in the vertically blurred average over `keep`
        var rowWeight = [Double](repeating: 0, count: h)
        for y in 0 ..< h where keep[y] {
            for j in -2 ... 2 { rowWeight[reflect101(y + j, h)] += k[j + 2] }
        }
        var rawRows = [Double](repeating: 0, count: h)  // horizontal blur, averaged over columns a..<b
        var colSum = [Double](repeating: 0, count: w)  // vertically weighted column sums
        var line = [Int](repeating: 0, count: w)
        for y in 0 ..< h {
            for x in 0 ..< w { line[x] = f.gray(x, y) }
            var s = 0.0
            for j in -2 ... 2 {
                var t = 0
                for x in a + j ..< b + j { t += line[x] }
                s += k[j + 2] * Double(t)
            }
            rawRows[y] = s / Double(b - a)
            let rw = rowWeight[y]
            if rw != 0 { for x in 0 ..< w { colSum[x] += rw * Double(line[x]) } }
        }
        let r = (0 ..< h).map { y in (-2 ... 2).reduce(0.0) { $0 + k[$1 + 2] * rawRows[reflect101(y + $1, h)] } }
        var off = pyRound(Double(h) - cy)
        for (y, g) in gradient(r).enumerated() {
            rows[off + y] += abs(g)
            rcount[off + y] += 1
        }
        let c = (0 ..< w).map { x in (-2 ... 2).reduce(0.0) { $0 + k[$1 + 2] * colSum[reflect101(x + $1, w)] } / nkeep }
        var gc = gradient(c).map(abs)
        for i in 0 ..< 3 { gc[i] = 0; gc[w - 1 - i] = 0 }  // scan boundary
        off = pyRound(Double(w) - ex)
        for (x, g) in gc.enumerated() {
            cols[off + x] += g
            ccount[off + x] += 1
        }
        n += 1
    }

    func peak(_ prof: [Double], _ base: Double, _ lo: Int, _ hi: Int, _ center: Int) -> Int? {
        let a = max(center + lo, 0), b = min(center + hi, prof.count)
        guard b > a else { return nil }
        var k = a
        for i in a ..< b where prof[i] > prof[k] { k = i }
        return prof[k] > 3 * base ? lo + (k - a) : nil
    }

    public func crop(margin: Double = 0.01, includeSprocket: Bool = true) -> Crop {
        let N = Double(n)
        var prof = zip(rows, rcount).map { $0 / max($1, 1) }
        for i in prof.indices where rcount[i] < 0.5 * N { prof[i] = 0 }
        let base = median(prof.filter { $0 > 0 })
        var top = peak(prof, base, Int(-0.6 * Double(h)), Int(-0.25 * Double(h)), h)
        var bottom = peak(prof, base, Int(0.25 * Double(h)), Int(0.6 * Double(h)), h)
        let found = top != nil && bottom != nil
        let ok = rcount.indices.filter { rcount[$0] >= 0.95 * N }.map { $0 - h }
        if top == nil { top = ok.min() }
        if bottom == nil { bottom = ok.max() }

        var cprof = zip(cols, ccount).map { $0 / max($1, 1) }
        let cok = ccount.indices.filter { ccount[$0] >= 0.95 * N }.map { $0 - w }
        for i in cprof.indices where ccount[i] < 0.95 * N { cprof[i] = 0 }
        let cbase = median(cprof.filter { $0 > 0 })
        let zone = Int(Double(w) * 0.12)
        let loX = cok.min()!, hiX = cok.max()!
        var left: Int, right: Int
        if spr.side == "left" {
            // picture may continue past the sprocket hole to the scan edge
            left = peak(cprof, cbase, loX, loX + zone, w) ?? loX
            if !includeSprocket { left = max(left, 0) }
            right = peak(cprof, cbase, hiX - zone, hiX + 1, w) ?? hiX
        } else {
            right = peak(cprof, cbase, hiX - zone, hiX + 1, w) ?? hiX
            if !includeSprocket { right = min(right, 0) }
            left = peak(cprof, cbase, loX, loX + zone, w) ?? loX
        }
        let m = pyRound(margin * Double(bottom! - top!))
        let x = left + m, x2 = right - m, y = top! + m, y2 = bottom! - m
        return Crop(x: x, w: (x2 - x) / 2 * 2, top: y, h: (y2 - y) / 2 * 2, frameTop: top!, frameBottom: bottom!,
                    frameLeft: left, frameRight: right, borderFound: found)
    }
}

// MARK: - pass 1

public struct GeometryResult: Codable, Sendable {
    public var sprocket: Sprocket
    public var crop: Crop
    public var centers: [Double]
    public var edges: [Double]
    public var valid: [Bool]
}

/// Pass 1 of the analysis: sprocket, per-frame anchor, crop. Reads every frame once.
public func analyseGeometry(_ source: FrameSource, converter: ScanConverter,
                            progress: (Int, Int) -> Void = { _, _ in }) throws -> GeometryResult {
    let total = source.frameCount
    // 40 frames spread over the film, as `sample_frames` in Python
    let picks = (0 ..< 40).map { Int(Double(total) * 0.02 + Double($0) * (Double(total) * 0.96) / 39) }
    var samples: [ScanImage] = []
    for i in picks { if let pb = try source.frame(i) { samples.append(try converter.convert(pb)) } }
    guard !samples.isEmpty else { throw EngineError("can't read frames from \(source.url.lastPathComponent)") }
    let spr = try findSprocket(samples)
    samples.removeAll()

    let tracker = SprocketTracker(spr, height: source.height, width: source.width)
    let acc = EdgeAccumulator(height: source.height, width: source.width, sprocket: spr)
    var readings: [SprocketTracker.Reading] = []
    let reader = try source.reader(from: 0)
    while let (i, pb) = reader.next() {
        if Task.isCancelled { throw CancellationError() }
        guard i == readings.count else { throw EngineError("frame \(readings.count) missing (got \(i))") }
        let img = try converter.convert(pb)
        let r = tracker.locate(img)
        readings.append(r)
        if i % 3 == 0, r.confidence > 0.6 { acc.add(img, centre: r.centre, edge: r.edge) }
        progress(i + 1, total)
    }
    if let e = reader.error { throw e }
    let track = SprocketTracker.resolve(readings)
    let ys = track.centers, xs = track.edges
    var valid = track.valid
    let centers = cleanTrack(ys, valid: &valid, maxDev: 25)
    let edges = cleanTrack(xs, valid: &valid, maxDev: 10)
    return GeometryResult(sprocket: spr, crop: acc.crop(), centers: centers, edges: edges, valid: valid)
}
