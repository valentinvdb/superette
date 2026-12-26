import CryptoKit
import Foundation

/// Manual adjustments for one scene or the whole film. A missing value means
/// "automatic". The light controls and curves follow Photos.
public struct Overrides: Codable, Sendable, Equatable {
    public var strength: Double?
    public var warmth: Double?
    public var tint: Double?
    public var exposure: Double?
    public var contrast: Double?
    public var saturation: Double?
    public var stability: String?
    /// Light, as in Photos (each -1...1; 0 or missing: untouched).
    public var brilliance: Double?
    public var highlights: Double?
    public var shadows: Double?
    public var brightness: Double?
    public var blackPoint: Double?
    /// Tone curves through [x, y] points (0...1): "rgb" for all channels, then "r", "g", "b".
    public var curves: [String: [[Double]]]?

    enum CodingKeys: String, CodingKey {
        case strength, warmth, tint, exposure, contrast, saturation, stability
        case brilliance, highlights, shadows, brightness, blackPoint = "black_point", curves
    }

    public init(strength: Double? = nil, warmth: Double? = nil, tint: Double? = nil, exposure: Double? = nil,
                contrast: Double? = nil, saturation: Double? = nil, stability: String? = nil,
                brilliance: Double? = nil, highlights: Double? = nil, shadows: Double? = nil, brightness: Double? = nil,
                blackPoint: Double? = nil, curves: [String: [[Double]]]? = nil) {
        self.brilliance = brilliance
        self.highlights = highlights
        self.shadows = shadows
        self.brightness = brightness
        self.blackPoint = blackPoint
        self.curves = curves
        self.strength = strength
        self.warmth = warmth
        self.tint = tint
        self.exposure = exposure
        self.contrast = contrast
        self.saturation = saturation
        self.stability = stability
    }

    public static let ranges: [WritableKeyPath<Overrides, Double?>: ClosedRange<Double>] = [
        \.strength: 0 ... 1, \.warmth: -2 ... 2, \.tint: -2 ... 2,
        \.exposure: -2 ... 2, \.contrast: -1 ... 1, \.saturation: -1 ... 1,
        \.brilliance: -1 ... 1, \.highlights: -1 ... 1, \.shadows: -1 ... 1, \.brightness: -1 ... 1, \.blackPoint: -1 ... 1,
    ]

    /// The settings that add up between the film's look and a scene (all but strength, stability and curves).
    public static let additive: [WritableKeyPath<Overrides, Double?>] = [
        \.warmth, \.tint, \.exposure, \.contrast, \.saturation, \.brilliance, \.highlights, \.shadows, \.brightness, \.blackPoint,
    ]

    public var isEmpty: Bool { self == Overrides() }

    /// Drops values that equal the automatic result (strength 1, others 0).
    public func normalized() -> Overrides {
        var o = self
        if let s = o.strength, abs(s - 1) < 1e-6 { o.strength = nil }
        for k in Self.additive {
            if let v = o[keyPath: k], abs(v) < 1e-6 { o[keyPath: k] = nil }
        }
        // straight curves change nothing
        if let c = o.curves {
            let kept = c.filter { !ToneCurve.isIdentity($0.value) }
            o.curves = kept.isEmpty ? nil : kept
        }
        return o
    }

    /// Film look plus a scene's own adjustments: values add up, except
    /// strength, stability and each curve, which the scene replaces.
    public func merged(with scene: Overrides) -> Overrides {
        var o = self
        if let v = scene.strength { o.strength = v }
        if let v = scene.stability { o.stability = v }
        for k in Self.additive {
            if let v = scene[keyPath: k] { o[keyPath: k] = (o[keyPath: k] ?? 0) + v }
        }
        if let c = scene.curves { o.curves = (o.curves ?? [:]).merging(c) { _, new in new } }
        return o
    }
}

/// Free-form JSON value, so recipe keys the app doesn't edit survive a save.
public enum JSONValue: Codable, Sendable, Equatable {
    case string(String), number(Double), bool(Bool), array([JSONValue]), object([String: JSONValue]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v):
            if v == v.rounded(), abs(v) < 1e15 { try c.encode(Int(v)) } else { try c.encode(v) }
        case .bool(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
}

/// How much of the film's picture the result keeps. Steadying moves the picture, so its edges have to be
/// trimmed (or filled by repeating the edge pixels), and a margin keeps the film's dark border out.
public enum Framing: String, CaseIterable, Sendable {
    /// The whole width of the film's picture, with its ragged dark sides and the sprocket hole where the picture
    /// goes on above and below it, and about 97% of its height. The default.
    case wide
    /// About 91%: edges filled in about 2% of the frames.
    case normal
    /// About 88%: nothing filled in, more room for ragged borders.
    case tight

    /// Safety margin inside the picture's borders (a fraction of its height).
    var margin: Double {
        switch self {
        case .wide: 0.004
        case .normal: 0.01
        case .tight: 0.02
        }
    }

    /// The margin at the sides; wide goes a little past the picture.
    var sideMargin: Double { self == .wide ? -0.008 : margin }

    /// The share of frames (in percent) whose moving edges are trimmed off entirely.
    var trimPercent: Double {
        switch self {
        case .wide: 75
        case .normal: 98
        case .tight: 99.8
        }
    }
}

/// `processed/<name>.recipe.json`: the user's decisions for one film. Scenes
/// are referred to by any frame inside them, so overrides survive small cut
/// moves.
public struct Recipe: Codable, Sendable, Equatable {
    public struct Cuts: Codable, Sendable, Equatable {
        public var add: [Int]?
        public var remove: [Int]?
        public init(add: [Int]? = nil, remove: [Int]? = nil) {
            self.add = add
            self.remove = remove
        }

        /// These cuts with one more at `f`; cuts the analysis found (`auto`) within 5 frames move there.
        /// Always written down as the user's, even when the analysis found the very same one: it may
        /// have been dropped since (two pictures of one shot), and only the user's cuts are safe from that.
        public func splitting(at f: Int, auto: [Int]) -> Cuts {
            let gone = Set((remove ?? []).filter { abs($0 - f) > 5 } + auto.filter { $0 != f && abs($0 - f) <= 5 })
            return Cuts(add: Set((add ?? []) + [f]).sorted(), remove: gone.isEmpty ? nil : gone.sorted())
        }
    }

    public var fps: Double?
    public var look: Overrides?
    public var stability: String?
    /// How much of the picture is kept: "normal" or "tight" (nil: wide), for the whole scan.
    public var framing: String?
    public var cuts: Cuts?
    public var scenes: [String: Overrides]?
    public var dismiss: [String: [String]]?
    public var info: [String: JSONValue]?
    /// Keep the automatically removed run containing each of these frames.
    public var keep: [Int]?
    /// Also leave out these frames: inclusive [first, last] pairs.
    public var remove: [[Int]]?
    /// The film's scenes in playing order, its own and those other films gave it (see `Organiser`).
    public var order: [SceneRef]?
    /// Scenes of this scan that belong to another film: anchor frame -> film name.
    public var give: [String: String]?
    /// Scene names: a frame inside the scene -> its name.
    public var names: [String: String]?
    /// The film has been looked through (a mark for the user; it changes nothing in the film).
    public var reviewed: Bool?
    /// One part of a film ("…_pt2") that was put with the others once: it isn't again, so it can be taken out.
    public var joined: Bool?

    /// `framing` as a value (unknown ones count as wide).
    public var framingMode: Framing {
        get { framing.flatMap(Framing.init) ?? .wide }
        set { framing = newValue == .wide ? nil : newValue.rawValue }
    }

    public init() {}

    /// The name of the scene covering `scene` ("" when it has none).
    public func name(of scene: Range<Int>) -> String {
        (names ?? [:]).filter { Int($0.key).map(scene.contains) ?? false }.min { $0.key < $1.key }?.value ?? ""
    }

    public mutating func setName(_ name: String, of scene: Range<Int>) {
        var n = (names ?? [:]).filter { !(Int($0.key).map(scene.contains) ?? false) }
        let v = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !v.isEmpty { n[String(scene.lowerBound)] = v }
        names = n.isEmpty ? nil : n
    }

    /// Film info kept in `info` (written into exported files).
    public func infoText(_ key: String) -> String {
        switch info?[key] {
        case .string(let s): s
        case .number(let n): n == n.rounded() ? String(Int(n)) : String(n)
        default: ""
        }
    }

    public mutating func setInfo(_ key: String, _ value: String) {
        var i = info ?? [:]
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty { i[key] = nil }
        else if key == "year", let y = Int(v) { i[key] = .number(Double(y)) }
        else { i[key] = .string(v) }
        info = i.isEmpty ? nil : i
    }

    public static func load(_ url: URL) throws -> Recipe {
        guard FileManager.default.fileExists(atPath: url.path) else { return Recipe() }
        do {
            return try JSONDecoder().decode(Recipe.self, from: Data(contentsOf: url))
        } catch {
            throw EngineError("\(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// Writes atomically; removes the file when nothing is left in it.
    /// Without empty entries and neutral values.
    public func normalized() -> Recipe {
        var r = self
        r.look = r.look.map { $0.normalized() }.flatMap { $0.isEmpty ? nil : $0 }
        r.scenes = r.scenes?.compactMapValues { let o = $0.normalized(); return o.isEmpty ? nil : o }
        if r.scenes?.isEmpty == true { r.scenes = nil }
        if r.dismiss?.isEmpty == true { r.dismiss = nil }
        if r.keep?.isEmpty == true { r.keep = nil }
        if r.remove?.isEmpty == true { r.remove = nil }
        if r.order?.isEmpty == true { r.order = nil }
        if r.give?.isEmpty == true { r.give = nil }
        if r.names?.isEmpty == true { r.names = nil }
        if r.reviewed == false { r.reviewed = nil }
        if r.joined == false { r.joined = nil }
        if r.framing == Framing.wide.rawValue { r.framing = nil }
        return r
    }

    /// Fingerprint of what the film's picture depends on (ignores formatting and neutral
    /// values, and the review marks: dismissed flags and `reviewed` change nothing in it).
    public var contentHash: String { hash(keepingDismissals: false) }

    /// The fingerprint as earlier versions computed it (with dismissed flags), so their
    /// export records still match.
    public var legacyContentHash: String { hash(keepingDismissals: true) }

    private func hash(keepingDismissals: Bool) -> String {
        var r = normalized()
        r.reviewed = nil
        r.joined = nil
        // normal was the default once and wide was written out: hashed that way still, so that
        // films exported before count as changed when their framing is another one now
        r.framing = framingMode == .normal ? nil : framingMode.rawValue
        if !keepingDismissals { r.dismiss = nil }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let data = (try? enc.encode(r)) ?? Data()
        return SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Marks a scene (frames `r`) as checked: its flags `codes` are dismissed; or flagged again.
    public mutating func setChecked(_ on: Bool, codes: [String], scene r: Range<Int>) {
        var d = (dismiss ?? [:]).filter { !(Int($0.key).map(r.contains) ?? false) }
        let old = (dismiss ?? [:]).filter { Int($0.key).map(r.contains) ?? false }
        if on, !codes.isEmpty {
            let key = old.keys.min { Int($0)! < Int($1)! } ?? String((r.lowerBound + r.upperBound) / 2)
            d[key] = Array(Set(old.values.flatMap { $0 } + codes)).sorted()
        }
        dismiss = d.isEmpty ? nil : d
    }

    /// `keepEmpty`: write the file even with nothing in it (a film made of scenes is its file).
    public func save(_ url: URL, keepEmpty: Bool = false) throws {
        let r = normalized()
        // unchanged: leave the file (and its date, which tells whether a film changed since export) alone
        if let old = try? Recipe.load(url), old.normalized() == r, FileManager.default.fileExists(atPath: url.path) { return }
        if r == Recipe(), !keepEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(r).write(to: url, options: .atomic)
    }

    /// Anchor frames of the recipe entries that fall into scene `k`.
    public func anchors(inScene k: Int, of plan: FilmPlan) -> [String] {
        let r = plan.range(ofScene: k)
        return (scenes ?? [:]).keys.filter { Int($0).map(r.contains) ?? false }.sorted { Int($0)! < Int($1)! }
    }

    /// The scene's own overrides (several anchors in one scene add up).
    public func sceneOverrides(_ k: Int, of plan: FilmPlan) -> Overrides {
        anchors(inScene: k, of: plan).reduce(Overrides()) { $0.merged(with: scenes![$1]!) }
    }

    /// Replaces scene `k`'s overrides, keeping its existing anchor frame if any
    /// (otherwise the middle of the scene, the safest place if cuts move).
    public mutating func setSceneOverrides(_ o: Overrides, scene k: Int, of plan: FilmPlan) {
        let old = anchors(inScene: k, of: plan)
        let r = plan.range(ofScene: k)
        let key = old.first ?? String((r.lowerBound + r.upperBound) / 2)
        var s = scenes ?? [:]
        for a in old { s[a] = nil }
        s[key] = o
        scenes = s
    }

    /// Look + scene, as applied when rendering scene `k`.
    public func effective(_ k: Int, of plan: FilmPlan) -> Overrides {
        var base = look ?? Overrides()
        if let s = stability { base.stability = s }
        return base.merged(with: sceneOverrides(k, of: plan))
    }

    /// Frames left out of the film: the
    /// automatic blank runs the recipe doesn't keep, plus its own removals.
    public func removedRuns(of plan: FilmPlan) -> [ClosedRange<Int>] {
        removedRuns(blankRuns: plan.blankRuns ?? [], frames: plan.frames)
    }

    public func removedRuns(blankRuns: [[Int]], frames: Int) -> [ClosedRange<Int>] {
        let keep = keep ?? []
        var runs = blankRuns.compactMap { r -> ClosedRange<Int>? in
            guard r.count == 2, r[0] <= r[1] else { return nil }
            return keep.contains(where: { r[0] ... r[1] ~= $0 }) ? nil : r[0] ... r[1]
        }
        for r in remove ?? [] where r.count == 2 && r[0] <= r[1] && r[1] >= 0 && r[0] < frames {
            runs.append(max(r[0], 0) ... min(r[1], frames - 1))
        }
        var out: [ClosedRange<Int>] = []
        for r in runs.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = out.last, r.lowerBound <= last.upperBound + 1 {
                out[out.count - 1] = last.lowerBound ... max(last.upperBound, r.upperBound)
            } else {
                out.append(r)
            }
        }
        return out
    }

    /// Per frame: false where the frame is left out.
    public func keptFrames(of plan: FilmPlan) -> [Bool] {
        var k = [Bool](repeating: true, count: plan.frames)
        for r in removedRuns(of: plan) { for i in r where i < k.count { k[i] = false } }
        return k
    }

    /// Leaves a scene (frames `r`) out of the film, or brings it back. Bringing back
    /// keeps automatic blank film and cuts the recipe's own removals around the scene;
    /// leaving out forgets a kept blank run inside it and removes what is still shown.
    public mutating func setLeftOut(_ out: Bool, frames r: Range<Int>, blankRuns: [[Int]], filmFrames: Int) {
        guard !r.isEmpty else { return }
        let first = r.lowerBound, last = r.upperBound - 1
        let blank = blankRuns.filter { $0.count == 2 && $0[0] <= last && $0[1] >= first }
        if out {
            keep = (keep ?? []).filter { f in !blank.contains { r.contains(f) && $0[0] ... $0[1] ~= f } }
            if !removedRuns(blankRuns: blankRuns, frames: filmFrames).contains(where: { $0.lowerBound <= first && $0.upperBound >= last }) {
                remove = ((remove ?? []) + [[first, last]]).sorted { $0.first ?? 0 < $1.first ?? 0 }
            }
        } else {
            remove = (remove ?? []).flatMap { p -> [[Int]] in
                guard p.count == 2, p[0] <= last, p[1] >= first else { return [p] }
                return (p[0] < first ? [[p[0], first - 1]] : []) + (p[1] > last ? [[last + 1, p[1]]] : [])
            }
            var k = keep ?? []
            for run in blank where !k.contains(where: { run[0] ... run[1] ~= $0 }) { k.append(max(run[0], first)) }
            keep = k.sorted()
        }
        if keep?.isEmpty == true { keep = nil }
        if remove?.isEmpty == true { remove = nil }
    }

    /// Toggles keeping the automatic blank run that contains frame `f`.
    public mutating func setKeepBlank(_ on: Bool, containing f: Int, of plan: FilmPlan) {
        guard let run = (plan.blankRuns ?? []).first(where: { $0.count == 2 && $0[0] ... $0[1] ~= f }) else { return }
        var k = (keep ?? []).filter { !(run[0] ... run[1] ~= $0) }
        if on { k.append(f) }
        keep = k.sorted()
    }

    public func dismissed(inScene k: Int, of plan: FilmPlan) -> Set<String> {
        let r = plan.range(ofScene: k)
        var out = Set<String>()
        for (f, codes) in dismiss ?? [:] where Int(f).map(r.contains) ?? false { out.formUnion(codes) }
        return out
    }
}
