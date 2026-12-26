import CryptoKit
import Foundation

/// A scene in a recipe's `order`: any frame inside it, in this film's scan
/// (`film` nil) or in another film's.
public struct SceneRef: Codable, Sendable, Hashable {
    public var film: String?
    public var frame: Int
    /// A copy: the scene plays here too, but belongs to another film (its own, or the one it was moved to).
    public var copy: Bool?

    public init(film: String? = nil, frame: Int, copy: Bool? = nil) {
        self.film = film
        self.frame = frame
        self.copy = copy
    }
}

/// A scene as it is now: its scan's film name and first frame.
public struct SceneID: Hashable, Sendable, Codable {
    public var film: String
    public var start: Int

    public init(film: String, start: Int) {
        self.film = film
        self.start = start
    }
}

/// What the organiser needs to know about one film: its scenes and recipe.
public struct FilmOutline: Sendable {
    public var name: String
    public var plan: URL
    public var starts: [Int]
    public var frames: Int
    public var outputSize: [Int]
    public var planFPS: Double
    public var recipe: Recipe
    /// The plan was made with another framing than the recipe's: it has to be made again.
    public var framingChanged = false
    /// Scenes with flags the recipe hasn't dismissed.
    public var flagged: Set<Int>
    /// Scenes left out entirely (blank film), and scenes with their own adjustments.
    public var removed: Set<Int> = []
    public var adjusted: Set<Int> = []
    /// Blank film the analysis found: inclusive [first, last] pairs.
    public var blankRuns: [[Int]] = []
    /// Per scene: the codes of its flags (dismissed or not).
    public var flagCodes: [[String]] = []

    public init(name: String, plan url: URL, plan: FilmPlan, recipe: Recipe) {
        self.name = name
        self.plan = url
        starts = plan.scenes.map(\.start)
        frames = plan.frames
        outputSize = plan.outputSize
        planFPS = plan.fps
        framingChanged = plan.framing ?? Framing.normal.rawValue != recipe.framingMode.rawValue
        self.recipe = recipe
        flagged = Set(plan.scenes.indices.filter { k in
            let gone = recipe.dismissed(inScene: k, of: plan)
            return plan.scenes[k].flags.contains { !gone.contains($0.code) }
        })
        blankRuns = plan.blankRuns ?? []
        flagCodes = plan.scenes.map { $0.flags.map(\.code) }
        let runs = recipe.removedRuns(of: plan)
        removed = Set(plan.scenes.indices.filter { k in
            let r = plan.range(ofScene: k)
            return runs.contains { $0.lowerBound <= r.lowerBound && $0.upperBound >= r.upperBound - 1 }
        })
        adjusted = Set(plan.scenes.indices.filter { !recipe.sceneOverrides($0, of: plan).normalized().isEmpty })
    }

    public var fps: Double { recipe.fps ?? planFPS }

    /// A film made only of scenes from other scans (`<name>.film.json`): no scan, no scenes of its own.
    public init(collection name: String, folder: URL, recipe: Recipe) {
        self.init(name: name, starts: [], frames: 0, recipe: recipe)
        plan = folder.appendingPathComponent("\(name).plan.json")  // never written: names its export and record
    }

    /// A film made only of scenes from other scans.
    public var isCollection: Bool { starts.isEmpty }

    /// For tests and tools: a film known only by its scene starts.
    public init(name: String, starts: [Int], frames: Int, recipe: Recipe = Recipe()) {
        self.name = name
        plan = URL(fileURLWithPath: "/dev/null")
        self.starts = starts
        self.frames = frames
        outputSize = [1440, 1080]
        planFPS = 18
        self.recipe = recipe
        flagged = []
    }

    /// Scene index containing frame `f` (nil outside the film).
    public func scene(of f: Int) -> Int? {
        guard f >= 0, f < frames, !starts.isEmpty else { return nil }
        var lo = 0, hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= f { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    public func range(_ k: Int) -> Range<Int> { starts[k] ..< (k + 1 < starts.count ? starts[k + 1] : frames) }
    public func index(of start: Int) -> Int? { starts.firstIndex(of: start) }
    /// The frame that stands for scene `k` in recipes (its middle: the safest place if cuts move).
    public func anchor(_ k: Int) -> Int { let r = range(k); return (r.lowerBound + r.upperBound - 1) / 2 }
}

/// Which film each scene ends up in, and in what order.
///
/// A scene belongs to its own scan's film unless that film's recipe gives it
/// away (`give`: anchor frame -> film name). A film's `order` lists its scenes,
/// its own and those given to it; scenes it doesn't list (new ones from a split,
/// or given without a place) follow the scene before them in their scan.
public struct Organiser: Sendable {
    public private(set) var films: [String: FilmOutline]
    private var members: [String: [SceneID]] = [:]

    public init(_ outlines: [FilmOutline]) {
        films = Dictionary(outlines.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        index()
    }

    /// Every analysed film in a folder (`*.plan.json` with its recipe).
    public static func load(folder: URL) -> Organiser {
        let fm = FileManager.default
        let list = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let plans = list.filter { $0.lastPathComponent.hasSuffix(".plan.json") }
        let scans: [FilmOutline] = plans.compactMap { url in
            let files = FilmFiles(plan: url)
            guard let plan = try? FilmPlan.load(url) else { return nil }
            return FilmOutline(name: files.name, plan: url, plan: plan, recipe: (try? Recipe.load(files.recipe)) ?? Recipe())
        }
        // films made of the scans' scenes
        let collections = list.filter { $0.lastPathComponent.hasSuffix(".film.json") }.map { url in
            FilmOutline(collection: String(url.lastPathComponent.dropLast(".film.json".count)), folder: folder,
                        recipe: (try? Recipe.load(url)) ?? Recipe())
        }
        return Organiser(scans + collections)
    }

    private mutating func index() {
        var m: [String: [SceneID]] = [:]
        for (name, f) in films {
            for k in f.starts.indices { m[owner(name, scene: k), default: []].append(SceneID(film: name, start: f.starts[k])) }
        }
        members = m
    }

    /// The film scene `k` of `film`'s scan goes to.
    public func owner(_ film: String, scene k: Int) -> String {
        guard let f = films[film] else { return film }
        let r = f.range(k)
        for (key, to) in f.recipe.give ?? [:] {
            if let a = Int(key), r.contains(a), to != film, films[to] != nil { return to }
        }
        return film
    }

    public func owner(of s: SceneID) -> String {
        guard let k = films[s.film]?.index(of: s.start) else { return s.film }
        return owner(s.film, scene: k)
    }

    /// The film's speed: its own, or for a film made of other scans' scenes, that of its first scene's scan.
    public func fps(of x: String) -> Double {
        guard let f = films[x] else { return 18 }
        if !f.isCollection { return f.fps }
        if let r = f.recipe.fps { return r }
        return sequence(of: x).first.flatMap { films[$0.film]?.fps } ?? f.fps
    }

    /// The scenes of film `x`, in the order they play.
    public func sequence(of x: String) -> [SceneID] {
        guard let fx = films[x] else { return [] }
        let candidates = members[x] ?? []
        let pool = Set(candidates)
        var placed: [SceneID] = []
        var seen = Set<SceneID>()
        for ref in fx.recipe.order ?? [] {
            let name = ref.film ?? x
            guard let f = films[name], let k = f.scene(of: ref.frame) else { continue }
            let id = SceneID(film: name, start: f.starts[k])
            // its own scenes, and copies of other films' scenes
            if pool.contains(id) || ref.copy == true, seen.insert(id).inserted { placed.append(id) }
        }
        let rest = candidates.filter { !seen.contains($0) }.sorted {
            ($0.film == x ? 0 : 1, $0.film, $0.start) < ($1.film == x ? 0 : 1, $1.film, $1.start)
        }
        for id in rest {
            if let j = placed.lastIndex(where: { $0.film == id.film && $0.start < id.start }) {
                placed.insert(id, at: j + 1)
            } else if let j = placed.firstIndex(where: { $0.film == id.film && $0.start > id.start }) {
                placed.insert(id, at: j)
            } else {
                placed.append(id)
            }
        }
        return placed
    }

    /// Fingerprint of everything film `x`'s export depends on: its scenes, their
    /// order and the recipes they come from.
    /// `legacy`: as earlier versions computed it (their export records still count).
    public func exportHash(_ x: String, legacy: Bool = false) -> String {
        let seq = sequence(of: x)
        let hash = { (r: Recipe?) in (legacy ? r?.legacyContentHash : r?.contentHash) ?? "" }
        var parts = [hash(films[x]?.recipe)]
        for name in Set(seq.map(\.film)).sorted() where name != x { parts.append(name + ":" + hash(films[name]?.recipe)) }
        parts.append(seq.map { "\($0.film)@\($0.start)" }.joined(separator: ","))
        let data = Data(parts.joined(separator: "|").utf8)
        return SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: films without scenes left

    /// Where the scenes of film `x`'s scan went when none is left in it: the films that have them,
    /// the one with most of them first. Empty while the film has scenes, or never had any.
    public func hosts(of x: String) -> [String] {
        guard let f = films[x], !f.isCollection, sequence(of: x).isEmpty else { return [] }
        var count: [String: Int] = [:]
        for k in f.starts.indices { count[owner(x, scene: k), default: 0] += 1 }
        return count.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map(\.key)
    }

    // MARK: parts of one film

    /// Puts the parts of a film ("…_pt1", "…_pt2"), one scan each, together in the first one, in
    /// the order of their numbers. Each part once, and only while its scenes are all its own:
    /// what the user did with them stays.
    /// `waiting`: scans that aren't analysed yet; a film whose first part is one waits for it.
    public mutating func joinParts(waiting: Set<String> = []) {
        var groups: [String: [(name: String, number: Int)]] = [:]
        for name in Set(films.values.filter { !$0.isCollection }.map(\.name)).union(waiting) {
            if let p = FilmTitle.part(of: name) { groups[p.base.lowercased(), default: []].append((name, p.number)) }
        }
        for (_, unsorted) in groups.sorted(by: { $0.key < $1.key }) {
            let parts = unsorted.sorted { ($0.number, $0.name) < ($1.number, $1.name) }
            // twice the same number: no telling which is meant
            guard parts.count > 1, Set(parts.map(\.number)).count == parts.count, films[parts[0].name] != nil else { continue }
            // the first part, or the one the user put it in
            let first = hosts(of: parts[0].name).first ?? parts[0].name
            guard parts.contains(where: { $0.name == first }) else { continue }
            let number = Dictionary(uniqueKeysWithValues: parts.map { ($0.name, $0.number) })
            for p in parts where p.name != first {
                guard let r = films[p.name]?.recipe, r.joined != true, r.give?.isEmpty != false else { continue }
                let scenes = sequence(of: p.name)
                let next = sequence(of: first).first { (number[$0.film] ?? 0) > p.number }
                move(scenes, to: first, before: next, from: Dictionary(scenes.map { ($0, p.name) }, uniquingKeysWith: { a, _ in a }))
                films[p.name]!.recipe.joined = true
                if r.reviewed != true { films[first]!.recipe.reviewed = nil }  // there is more to look through
            }
        }
    }

    /// The film's own title; for parts put together without one, their name without the part ("1986-06_Garden"). Else "".
    public func title(of x: String) -> String {
        let own = films[x]?.recipe.infoText("title") ?? ""
        guard own.isEmpty, let p = FilmTitle.part(of: x) else { return own }
        let joined = sequence(of: x).contains { $0.film != x && FilmTitle.part(of: $0.film)?.base.lowercased() == p.base.lowercased() }
        return joined ? p.base : ""
    }

    // MARK: years

    /// The year film `x` is listed under: the one in its info, else one its title or its name starts with;
    /// for a film made of scenes also the year of the scans they come from, when it is the same for all.
    public func year(of x: String) -> Int? {
        let r = films[x]?.recipe
        for text in [r?.infoText("year") ?? "", r?.infoText("title") ?? "", x] { if let y = Self.year(startOf: text) { return y } }
        guard films[x]?.isCollection == true else { return nil }
        let years = Set(sequence(of: x).map(\.film).filter { $0 != x && films[$0]?.isCollection == false }.map(year))
        return years.count == 1 ? years.first! : nil
    }

    /// 1989 for "1989", "1989-04-12 Birthday" or "1989_-_Birthday"; nil for "Clip 12", "19890" or "1024x768".
    static func year(startOf text: String) -> Int? {
        let digits = text.prefix { $0.isASCII && $0.isNumber }
        guard digits.count == 4, let y = Int(digits), (1900 ..< 2100).contains(y) else { return nil }
        return y
    }

    // MARK: changes

    /// Recipes after a change, by film name (only those that changed).
    public func changes(from old: Organiser) -> [String: Recipe] {
        films.compactMapValues { f in old.films[f.name]?.recipe == f.recipe ? nil : f.recipe }
    }

    /// Puts `scenes` into film `x`, before scene `before` (or at the end): to
    /// reorder a film, or to move scenes from one film to another.
    /// `from`: the film each scene was listed in, when that is a copy of it (the copy moves, not the scene).
    public mutating func move(_ scenes: [SceneID], to x: String, before: SceneID? = nil, from: [SceneID: String] = [:]) {
        guard films[x] != nil else { return }
        let moving = scenes.filter { films[$0.film]?.index(of: $0.start) != nil }
        guard !moving.isEmpty else { return }
        // copies dragged out of another film: that film loses its copy
        for s in moving {
            if let src = from[s], src != x, isCopy(s, in: src) { removeCopy(s, from: src) }
        }
        var seq = sequence(of: x).filter { !moving.contains($0) }
        let at = before.flatMap { b in seq.firstIndex(of: b) } ?? seq.count
        seq.insert(contentsOf: moving, at: at)
        for s in moving {
            // a copy stays a copy (here or in another film); a film's own scene changes film
            let copied = from[s].map { owner(of: s) != $0 } ?? false
            if !copied { setOwner(s, x) }
        }
        setOrder(x, seq)
    }

    /// Every scene of film `a` goes to the end of film `x`, in `a`'s order (its copies stay copies).
    public mutating func merge(_ a: String, into x: String) {
        guard a != x else { return }
        let seq = sequence(of: a)
        move(seq, to: x, from: Dictionary(seq.map { ($0, a) }, uniquingKeysWith: { f, _ in f }))
    }

    /// Scene `s` goes back to its own film, where it was in its scan.
    public mutating func sendHome(_ s: SceneID) {
        guard let f = films[s.film], let k = f.index(of: s.start) else { return }
        setOwner(s, s.film)
        // forget its place in its own film's order, so it follows the scene before it
        let r = f.range(k)
        var o = f.recipe.order ?? []
        o.removeAll { $0.film == nil && r.contains($0.frame) }
        films[s.film]!.recipe.order = o.isEmpty ? nil : o
        index()
        normalizeOrder(s.film)
    }

    /// After cutting scene `old` of `film` in two at `cut`: the new scene goes where its first half goes.
    public mutating func didSplit(_ film: String, scene old: Range<Int>, at cut: Int) {
        guard films[film] != nil, old.contains(cut), cut > old.lowerBound else { return }
        let firstHalf = (old.lowerBound + cut - 1) / 2
        // places in orders point at the first half; the second follows it (a copy lists it too)
        for name in films.keys {
            guard let o = films[name]!.recipe.order else { continue }
            var out: [SceneRef] = []
            for var r in o {
                guard (r.film ?? name) == film, old.contains(r.frame) else { out.append(r); continue }
                r.frame = firstHalf
                out.append(r)
                if r.copy == true { out.append(SceneRef(film: r.film, frame: (cut + old.upperBound - 1) / 2, copy: true)) }
            }
            films[name]!.recipe.order = out
        }
        var give = films[film]!.recipe.give ?? [:]
        if let (_, to) = give.first(where: { Int($0.key).map(old.contains) ?? false }) {
            for key in give.keys where Int(key).map(old.contains) ?? false { give[key] = nil }
            give[String(firstHalf)] = to
            give[String((cut + old.upperBound - 1) / 2)] = to
            films[film]!.recipe.give = give
        }
        index()
    }

    private mutating func setOwner(_ s: SceneID, _ x: String) {
        guard let f = films[s.film], let k = f.index(of: s.start) else { return }
        let r = f.range(k)
        var give = (f.recipe.give ?? [:]).filter { !(Int($0.key).map(r.contains) ?? false) }
        if x != s.film { give[String(f.anchor(k))] = x }
        // taken back from the other parts: it stays apart
        if give.isEmpty, f.recipe.give?.isEmpty == false, FilmTitle.part(of: s.film) != nil { films[s.film]!.recipe.joined = true }
        films[s.film]!.recipe.give = give.isEmpty ? nil : give
        index()
    }

    private mutating func setOrder(_ x: String, _ seq: [SceneID]) {
        films[x]!.recipe.order = seq.compactMap { s in
            guard let f = films[s.film], let k = f.index(of: s.start) else { return nil }
            return SceneRef(film: s.film == x ? nil : s.film, frame: f.anchor(k), copy: owner(of: s) == x ? nil : true)
        }
        normalizeOrder(x)
    }

    // MARK: copies

    /// Scene `s` plays in film `x` as a copy (it belongs to another film).
    public func isCopy(_ s: SceneID, in x: String) -> Bool {
        owner(of: s) != x && sequence(of: x).contains(s)
    }

    /// Copies of `scenes` go into film `x` (before `before`, else at its end); their own film keeps them.
    public mutating func copy(_ scenes: [SceneID], to x: String, before: SceneID? = nil) {
        guard films[x] != nil else { return }
        let adding = scenes.filter { films[$0.film]?.index(of: $0.start) != nil && owner(of: $0) != x }
        guard !adding.isEmpty else { return }
        var seq = sequence(of: x).filter { !adding.contains($0) }
        let at = before.flatMap { b in seq.firstIndex(of: b) } ?? seq.count
        seq.insert(contentsOf: adding, at: at)
        setOrder(x, seq)
    }

    /// Takes the copy of scene `s` out of film `x` (the scene stays in its own film).
    public mutating func removeCopy(_ s: SceneID, from x: String) {
        guard isCopy(s, in: x) else { return }
        setOrder(x, sequence(of: x).filter { $0 != s })
    }

    /// No `order` when it is the one the film would have anyway.
    private mutating func normalizeOrder(_ x: String) {
        guard films[x]?.recipe.order != nil else { return }
        let seq = sequence(of: x)
        let o = films[x]!.recipe.order
        films[x]!.recipe.order = nil
        if sequence(of: x) != seq { films[x]!.recipe.order = o }
    }
}
