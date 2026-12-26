import Foundation

/// The automatic result for one film (`<name>.plan.json`), written by `PlanBuilder`.
///
/// `matrices[i]` maps scan pixel coordinates to the stabilized picture
/// (`pictureSize`, before the final trim). Only the picture rectangle at
/// `origins[i]` is sampled; beyond it the edge pixels repeat.
public struct FilmPlan: Codable, Sendable {
    public struct Trim: Codable, Sendable {
        public var left, right, top, bottom: Int
    }

    public struct Flag: Codable, Sendable, Hashable {
        public var code: String
        public var text: String
    }

    public struct Scene: Codable, Sendable {
        public var start: Int
        /// Automatic colour curves before any override: 3 x 256 values in
        /// OpenCV order (B, G, R), indexed by the 8-bit input level.
        public var autoLUT: [[Double]]
        public var flags: [Flag]

        enum CodingKeys: String, CodingKey {
            case start, flags
            case autoLUT = "auto_lut"
        }
    }

    public var format: String
    public var version: Int
    public var source: String
    public var scanSize: [Int]
    public var sourceFrames: Int
    public var fps: Double
    public var frames: Int
    public var pictureSize: [Int]
    public var trim: Trim
    public var outputSize: [Int]
    public var saturation: Double
    public var matrices: [[Double]]
    public var origins: [[Double]]
    public var gains: [Double]
    public var scenes: [Scene]
    /// Automatically detected blank film (taped joins, leader): inclusive [first, last] runs.
    public var blankRuns: [[Int]]?
    /// The scene rules the plan was made with (`PlanBuilder.rules`); older plans are made again.
    public var rules: Int?
    /// The recipe's framing the plan was made with (nil: normal).
    public var framing: String?

    enum CodingKeys: String, CodingKey {
        case format, version, source, fps, frames, trim, saturation, matrices, origins, gains, scenes, rules, framing
        case scanSize = "scan_size"
        case sourceFrames = "source_frames"
        case pictureSize = "picture_size"
        case outputSize = "output_size"
        case blankRuns = "blank_runs"
    }

    public static func load(_ url: URL) throws -> FilmPlan {
        let plan = try JSONDecoder().decode(FilmPlan.self, from: Data(contentsOf: url))
        guard plan.format == "superette-plan", plan.version == 1 else {
            throw EngineError("\(url.lastPathComponent): not a Superette plan (version 1)")
        }
        guard plan.matrices.count == plan.frames, plan.origins.count == plan.frames, plan.gains.count == plan.frames,
              !plan.scenes.isEmpty, plan.scenes.allSatisfy({ $0.autoLUT.count == 3 && $0.autoLUT.allSatisfy { $0.count == 256 } })
        else {
            throw EngineError("\(url.lastPathComponent): inconsistent plan")
        }
        return plan
    }

    public var sourceURL: URL { URL(fileURLWithPath: source) }
    public var outputWidth: Int { outputSize[0] }
    public var outputHeight: Int { outputSize[1] }

    /// Scene index of frame `i`.
    public func scene(of i: Int) -> Int {
        var lo = 0, hi = scenes.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if scenes[mid].start <= i { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    public func range(ofScene k: Int) -> Range<Int> {
        scenes[k].start ..< (k + 1 < scenes.count ? scenes[k + 1].start : frames)
    }
}

public struct EngineError: LocalizedError, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
    public var description: String { message }
}

/// A film's files next to each other in the output folder (as the former Python tool
/// writes them): `<name>.plan.json`, `<name>.recipe.json`, `<name>_18fps.mp4`.
public struct FilmFiles: Sendable {
    public let plan: URL
    public init(plan: URL) { self.plan = plan }

    public var name: String { String(plan.lastPathComponent.dropLast(".plan.json".count)) }
    public var folder: URL { plan.deletingLastPathComponent() }
    public var recipe: URL { folder.appendingPathComponent("\(name).recipe.json") }

    /// `<name>_<rate>fps.<ext>`, as the former Python tool named its output (the rate is the
    /// file's: the standard rate when frames are repeated to reach one).
    /// `title`: the film's own name (the recipe's title), used instead of the scan's when set.
    public func output(fps: Double, ext: String = "mp4", title: String? = nil, in folder: URL? = nil) -> URL {
        let f = fps == fps.rounded() ? String(Int(fps)) : String(fps)
        let base = title.map(Self.fileName).flatMap { $0.isEmpty ? nil : $0 } ?? name
        return (folder ?? self.folder).appendingPathComponent("\(base)_\(f)fps.\(ext)")
    }

    /// A title as a file name: no slashes or colons, no leading dot.
    public static func fileName(_ title: String) -> String {
        var s = title.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        while s.hasPrefix(".") { s.removeFirst() }
        return s
    }

    /// The most recent export of the film in its folder, whatever its rate or format.
    public func latestOutput() -> (URL, Date)? {
        let fm = FileManager.default
        guard let all = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return nil }
        let prefix = name + "_"
        return all.compactMap { u -> (URL, Date)? in
            let n = u.lastPathComponent
            guard n.hasPrefix(prefix), ["mp4", "mov"].contains(u.pathExtension.lowercased()), !n.contains(".partial."),
                  n.dropFirst(prefix.count).range(of: #"^\d+(\.\d+)?fps\.[a-z0-9]+$"#, options: .regularExpression) != nil,
                  let d = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return nil }
            return (u, d)
        }.max { $0.1 < $1.1 }
    }
}

/// Plan, recipe and renderer for one film, with the recipe's colour applied.
public final class Film: @unchecked Sendable {
    public let files: FilmFiles
    public private(set) var plan: FilmPlan
    public let source: FrameSource
    public private(set) var renderer: Renderer
    public private(set) var recipe: Recipe
    private let analysisLock = NSLock()
    private var analysis: FilmAnalysis?

    public init(plan url: URL) async throws {
        files = FilmFiles(plan: url)
        plan = try FilmPlan.load(url)
        recipe = try Recipe.load(files.recipe)
        source = try await FrameSource(url: plan.sourceURL)
        renderer = try Renderer(plan: plan)
        try apply(recipe)
    }

    /// Film speed: the recipe's, else the plan's.
    public var fps: Double { recipe.fps ?? plan.fps }

    public func apply(_ r: Recipe) throws {
        recipe = r
        for k in plan.scenes.indices { try renderer.setColor(scene: k, overrides: r.effective(k, of: plan)) }
    }

    /// The native analysis next to the plan (`<name>.analysis`), if there is one:
    /// with it the plan can be rebuilt when the recipe changes cuts, stability or colour.
    public var analysisURL: URL { files.folder.appendingPathComponent("\(files.name).analysis") }
    public var canReplan: Bool { analysis != nil || FileManager.default.fileExists(atPath: analysisURL.path) }

    /// The plan for recipe `r` (from the kept analysis; about 0.3 s, any thread),
    /// or nil when it is the same as `old` (the current plan, read on the main thread).
    public func buildPlan(for r: Recipe, comparedTo old: FilmPlan) throws -> FilmPlan? {
        let an = try analysisLock.withLock {
            if analysis == nil { analysis = try FilmAnalysis.load(analysisURL) }
            return analysis!
        }
        let new = PlanBuilder.build(an, scan: old.sourceURL, recipe: r)
        let same = new.scenes.map(\.start) == old.scenes.map(\.start) && new.frames == old.frames
            && zip(new.gains, old.gains).allSatisfy { abs($0 - $1) < 1e-5 }
            && zip(new.matrices, old.matrices).allSatisfy { zip($0, $1).allSatisfy { abs($0 - $1) < 1e-4 } }
            && new.trim.left == old.trim.left && new.trim.right == old.trim.right && new.trim.top == old.trim.top && new.trim.bottom == old.trim.bottom
            && zip(new.scenes, old.scenes).allSatisfy { $0.flags == $1.flags }
        return same && new.framing == old.framing ? nil : new
    }

    /// The cuts the analysis finds on its own (before the recipe's edits).
    public func automaticCuts() throws -> [Int] {
        let an = try analysisLock.withLock {
            if analysis == nil { analysis = try FilmAnalysis.load(analysisURL) }
            return analysis!
        }
        let s = PlanSettings()
        return detectCuts(an.header.diff, minLength: s.minScene, ratio: s.cutRatio, minDiff: s.cutMin)
    }

    /// Switches to a rebuilt plan (main thread; not while playing or exporting from this renderer)
    /// and writes it next to the recipe.
    public func install(_ p: FilmPlan) throws {
        let r = try renderer.with(plan: p)
        plan = p
        renderer = r
        try apply(recipe)
        try writePlan(p, to: files.plan)
    }

    public func applyScene(_ k: Int) throws {
        try renderer.setColor(scene: k, overrides: recipe.effective(k, of: plan))
    }

    public func update(_ r: Recipe, scenes: [Int]? = nil) throws {
        recipe = r
        for k in scenes ?? Array(plan.scenes.indices) { try applyScene(k) }
    }
}
