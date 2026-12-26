import Foundation

// Ported from the former Python tool's `analyse` + `make_plan` +
// `write_plan`: from a scan to the plan the app renders from.

/// Everything measured on a scan (both analysis passes). Saved as one binary
/// file: magic, JSON header length, JSON header, histograms (Int32, n x 3 x 256,
/// B G R), thumbnails (UInt8, n x h x w x 3, BGR).
public struct FilmAnalysis: Sendable {
    public struct Header: Codable, Sendable {
        public var version: Int
        public var key: Key
        public var geometry: GeometryResult
        public var diff: [Double]
        public var motion: [[Double]]  // dx, dy, angle, quality
        public var thumbSize: [Int]  // w, h
        public var scanSize: [Int]
        public var sourceFrames: Int
    }

    /// Identifies the scan the analysis was made from.
    public struct Key: Codable, Sendable, Equatable {
        public var size: Int64
        public var modified: Double

        public init(scan url: URL) throws {
            let a = try FileManager.default.attributesOfItem(atPath: url.path)
            size = (a[.size] as? NSNumber)?.int64Value ?? 0
            modified = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        }
    }

    /// Analyses made by older versions are made again. 2: the hole isn't mistaken for bright picture on the
    /// other side; 3: nor drawn away by bright picture touching it.
    public static let version = 3
    public var header: Header
    public var hists: [Int32]
    public var thumbs: [UInt8]

    public var frames: Int { header.diff.count }

    public init(header: Header, hists: [Int32], thumbs: [UInt8]) {
        self.header = header
        self.hists = hists
        self.thumbs = thumbs
    }

    static let magic = Data("SPRANLS1".utf8)

    public func save(_ url: URL) throws {
        let json = try JSONEncoder().encode(header)
        var d = FilmAnalysis.magic
        var len = UInt64(json.count).littleEndian
        d.append(Data(bytes: &len, count: 8))
        d.append(json)
        hists.withUnsafeBytes { d.append(contentsOf: $0) }
        d.append(contentsOf: thumbs)
        try d.write(to: url, options: .atomic)
    }

    /// Only the header (cheap): which scan the analysis was made from, and its size.
    public static func header(_ url: URL) -> Header? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let first = try? h.read(upToCount: 16), first.count == 16, first.prefix(8) == magic else { return nil }
        let len = Int(first.subdata(in: 8 ..< 16).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian)
        guard len < 64 << 20, let json = try? h.read(upToCount: len), json.count == len else { return nil }
        return try? JSONDecoder().decode(Header.self, from: json)
    }

    public static func load(_ url: URL) throws -> FilmAnalysis {
        let d = try Data(contentsOf: url, options: .mappedIfSafe)
        guard d.count > 16, d.prefix(8) == magic else { throw EngineError("\(url.lastPathComponent): not a Superette analysis") }
        let len = Int(d.subdata(in: 8 ..< 16).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }.littleEndian)
        let header = try JSONDecoder().decode(Header.self, from: d.subdata(in: 16 ..< 16 + len))
        let n = header.diff.count
        let hb = n * 3 * 256 * 4, tb = n * header.thumbSize[0] * header.thumbSize[1] * 3
        guard header.version == version, d.count == 16 + len + hb + tb, header.motion.count == n,
              header.geometry.centers.count == n else { throw EngineError("\(url.lastPathComponent): inconsistent analysis") }
        var hists = [Int32](repeating: 0, count: n * 768)
        hists.withUnsafeMutableBytes { _ = d.copyBytes(to: $0, from: 16 + len ..< 16 + len + hb) }
        let thumbs = [UInt8](d.subdata(in: 16 + len + hb ..< d.count))
        return FilmAnalysis(header: header, hists: hists, thumbs: thumbs)
    }

    /// Runs both analysis passes on a scan. progress: (fraction 0...1, phase description).
    public static func run(scan url: URL, progress: @escaping (Double, String) -> Void = { _, _ in }) async throws -> FilmAnalysis {
        let key = try Key(scan: url)
        let source = try await FrameSource(url: url)
        let converter = try ScanConverter()
        // pass 1 is about 2.5x as fast as pass 2
        let g = try analyseGeometry(source, converter: converter) { done, total in
            progress(0.28 * Double(done) / Double(max(total, 1)), "Finding the sprocket holes and picture borders")
        }
        try Task.checkCancellation()
        let st = try analyseStatistics(source, converter: converter, geometry: g) { done, total in
            progress(0.28 + 0.72 * Double(done) / Double(max(total, 1)), "Measuring scenes, colour and camera motion")
        }
        let header = Header(version: version, key: key, geometry: g, diff: st.diff, motion: st.motion, thumbSize: st.thumbSize,
                            scanSize: [source.width, source.height], sourceFrames: source.frameCount)
        return FilmAnalysis(header: header, hists: st.hists.flatMap { $0.flatMap { $0 } }, thumbs: st.thumbs.flatMap { $0 })
    }
}

/// Settings of the automatic result (the former Python tool's command-line defaults).
public struct PlanSettings: Sendable {
    public var fps = 18.0
    public var minScene = 10, cutRatio = 3.0, cutMin = 6.0
    /// Below this difference between the pictures either side of a cut, it is the same shot (the camera
    /// stopped and started again on it): no cut. Measured on brightness-normalised Lab thumbnails; ordinary
    /// movement within a scene is ~2–9, a new shot ~15–30.
    public var sameShot = 12.0
    public var color = ColorParams()
    public var deshake = 30.0  // smoothing width in frames; 0 = off
    public var maxZoom = 1.03
    public var trimPercent = 98.0
    public init() {}
}

public enum PlanBuilder {
    static let stability: [String: (Double, Double)] = ["off": (0, 0), "light": (0.4, 0.5), "normal": (1, 1), "strong": (2, 1.5)]

    static let flagText: [String: String] = [
        "uncertain_white_balance": "uncertain white balance (little neutral grey/white to go by)",
        "strong_correction": "strong colour correction",
        "unstable_exposure": "brightness changes within the scene",
        "uncertain_stabilization": "camera motion hard to measure",
        "strong_shake": "strong shake: stabilization at its limit",
        "edge_fill": "many frames need edges filled from neighbours",
        "film_registration": "sprocket hole hard to track",
        "damaged_frames": "possible damaged or flash frames inside the scene",
        "clipped_highlights": "large burnt-out bright areas",
        "very_dark": "very dark scene",
    ]

    /// `scenes.blank_runs`: blank film (taped joins, leader), inclusive runs.
    public static func blankRuns(_ an: FilmAnalysis, mergeGap: Int = 2) -> [[Int]] {
        let n = an.frames, w = an.header.thumbSize[0], h = an.header.thumbSize[1]
        var blank = [Bool](repeating: false, count: n), near = blank
        for i in 0 ..< n {
            let base = i * w * h * 3
            var sum = 0.0, sum2 = 0.0, grain = 0.0, white = 0
            for y in 0 ..< h {
                for x in 0 ..< w {
                    let p = base + (y * w + x) * 3
                    let b = Float(an.thumbs[p]), g = Float(an.thumbs[p + 1]), r = Float(an.thumbs[p + 2])
                    let l = Double((b + g + r) / 3)
                    sum += l
                    sum2 += l * l
                    if min(b, g, r) > 225 { white += 1 }
                    if x > 0 {
                        let q = p - 3
                        grain += Double(abs((r - b) - (Float(an.thumbs[q + 2]) - Float(an.thumbs[q]))))
                    }
                }
            }
            let cnt = Double(w * h)
            let mean = sum / cnt, std = max(sum2 / cnt - mean * mean, 0).squareRoot()
            grain /= Double((w - 1) * h)
            blank[i] = mean > 120 && std < 10 && grain < 2.4
            let washed = Double(white) / cnt > 0.4
            near[i] = washed || (std < 16 && grain < 3.5 && mean > 60)
        }
        var runs: [[Int]] = []
        for i in 0 ..< n where blank[i] {
            if let last = runs.last, i - last[1] <= mergeGap + 1 { runs[runs.count - 1][1] = i } else { runs.append([i, i]) }
        }
        for k in runs.indices {
            while runs[k][0] > 0, near[runs[k][0] - 1] { runs[k][0] -= 1 }
            while runs[k][1] < n - 1, near[runs[k][1] + 1] { runs[k][1] += 1 }
        }
        var out: [[Int]] = []
        for r in runs {
            if let last = out.last, r[0] <= last[1] + 1 { out[out.count - 1][1] = max(last[1], r[1]) } else { out.append(r) }
        }
        return out
    }

    /// Version of the scene rules below; plans made with older ones are made again.
    public static let rules = 3

    /// Fewer, truer scenes: slivers of a few frames (around an overexposed restart) join the neighbouring
    /// scene, and cuts between two pictures of the same shot go. Cuts the recipe added and the edges of
    /// left-out film stay.
    static func tidyCuts(_ cuts: [Int], _ an: FilmAnalysis, removed: [[Int]], fixed: Set<Int>, minScene: Int, sameShot: Double) -> [Int] {
        let n = an.frames
        var starts = cuts
        func end(_ i: Int) -> Int { i + 1 < starts.count ? starts[i + 1] : n }
        func leftOut(_ i: Int) -> Bool { removed.contains { $0[0] <= starts[i] && $0[1] >= end(i) - 1 } }

        var i = 0
        while i < starts.count {
            if end(i) - starts[i] < minScene, !leftOut(i) {
                if i > 0, !leftOut(i - 1), !fixed.contains(starts[i]) {
                    starts.remove(at: i)
                    continue
                }
                if i + 1 < starts.count, !leftOut(i + 1), !fixed.contains(starts[i + 1]) {
                    starts.remove(at: i + 1)
                    continue
                }
            }
            i += 1
        }

        let w = an.header.thumbSize[0], h = an.header.thumbSize[1], size = w * h * 3
        guard an.thumbs.count >= n * size else { return starts }
        var labs: [Int: [Float]] = [:]
        func lab(_ f: Int) -> [Float] {
            if let l = labs[f] { return l }
            let l = blurredLab(an.thumbs[f * size ..< (f + 1) * size], width: w, height: h)
            labs[f] = l
            return l
        }
        // the picture of frames a..<a+4: per-pixel median, brightness normalised (exposure jumps at a restart)
        func picture(_ a: Int) -> [Float] {
            let ls = (a ..< a + 4).map(lab)
            var out = [Float](repeating: 0, count: w * h * 3)
            for p in out.indices {
                var v = ls.map { $0[p] }
                v.sort()
                out[p] = (v[1] + v[2]) / 2
            }
            let L = stride(from: 0, to: out.count, by: 3).map { out[$0] }
            let mean = L.reduce(0, +) / Float(L.count)
            let sd = (L.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Float(L.count)).squareRoot()
            for p in stride(from: 0, to: out.count, by: 3) { out[p] = (out[p] - mean) / (sd + 5) * 40 }
            return out
        }
        var j = 1
        while j < starts.count {
            let c = starts[j]
            if !fixed.contains(c), !leftOut(j - 1), !leftOut(j), c - starts[j - 1] >= 6, end(j) - c >= 6 {
                let a = picture(c - 6), b = picture(c + 2)
                var d: Float = 0
                for p in a.indices { d += abs(a[p] - b[p]) }
                if Double(d) / Double(a.count) < sameShot {
                    starts.remove(at: j)
                    continue
                }
            }
            j += 1
        }
        return starts
    }

    /// The plan for a scanned film, with the recipe's cuts, removals, colour
    /// (for the deflicker gains) and stability applied.
    public static func build(_ an: FilmAnalysis, scan: URL, recipe rec: Recipe, settings s0: PlanSettings = PlanSettings()) -> FilmPlan {
        var s = s0
        if let f = rec.fps { s.fps = f }
        let n = an.frames
        let g = an.header.geometry, framing = rec.framingMode
        let crop = framing == .normal ? g.crop : g.crop.with(margin: framing.margin, sides: framing.sideMargin)
        let w = crop.w, h = crop.h

        // scenes: automatic cuts, recipe edits, blank film as scenes of its own
        var cuts = Set(detectCuts(an.header.diff, minLength: s.minScene, ratio: s.cutRatio, minDiff: s.cutMin))
        cuts.remove(0)
        for f in rec.cuts?.remove ?? [] {
            if let c = cuts.filter({ abs($0 - f) <= 5 }).min(by: { abs($0 - f) < abs($1 - f) }) { cuts.remove(c) }
        }
        for f in rec.cuts?.add ?? [] where f > 0 && f < n { cuts.insert(f) }
        let blank = blankRuns(an)
        let keep = rec.keep ?? []
        var runs = blank.filter { r in !keep.contains { r[0] ... r[1] ~= $0 } }
        for r in rec.remove ?? [] where r.count == 2 && r[0] <= r[1] && r[1] >= 0 && r[0] < n { runs.append([max(r[0], 0), min(r[1], n - 1)]) }
        var removed: [[Int]] = []
        for r in runs.sorted(by: { $0[0] < $1[0] }) {
            if let last = removed.last, r[0] <= last[1] + 1 { removed[removed.count - 1][1] = max(last[1], r[1]) } else { removed.append(r) }
        }
        cuts.insert(0)
        // each left-out piece is a scene of its own, even next to another one
        // (blank film beside a scene left out by hand: both keep their numbers and names)
        let edges = Set(runs.flatMap { [$0[0], $0[1] + 1] }.filter { $0 < n })
        cuts = cuts.filter { c in edges.contains(c) || !removed.contains { $0[0] < c && c <= $0[1] } }.union(edges)
        let starts = tidyCuts(cuts.sorted(), an, removed: removed, fixed: Set(rec.cuts?.add ?? []), minScene: s.minScene, sameShot: s.sameShot)
        let ends = Array(starts.dropFirst()) + [n]
        func sceneIndex(_ f: Int) -> Int { (starts.lastIndex { $0 <= f }) ?? 0 }

        // per-scene settings: film look + scene overrides (as recipe.scene_settings)
        var base = rec.look ?? Overrides()
        if let st = rec.stability { base.stability = st }
        var settings = [Overrides](repeating: base, count: starts.count)
        for (key, o) in rec.scenes ?? [:] {
            guard let f = Int(key), f >= 0, f < n else { continue }
            let k = sceneIndex(f)
            settings[k] = settings[k].merged(with: o)
        }

        // colour per scene (in parallel), skipping a couple of frames at each end (flash frames)
        let tw = an.header.thumbSize[0], th = an.header.thumbSize[1]
        var autoLUTs = [[[Double]]](repeating: [], count: starts.count)
        var infos = [SceneColorInfo](repeating: SceneColorInfo(), count: starts.count)
        autoLUTs.withUnsafeMutableBufferPointer { lb in
            infos.withUnsafeMutableBufferPointer { ib in
                DispatchQueue.concurrentPerform(iterations: starts.count) { k in
                    let (a, b) = (starts[k], ends[k])
                    let (a2, b2) = b - a > 10 ? (a + 2, b - 2) : (a, b)
                    var hist = [Double](repeating: 0, count: 768)
                    for i in a2 ..< b2 { for j in 0 ..< 768 { hist[j] += Double(an.hists[i * 768 + j]) } }
                    let cnt = min(30, b2 - a2)
                    // np.linspace(a2, b2 - 1, cnt).astype(int)
                    let idx = (0 ..< cnt).map { j in cnt == 1 ? a2 : Int(Double(a2) + Double(j) * Double(b2 - 1 - a2) / Double(cnt - 1)) }
                    var px: [SIMD3<UInt8>] = []
                    px.reserveCapacity(cnt * tw * th)
                    for i in idx {
                        let base = i * tw * th * 3
                        for p in 0 ..< tw * th { px.append(SIMD3(an.thumbs[base + p * 3], an.thumbs[base + p * 3 + 1], an.thumbs[base + p * 3 + 2])) }
                    }
                    let (lut, info) = AutoColor.sceneCurves(hist: hist, pixels: px, s.color)
                    lb[k] = lut
                    ib[k] = info
                }
            }
        }
        let luts = zip(autoLUTs, settings).map { lut, o in
            var c = o
            c.stability = nil
            c.saturation = nil
            return c.isEmpty ? lut : SceneColor.adjust(lut, o)
        }
        let gains = AutoColor.frameGains(hists: an.hists, frames: n, starts: starts, luts: luts, s.color)

        // camera shake
        let defaultStability = s.deshake > 0 ? "normal" : "off"
        var strengths: [Double] = [], zooms: [Double] = []
        for o in settings {
            let (fs, fz) = stability[o.stability ?? defaultStability] ?? (1, 1)
            strengths.append((s.deshake > 0 ? s.deshake : 30) * fs)
            zooms.append(1 + (s.maxZoom - 1) * fz)
        }
        var corr = [Correction](repeating: Correction(), count: n)
        var zoom = [Double](repeating: 1, count: n)
        var trim = FilmPlan.Trim(left: 0, right: 0, top: 0, bottom: 0)
        if strengths.contains(where: { $0 > 0 }) {
            (corr, zoom) = planStabilization(motion: an.header.motion, starts: starts, w: w, h: h, strengths: strengths, maxZooms: zooms)
            trim = edgeTrim(corr, w: w, h: h, pct: framing == .normal ? s.trimPercent : framing.trimPercent)
        }
        // wide: the film's sides show as they are, moving with the shake
        if framing == .wide { (trim.left, trim.right) = (0, 0) }
        if (w - trim.left - trim.right) % 2 != 0 { trim.right += 1 }
        if (h - trim.top - trim.bottom) % 2 != 0 { trim.bottom += 1 }

        // review flags
        var keptFrame = [Bool](repeating: true, count: n)
        for r in removed { for i in r[0] ... r[1] { keptFrame[i] = false } }
        var scenes: [FilmPlan.Scene] = []
        for k in starts.indices {
            let (a, b) = (starts[k], ends[k])
            var f: [String] = []
            if keptFrame[a ..< b].contains(true) {
                let m = metrics(an, scene: a ..< b, lut: luts[k], info: infos[k], gains: gains, corr: corr, trim: trim, crop: crop,
                                maxZoom: zooms[k], cutMin: s.cutMin, white: s.color.white)
                if m.bands < 2 || m.neutralChroma > 0.42 { f.append("uncertain_white_balance") }
                if m.cast > 0.25 { f.append("strong_correction") }
                if m.exposureSpread > 0.7 { f.append("unstable_exposure") }
                if m.clipped > 0.18 { f.append("clipped_highlights") }
                if m.brightness < 0.15 { f.append("very_dark") }
                if (settings[k].stability ?? "normal") != "off", s.deshake > 0 {
                    if m.coarseMotion > 0.45 { f.append("uncertain_stabilization") }
                    if m.atLimit > 0.2 { f.append("strong_shake") }
                    if m.fill > 0.25, framing != .wide { f.append("edge_fill") }
                }
                if m.sprocketLost > 0.5 { f.append("film_registration") }
                if m.spikes >= 2 { f.append("damaged_frames") }
            }
            // all of them, dismissed or not: the recipe says which were looked at, and they can be flagged again
            let flags = f.map { FilmPlan.Flag(code: $0, text: flagText[$0]!) }
            scenes.append(FilmPlan.Scene(start: a, autoLUT: autoLUTs[k], flags: flags))
        }

        // the picture can go on above and below the sprocket hole, but the hole itself shows only in the wide framing:
        // its columns leave the picture, and the edge beside it is repeated where shake would bring it in
        let hole = framing == .wide ? (left: 0, right: 0) : crop.intoHole(side: g.sprocket.side)
        var clear = crop
        clear.x += hole.left
        clear.w -= hole.left + hole.right
        let pw = clear.w
        trim.left = max(trim.left - hole.left, 0)
        trim.right = max(trim.right - hole.right, 0)
        if (trim.left + trim.right) % 2 != 0 { if hole.left > 0 { trim.left += 1 } else { trim.right += 1 } }

        var matrices: [[Double]] = [], origins: [[Double]] = []
        for i in 0 ..< n {
            let o = clear.origin(centre: g.centers[i], edge: g.edges[i])
            matrices.append(stabilizationMatrix(origin: o, w: pw, h: h, correction: corr[i], zoom: zoom[i]))
            origins.append([o.0, o.1])
        }
        return FilmPlan(format: "superette-plan", version: 1, source: scan.path, scanSize: an.header.scanSize,
                        sourceFrames: an.header.sourceFrames, fps: s.fps, frames: n, pictureSize: [pw, h], trim: trim,
                        outputSize: [pw - trim.left - trim.right, h - trim.top - trim.bottom], saturation: s.color.saturation,
                        matrices: matrices, origins: origins, gains: gains, scenes: scenes, blankRuns: blank, rules: rules,
                        framing: framing == .normal ? nil : framing.rawValue)
    }

    struct Metrics {
        var bands = 0, neutralChroma = 1.0, cast = 0.0, exposureSpread = 0.0, coarseMotion = 0.0, atLimit = 0.0
        var fill = 0.0, sprocketLost = 0.0, spikes = 0, clipped = 0.0, brightness = 0.0
    }

    /// `cli.scene_metrics`: the numbers behind the review flags for one scene.
    static func metrics(_ an: FilmAnalysis, scene r: Range<Int>, lut: [[Double]], info: SceneColorInfo, gains: [Double],
                        corr: [Correction], trim t: FilmPlan.Trim, crop: Crop, maxZoom mz: Double, cutMin: Double, white: Double) -> Metrics {
        var m = Metrics()
        let W = Double(crop.w), H = Double(crop.h)
        m.bands = info.bands.count
        if !info.bands.isEmpty {
            m.neutralChroma = info.bands.map(\.neutralChroma).reduce(0, +) / Double(info.bands.count)
            m.cast = info.bands.flatMap { $0.castBGR.map(abs) }.max() ?? 0
        }
        var per: [Double] = [], tot = [Double](repeating: 0, count: 768)
        for i in r {
            var b = 0.0
            for c in 0 ..< 3 {
                var s = 0.0, cnt = 0.0
                for v in 0 ..< 256 {
                    let hv = Double(an.hists[(i * 3 + c) * 256 + v])
                    s += hv * lut[c][v]
                    cnt += hv
                    tot[c * 256 + v] += hv
                }
                b += s / max(cnt, 1)
            }
            per.append(b / 3 * gains[i])
        }
        var clip = 0.0
        for c in 0 ..< 3 {
            var hit = 0.0, all = 0.0
            for v in 0 ..< 256 {
                all += tot[c * 256 + v]
                if lut[c][v] >= white - 0.02 { hit += tot[c * 256 + v] }
            }
            clip += hit / max(all, 1)
        }
        m.clipped = clip / 3
        let pp = npPercentiles(per, [5, 95])
        m.exposureSpread = (pp[1] - pp[0]) / max(median(per), 1e-3)
        m.brightness = per.reduce(0, +) / Double(per.count)
        let d = Array(an.header.diff[r])
        let inner = d.count > 8 ? Array(d[3 ..< d.count - 3]) : []
        let thr = max(cutMin, 4 * median(d) + 2)
        m.spikes = inner.filter { $0 > thr }.count
        let cnt = Double(r.count)
        m.coarseMotion = Double(r.filter { an.header.motion[$0][3] <= 15 }.count) / cnt
        m.sprocketLost = 1 - Double(r.filter { an.header.geometry.valid[$0] }.count) / cnt
        let bx = W / 2 * (1 - 1 / mz), by = H / 2 * (1 - 1 / mz)
        var limit = 0, fill = 0
        for i in r {
            let c = corr[i]
            if mz > 1, abs(c.dx) >= 0.95 * bx || abs(c.dy) >= 0.95 * by { limit += 1 }
            let rx = abs(c.angle) * H / 4, ry = abs(c.angle) * W / 4
            if max(c.dx, 0) + rx > Double(t.left) + 0.5 || max(-c.dx, 0) + rx > Double(t.right) + 0.5
                || max(c.dy, 0) + ry > Double(t.top) + 0.5 || max(-c.dy, 0) + ry > Double(t.bottom) + 0.5 { fill += 1 }
        }
        m.atLimit = Double(limit) / cnt
        m.fill = Double(fill) / cnt
        return m
    }
}

/// Where a scan's files go: `<folder>/<name>.analysis`, `.plan.json` and
/// `.recipe.json`, with `<name>` the scan's name without a `_18fps` suffix
/// (as the former Python tool named them).
public struct ScanFiles: Sendable {
    public let scan: URL
    public let folder: URL

    public init(scan: URL, folder: URL) {
        self.scan = scan
        self.folder = folder
    }

    /// The folder for a scan opened in the app: a `processed` folder next to
    /// the scan's folder or one of its parents (as the former Python tool used), else
    /// a `Superette` folder next to the scan.
    public static func defaultFolder(for scan: URL) -> URL {
        var dir = scan.deletingLastPathComponent()
        for _ in 0 ..< 3 {
            let p = dir.deletingLastPathComponent().appendingPathComponent("processed")
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: p.path, isDirectory: &isDir), isDir.boolValue { return p }
            dir = dir.deletingLastPathComponent()
        }
        return scan.deletingLastPathComponent().appendingPathComponent("Superette")
    }

    public var name: String {
        let stem = scan.deletingPathExtension().lastPathComponent
        guard let r = stem.range(of: #"_\d+(\.\d+)?fps$"#, options: .regularExpression) else { return stem }
        return String(stem[..<r.lowerBound])
    }

    public var analysis: URL { folder.appendingPathComponent("\(name).analysis") }
    public var plan: URL { folder.appendingPathComponent("\(name).plan.json") }
    /// A film made of other scans' scenes keeps its settings in `<name>.film.json`.
    public var recipe: URL { folder.appendingPathComponent(isCollection ? "\(name).film.json" : "\(name).recipe.json") }

    /// A film made only of scenes from other scans: `scan` is `<folder>/<name>.film`, which isn't a file.
    public var isCollection: Bool { scan.pathExtension == "film" }

    public init(collection name: String, folder: URL) {
        self.init(scan: folder.appendingPathComponent("\(name).film"), folder: folder)
    }

    /// The exported film, as the former Python tool named it: `<name>_18fps.mp4`.
    public func output(_ preset: ExportPreset, title: String? = nil) -> URL {
        FilmFiles(plan: plan).output(preset, title: title)
    }
    public func latestOutput() -> (URL, Date)? { FilmFiles(plan: plan).latestOutput() }

    /// The analysis next to the plan is up to date with the scan.
    public var isAnalysed: Bool {
        guard let h = FilmAnalysis.header(analysis), let key = try? FilmAnalysis.Key(scan: scan) else { return false }
        return h.version == FilmAnalysis.version && h.key == key && FileManager.default.fileExists(atPath: plan.path)
    }

    /// The plan, if the film is analysed. When the scan was moved since (same file, the analysis knows
    /// it), the plan is told where it is now: exports and pictures read the scan from there.
    public func loadPlan() throws -> FilmPlan? {
        guard isAnalysed else { return nil }
        var p = try FilmPlan.load(plan)
        if p.source != scan.path, !FileManager.default.fileExists(atPath: p.source) {
            p.source = scan.path
            try writePlan(p, to: plan)
        }
        return p
    }

    /// The analysis (cached; redone when the scan changed) and a fresh plan
    /// with the current recipe, written to `plan`. progress: (0...1, what is happening).
    @discardableResult
    public func prepare(settings: PlanSettings = PlanSettings(), progress: @escaping @Sendable (Double, String) -> Void = { _, _ in }) async throws -> FilmPlan {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let key = try FilmAnalysis.Key(scan: scan)
        var an: FilmAnalysis
        if let cached = try? FilmAnalysis.load(analysis), cached.header.key == key {
            an = cached
        } else {
            an = try await FilmAnalysis.run(scan: scan, progress: progress)
            try an.save(analysis)
        }
        progress(1, "Planning colour and stabilization")
        let plan = PlanBuilder.build(an, scan: scan, recipe: try Recipe.load(recipe), settings: settings)
        try writePlan(plan, to: self.plan)
        return plan
    }
}

public func writePlan(_ plan: FilmPlan, to url: URL) throws {
    var p = plan
    // keep the file compact (it holds a matrix per frame)
    p.matrices = p.matrices.map { $0.map { ($0 * 1e6).rounded() / 1e6 } }
    p.origins = p.origins.map { $0.map { ($0 * 1e4).rounded() / 1e4 } }
    p.gains = p.gains.map { ($0 * 1e5).rounded() / 1e5 }
    p.scenes = p.scenes.map { var s = $0; s.autoLUT = s.autoLUT.map { $0.map { ($0 * 1e5).rounded() / 1e5 } }; return s }
    try JSONEncoder().encode(p).write(to: url, options: .atomic)
}
