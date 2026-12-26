import AppKit
import CoreVideo
import Observation
import OSLog
import SuperetteEngine

/// One open film: what is shown, the user's adjustments, playback and export.
let log = Logger(subsystem: "io.github.valentinvdb.superette", category: "film")

@MainActor @Observable
final class FilmModel {
    private(set) var film: Film?
    private(set) var recipe = Recipe()
    var error: String?
    var loading = false
    /// The library the film belongs to; it also runs every analysis.
    let library: Library
    /// The scan being opened (analysed first, if needed).
    private(set) var preparingFiles: ScanFiles?
    /// While a scan is being analysed: progress 0...1 and what is happening.
    var preparing: (fraction: Double, what: String)? {
        guard let f = preparingFiles else { return nil }
        return library.analysing[f.name] ?? (0, "Opening the scan")
    }
    @ObservationIgnored private var prepareTask: Task<Void, Never>?

    var frame = 0 {
        didSet {
            updateScene()
            if !isPlaying, frame != oldValue { requestFrame() }
        }
    }
    var mode: ViewMode = .restored {
        didSet { redraw() }
    }
    /// The detail area shows all scenes as a grid instead of the viewer.
    var contactSheet = false {
        didSet { if !contactSheet { redraw() } }
    }
    var zoom100 = false {
        didSet { redraw() }
    }
    private(set) var isPlaying = false
    var loopScene = false

    /// One picture per scene (middle frame, current colour), for the scene list.
    private(set) var thumbnails: [Int: NSImage] = [:]
    @ObservationIgnored private var thumbTask: Task<Void, Never>?
    @ObservationIgnored private var staleThumbs = Set<Int>()

    private(set) var exportProgress: Double?
    private(set) var exportMessage: String?

    /// The decoded scan frame on screen.
    @ObservationIgnored private(set) var shown: (index: Int, pixels: CVPixelBuffer)?
    @ObservationIgnored var redrawHandler: (() -> Void)?
    @ObservationIgnored private var fetching = false
    @ObservationIgnored private var playTask: Task<Void, Never>?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    /// Bumped when the film switches to a rebuilt plan (cuts, stability or colour changed).
    private(set) var planVersion = 0
    @ObservationIgnored private var replanTask: Task<Void, Never>?
    var plan: FilmPlan? { _ = planVersion; return film?.plan }
    /// Cuts and stability can be changed (the film was opened from its scan, so its analysis is at hand).
    var canReplan: Bool { _ = planVersion; return film?.canReplan ?? false }
    var frames: Int { plan?.frames ?? 0 }
    var fps: Double { recipe.fps ?? plan?.fps ?? 18 }
    /// The scene on screen. Kept apart from `frame`, so that views about the scene don't redraw at every frame.
    private(set) var scene = 0
    /// The current frame is its scene's first. Kept apart from `frame` for the same reason: only the
    /// time and the playhead may read `frame` in a view, or the window is laid out again at every frame.
    private(set) var atSceneStart = true

    private func updateScene() {
        let k = film?.plan.scene(of: frame) ?? 0
        if k != scene { scene = k }
        let start = film.map { $0.plan.scenes[k].start == frame } ?? true
        if start != atSceneStart { atSceneStart = start }
    }

    // MARK: opening

    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]

    /// Opens a plan, or a scan: a scan is analysed first (about a minute; the
    /// analysis is kept, so opening it again is quick) and gets a fresh plan
    /// with its recipe, in a `processed` folder near the scan.
    func open(_ url: URL) {
        log.info("open \(url.path, privacy: .public)")
        if Self.videoExtensions.contains(url.pathExtension.lowercased()) {
            prepare(scan: url)
            return
        }
        openedScan = nil
        loadPlan(url)
    }

    private func loadPlan(_ url: URL) {
        stop()
        saveNow()
        loading = true
        error = nil
        Task {
            do {
                let f = try await Film(plan: url)
                film = f
                recipe = f.recipe
                committed = f.recipe
                lastEdit = .distantPast
                shown = nil
                thumbnails = [:]
                staleThumbs = []  // the last film's scene numbers mean nothing here
                clearStrip()
                frame = min(frame, f.plan.frames - 1)
                if let s = pendingStart {
                    pendingStart = nil
                    frame = min(max(s, 0), f.plan.frames - 1)
                }
                updateScene()
                requestFrame()
                refreshThumbnails(Array(f.plan.scenes.indices), delay: .zero)
                if f.plan.framing ?? Framing.normal.rawValue != recipe.framingMode.rawValue { scheduleReplan() }
                if playAfterOpen {
                    playAfterOpen = false
                    play()
                }
                NSDocumentController.shared.noteNewRecentDocumentURL(url)
            } catch {
                log.error("open failed: \(error.localizedDescription, privacy: .public)")
                self.error = error.localizedDescription
            }
            loading = false
        }
    }

    init(library: Library) {
        self.library = library
    }

    private func prepare(scan: URL) {
        guard prepareTask == nil else { return }
        stop()
        saveNow()
        error = nil
        let files = library.item(scan: scan)?.files ?? ScanFiles(scan: scan, folder: ScanFiles.defaultFolder(for: scan))
        preparingFiles = files
        prepareTask = Task {
            let result = await library.prepare(files).result
            preparingFiles = nil
            prepareTask = nil
            switch result {
            case .success:
                NSDocumentController.shared.noteNewRecentDocumentURL(scan)
                openedScan = scan
                loadPlan(files.plan)
            case .failure(let error) where error is CancellationError:
                break
            case .failure(let error):
                log.error("analysis failed: \(error.localizedDescription, privacy: .public)")
                self.error = error.localizedDescription
            }
        }
    }

    /// The scan the open film came from (nil when a plan was opened directly).
    private(set) var openedScan: URL?

    /// The film shown or being opened (for the films list selection).
    var currentScan: URL? { preparingFiles?.scan ?? openedScan }

    func cancelPrepare() {
        if let f = preparingFiles { library.cancelAnalysis(f) }
    }


    /// Rebuilds the plan from the kept analysis after a recipe change (debounced, in the
    /// background) and switches to it when anything differs: scenes, flags, steadiness,
    /// deflicker (which depends on the scene colour).
    private func scheduleReplan() {
        guard let film, film.canReplan else { return }
        replanTask?.cancel()
        let r = recipe, old = film.plan
        replanTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            if Task.isCancelled { return }
            let result = await Task.detached(priority: .userInitiated) { Result { try film.buildPlan(for: r, comparedTo: old) } }.value
            guard !Task.isCancelled, self.film === film else { return }
            switch result {
            case .success(let p?):
                let scenesChanged = p.scenes.map(\.start) != old.scenes.map(\.start)
                let wasPlaying = isPlaying
                if scenesChanged { stop() }
                do {
                    try film.install(p)
                } catch {
                    self.error = error.localizedDescription
                    return
                }
                updateScene()
                planVersion += 1
                refreshLibrary()
                if scenesChanged {
                    thumbnails = [:]
                    staleThumbs = []
                    clearStrip()
                    refreshThumbnails(Array(p.scenes.indices), delay: .zero)
                }
                redraw()
                if wasPlaying, scenesChanged { play() }
            case .success(nil):
                break
            case .failure(let e):
                log.error("replan failed: \(e.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Keeps the film's line in the library (flags, exported or changed) up to date.
    func refreshLibrary() {
        guard let scan = openedScan ?? film.map({ URL(fileURLWithPath: $0.plan.source) }), let it = library.item(scan: scan) else { return }
        library.refresh(it.files)
    }

    // MARK: frames

    func redraw() { redrawHandler?() }

    /// Decode the current frame (off the main thread); while one decode runs,
    /// later requests collapse into one, so scrubbing stays responsive.
    func requestFrame() {
        guard let film, !fetching else { return }
        fetching = true
        let i = frame
        Task.detached(priority: .userInitiated) {
            let pb = try? film.source.frame(i)
            await MainActor.run {
                self.fetching = false
                if let pb { self.shown = (i, pb) }
                self.redraw()
                if self.frame != i, !self.isPlaying { self.requestFrame() }
            }
        }
    }

    func step(_ n: Int) {
        stop()
        frame = min(max(frame + n, 0), frames - 1)
    }

    func goToScene(_ k: Int) {
        guard let plan, plan.scenes.indices.contains(k) else { return }
        stop()
        frame = plan.scenes[k].start
    }

    /// The next scene to review, in the films' order (their scenes as organised).
    func nextFlagged() {
        guard let here = currentScene else { return }
        let o = organiser()
        var all: [SceneID] = []
        for it in filmsByYear.flatMap(\.films) { all += o.sequence(of: it.name) }
        if !all.contains(here) { all = o.sequence(of: outputFilm ?? o.owner(of: here)) + all }
        guard let i = all.firstIndex(of: here) else { return }
        for d in 1 ..< max(all.count, 1) {
            let s = all[(i + d) % all.count]
            if isFlagged(s, in: o) { return open(scene: s) }
        }
    }

    private func isFlagged(_ s: SceneID, in o: Organiser) -> Bool {
        if s.film == openName, let plan, let k = plan.scenes.firstIndex(where: { $0.start == s.start }) { return !flags(k).isEmpty }
        guard let f = o.films[s.film], let k = f.index(of: s.start) else { return false }
        return f.flagged.contains(k)
    }

    /// The scene before or after this one in its film's order (which may be in another scan).
    func stepScene(_ d: Int) {
        guard let here = currentScene else { return }
        let o = organiser()
        let seq = o.sequence(of: outputFilm ?? o.owner(of: here))
        guard let i = seq.firstIndex(of: here), seq.indices.contains(i + d) else { return }
        open(scene: seq[i + d])
    }

    /// The films listed, by year (nil: no year known, last), in the order of their names.
    var filmsByYear: [(year: Int?, films: [Library.Item])] {
        let o = organiser()
        // films with no scenes left are listed under the film that has them
        return Dictionary(grouping: library.shown.filter { o.hosts(of: $0.name).isEmpty }) { o.year(of: $0.name) }
            .sorted { ($0.key ?? .max) < ($1.key ?? .max) }
            .map { (year: $0.key, films: $0.value) }
    }

    // MARK: scenes in films

    struct SceneInfo {
        var removed = false
        var adjusted = false
        var flagged = false
        var duration = ""
    }

    /// What a scene row shows: live for the open film, from the library for the others.
    func sceneInfo(_ s: SceneID) -> SceneInfo {
        var i = SceneInfo()
        if s.film == openName, let plan, let k = plan.scenes.firstIndex(where: { $0.start == s.start }) {
            i.removed = isRemoved(k)
            i.adjusted = isAdjusted(k)
            i.flagged = !flags(k).isEmpty
            i.duration = timecode(plan.range(ofScene: k).count, fps: fps)
        } else if let f = organiser().films[s.film], let k = f.index(of: s.start) {
            i.removed = f.removed.contains(k)
            i.adjusted = f.adjusted.contains(k)
            i.flagged = f.flagged.contains(k)
            i.duration = timecode(f.range(k).count, fps: f.fps)
        }
        return i
    }

    func thumbnail(_ s: SceneID) -> NSImage? {
        if s.film == openName, let plan, let k = plan.scenes.firstIndex(where: { $0.start == s.start }) { return thumbnails[k] }
        return library.sceneThumbs[s]
    }

    /// Name of the open film's scan.
    var openName: String? { film?.files.name }

    /// The scene on screen.
    var currentScene: SceneID? {
        guard let openName, let plan else { return nil }
        return SceneID(film: openName, start: plan.scenes[scene].start)
    }

    /// The film chosen in the list, when the scene on screen is a copy there (it belongs to another).
    private(set) var viewing: String?

    /// The film being watched: the one the scene on screen belongs to, or the film
    /// it was opened in from the list when it is a copy there (that one plays and is exported).
    var outputFilm: String? {
        guard let s = currentScene else { return nil }
        let o = organiser()
        if let v = viewing, o.sequence(of: v).contains(s) { return v }
        return o.owner(of: s)
    }

    /// Scene `s` plays in film `x` as a copy (it belongs to another film).
    func isCopy(_ s: SceneID, in x: String) -> Bool { organiser().owner(of: s) != x }

    /// One scene of the film on screen, in the film's order (it may come from another scan).
    struct TimelineScene {
        let id: SceneID
        let frames: Range<Int>
        let number: Int
        let out: Bool
        let name: String
    }

    /// The film the scene on screen belongs to, scene by scene in its order
    /// (as it plays and is exported); the open scan's scenes if it isn't in one.
    func filmTimeline() -> [TimelineScene] {
        guard let here = currentScene else { return [] }
        let o = organiser()
        var seq = o.sequence(of: outputFilm ?? o.owner(of: here))
        if !seq.contains(here), let plan, let openName { seq = plan.scenes.map { SceneID(film: openName, start: $0.start) } }
        return seq.compactMap { s in
            guard let (r, _) = sceneRange(s) else { return nil }
            return TimelineScene(id: s, frames: r, number: sceneNumber(s), out: isLeftOut(s), name: sceneName(s))
        }
    }

    /// Where each scene starts in the film on screen, counting what is in it (kept until the film changes).
    var filmStarts: (starts: [SceneID: Int], total: Int) {
        let film = outputFilm
        let key = OrganiserKey(library: library.organiserVersion, film: film, plan: planVersion, recipe: recipe)
        if let (k, v) = startsCache, k == key { return v }
        var at = 0
        var starts: [SceneID: Int] = [:]
        for s in filmTimeline() {
            starts[s.id] = at
            if !s.out { at += s.frames.count }
        }
        startsCache = (key, (starts, at))
        return (starts, at)
    }
    @ObservationIgnored private var startsCache: (OrganiserKey, (starts: [SceneID: Int], total: Int))?

    /// The library's organisation with this film as it is in memory (its newest recipe and plan).
    func organiser() -> Organiser {
        let key = OrganiserKey(library: library.organiserVersion, film: openName, plan: planVersion, recipe: recipe)
        if let (k, o) = organiserCache, k == key { return o }
        let o = buildOrganiser()
        organiserCache = (key, o)
        return o
    }

    private struct OrganiserKey: Equatable {
        var library: Int
        var film: String?
        var plan: Int
        var recipe: Recipe
    }

    @ObservationIgnored private var organiserCache: (OrganiserKey, Organiser)?

    private func buildOrganiser() -> Organiser {
        var outlines = library.items.compactMap(\.outline).filter { $0.name != openName }
        if let film, let plan {
            outlines.append(FilmOutline(name: film.files.name, plan: film.files.plan, plan: plan, recipe: recipe))
        }
        return Organiser(outlines)
    }

    /// Shows scene `s`, opening its scan if needed.
    /// `film`: the film it is watched in (it may be a copy there); by default the one being watched, if the scene is in it.
    func open(scene s: SceneID, in film: String? = nil, at f: Int? = nil, play: Bool = false) {
        if let film { viewing = film } else if let v = viewing, !organiser().sequence(of: v).contains(s) { viewing = nil }
        if s.film == openName, let plan, let k = plan.scenes.firstIndex(where: { $0.start == s.start }) {
            goToScene(k)
            if let f { frame = min(max(f, 0), plan.frames - 1) }
            if play { self.play() }
            return
        }
        guard let it = library.item(named: s.film) else { return }
        pendingStart = f ?? s.start
        playAfterOpen = play
        if it.outline != nil { openedScan = it.files.scan; loadPlan(it.files.plan) } else { open(it.files.scan) }
    }

    /// Opens a film from the list: its first scene (which may come from another scan).
    func openFilm(_ name: String) {
        if let s = organiser().sequence(of: name).first { return open(scene: s, in: name) }
        if let it = library.item(named: name), !it.files.isCollection { open(it.files.scan) }
    }

    @ObservationIgnored private var pendingStart: Int?
    @ObservationIgnored private var playAfterOpen = false

    func recipeURL(_ name: String) -> URL? {
        name == openName ? film?.files.recipe : library.item(named: name)?.files.recipe
    }

    /// Applies an organisation change: the recipes it touched, as one undo step.
    func organise(_ change: (inout Organiser) -> Void) {
        let old = organiser()
        var new = old
        change(&new)
        commit(new.changes(from: old), old: old)
    }

    func commit(_ edits: [String: Recipe], old: Organiser) {
        var changes = edits
        infoTask?.cancel()
        for (name, info) in pendingInfo {
            guard var r = changes[name] ?? (name == openName ? recipe : old.films[name]?.recipe) else { continue }
            for (k, v) in info { r.setInfo(k, v) }
            if edits[name] != nil || r != old.films[name]?.recipe { changes[name] = r }
        }
        if !pendingInfo.isEmpty { pendingInfo = [:] }
        guard !changes.isEmpty else { return }
        var before: [String: Recipe] = [:]
        for name in changes.keys { before[name] = name == openName ? committed : old.films[name]?.recipe }
        undoStack.append(Snapshot(recipes: before))
        redoStack = []
        lastEdit = .distantPast
        restore(Snapshot(recipes: changes))
    }

    /// `from`: the film each scene was listed in (a copy listed there moves as a copy).
    func moveScenes(_ scenes: [SceneID], to x: String, before: SceneID? = nil, from: [SceneID: String] = [:]) {
        organise { $0.move(scenes, to: x, before: before, from: from) }
    }

    /// The scenes play in film `x` too; they stay in their own film (one scene, two places).
    func copyScenes(_ scenes: [SceneID], to x: String, before: SceneID? = nil) {
        organise { $0.copy(scenes, to: x, before: before) }
    }

    /// Takes the copy of `s` out of film `x`; the scene stays in its own film.
    func removeCopy(_ s: SceneID, from x: String) {
        organise { $0.removeCopy(s, from: x) }
    }

    func mergeFilm(_ a: String, into x: String) { organise { $0.merge(a, into: x) } }

    /// The film's own name (its recipe's title): shown in the list, written into its
    /// export and used for the export's file name. Empty: back to the scan's name.
    func title(of name: String) -> String {
        name == openName ? recipe.infoText("title") : organiser().films[name]?.recipe.infoText("title") ?? ""
    }

    func rename(_ name: String, to title: String) {
        let old = organiser()
        guard var r = old.films[name]?.recipe, r.infoText("title") != title else { return }
        r.setInfo("title", title)
        commit([name: r], old: old)
    }

    func sendHome(_ s: SceneID) { organise { $0.sendHome(s) } }

    /// The films with no scenes left, by the film that has them (or most of them).
    var emptiedFilms: [String: [Library.Item]] {
        let o = organiser()
        return library.items.reduce(into: [:]) { d, it in
            if let h = o.hosts(of: it.name).first { d[h, default: []].append(it) }
        }
    }

    /// Shows the scenes of an emptied film in the film they went to, picked in the filmstrip.
    func showMoved(_ name: String) {
        let o = organiser()
        guard let host = o.hosts(of: name).first else { return }
        let scenes = o.sequence(of: host).filter { $0.film == name }
        guard let first = scenes.first else { return }
        open(scene: first, in: host)
        selection = Set(scenes)
    }

    /// Puts new parts of a film ("…_pt2") with its first one. Not an undo step, since the user
    /// didn't do it: *Bring Its Scenes Back* takes a part out for good.
    func joinParts() {
        let old = organiser()
        var new = old
        new.joinParts(waiting: Set(library.items.filter {
            if case .failed = $0.progress { return false }
            return $0.outline == nil
        }.map(\.name)))
        let changes = new.changes(from: old)
        if !changes.isEmpty { restore(Snapshot(recipes: changes)) }
    }

    /// Takes all the scenes of a film's scan back from the films they went to.
    func bringBack(_ name: String) {
        organise { o in
            for start in o.films[name]?.starts ?? [] where o.owner(of: SceneID(film: name, start: start)) != name {
                o.sendHome(SceneID(film: name, start: start))
            }
        }
    }

    // MARK: films made of scenes

    /// A film with no scan of its own, made of scenes from the scans.
    func isCollection(_ name: String) -> Bool { library.item(named: name)?.files.isCollection == true }

    /// A film the list should start renaming (a new one); the list clears it.
    var renameRequest: String?

    /// Review (what is wrong, what stays in the film) or Restore (how it looks): what the inspector shows.
    var workMode = WorkMode(rawValue: UserDefaults.standard.string(forKey: "workMode") ?? "") ?? .restore {
        didSet { UserDefaults.standard.set(workMode.rawValue, forKey: "workMode") }
    }
    /// Only the picture, without the panels around it.
    var focusMode = false
    /// The scenes picked in the filmstrip (⌘- and ⇧-click), see `picked`.
    var selection = Set<SceneID>()
    /// The scenes being dragged, and the film they were listed in.
    @ObservationIgnored var dragged: (scenes: [SceneID], from: String)?
    /// The scene whose name is being typed in the filmstrip.
    var renamingScene: SceneID?

    /// Makes a new film titled `title` and moves `scenes` into it, in this order.
    /// Its file goes next to the first scene's scan's files.
    /// `copy`: copies of the scenes go there (they stay where they are); `from`: as for `moveScenes`.
    @discardableResult
    func newFilm(title: String, scenes: [SceneID], copy: Bool = false, from: [SceneID: String] = [:]) -> String? {
        guard let first = scenes.first, let home = library.item(named: first.film) ?? library.item(named: organiser().owner(of: first)) else { return nil }
        let folder = home.files.folder
        let name = library.freeName(title, in: folder)
        let files = ScanFiles(collection: name, folder: folder)
        var r = Recipe()
        r.setInfo("title", title)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try r.save(files.recipe, keepEmpty: true)
        } catch {
            self.error = error.localizedDescription
            return nil
        }
        library.add(collection: files)
        if copy { copyScenes(scenes, to: name) } else { moveScenes(scenes, to: name, from: from) }
        renameRequest = name
        return name
    }

    /// Starts a new film at scene `s`: it and every scene after it in its film move there.
    func splitFilm(at s: SceneID, in film: String? = nil) {
        let o = organiser()
        let film = film ?? o.owner(of: s)
        let seq = o.sequence(of: film)
        guard let i = seq.firstIndex(of: s), i > 0 else { return }
        let base = { let t = title(of: film); return t.isEmpty ? film : t }()
        // "<film> (part 2)", or the next part number when the film was split before
        var n = 2
        while library.items.contains(where: { title(of: $0.name) == "\(base) (part \(n))" || $0.name == "\(base) (part \(n))" }) { n += 1 }
        let rest = Array(seq[i...])
        newFilm(title: "\(base) (part \(n))", scenes: rest, from: Dictionary(rest.map { ($0, film) }, uniquingKeysWith: { a, _ in a }))
    }

    /// A new film's default title, free in the list.
    func untitledFilm() -> String {
        var t = "Untitled film", n = 2
        while library.items.contains(where: { title(of: $0.name) == t || $0.name == t }) {
            t = "Untitled film \(n)"
            n += 1
        }
        return t
    }

    /// Deletes a film made of scenes: its scenes go back to their scans, its file to the Trash.
    func deleteFilm(_ name: String) {
        guard let it = library.item(named: name), it.files.isCollection else { return }
        // its own scenes go home; copies of other films' scenes just go
        let o = organiser()
        let scenes = o.sequence(of: name).filter { o.owner(of: $0) == name }
        if !scenes.isEmpty { organise { o in for s in scenes { o.sendHome(s) } } }
        let fm = FileManager.default
        for url in [it.files.recipe, ExportRecord.url(forPlan: it.files.plan)] where fm.fileExists(atPath: url.path) {
            try? fm.trashItem(at: url, resultingItemURL: nil)
        }
        library.remove(collection: name)
    }

    /// The scene's frames in its own scan, and that scan's recipe.
    func sceneRange(_ s: SceneID) -> (Range<Int>, Recipe)? {
        if s.film == openName, let plan, let k = plan.scenes.firstIndex(where: { $0.start == s.start }) {
            return (plan.range(ofScene: k), recipe)
        }
        if let f = organiser().films[s.film], let k = f.index(of: s.start) { return (f.range(k), f.recipe) }
        return nil
    }

    /// The scene's number: its place in the film on screen, or in its own scan when it isn't in that film.
    func sceneNumber(_ s: SceneID) -> Int {
        if let k = filmScenes.firstIndex(of: s) { return k + 1 }
        if s.film == openName, let plan, let k = plan.scenes.firstIndex(where: { $0.start == s.start }) { return k + 1 }
        return (organiser().films[s.film]?.index(of: s.start)).map { $0 + 1 } ?? 0
    }

    /// The name the user gave the scene ("" if none).
    func sceneName(_ s: SceneID) -> String { sceneRange(s).map { $0.1.name(of: $0.0) } ?? "" }

    /// "Name" or "Scene 3".
    func sceneLabel(_ s: SceneID) -> String {
        let n = sceneName(s)
        return n.isEmpty ? "Scene \(sceneNumber(s))" : n
    }

    func renameScene(_ s: SceneID, to name: String) {
        let old = organiser()
        guard let (range, rec) = sceneRange(s), rec.name(of: range) != name.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        var r = rec
        r.setName(name, of: range)
        commit([s.film: r], old: old)
    }

    // MARK: playback

    func togglePlay() { isPlaying ? stop() : play() }

    /// Plays from the current frame in the film's order: the scenes that follow in this
    /// scan play on; a scene from another scan opens that scan and playback goes on there.
    func play() {
        guard let film, let plan, let here = currentScene, !isPlaying else { return }
        var ranges: [Range<Int>] = []
        var next: SceneID?
        if loopScene {
            ranges = [plan.range(ofScene: scene)]
        } else {
            let seq = organiser().sequence(of: outputFilm ?? here.film)
            var i = seq.firstIndex(of: here) ?? 0
            while i < seq.count, seq[i].film == here.film, let k = plan.scenes.firstIndex(where: { $0.start == seq[i].start }) {
                ranges.append(plan.range(ofScene: k))
                i += 1
            }
            // left-out scenes of other scans: not worth opening them only to skip them
            while i < seq.count, seq[i].film != here.film, isLeftOut(seq[i]) { i += 1 }
            if i < seq.count { next = seq[i] }
            if ranges.isEmpty { ranges = [plan.range(ofScene: scene)] }
        }
        var first = frame
        if !ranges[0].contains(first) || (ranges.count == 1 && first == ranges[0].upperBound - 1) { first = ranges[0].lowerBound }
        ranges[0] = first ..< ranges[0].upperBound
        isPlaying = true
        let fps = self.fps, loop = loopScene, kept = recipe.keptFrames(of: plan), whole = plan.range(ofScene: scene)
        playTask = Task.detached(priority: .userInitiated) {
            let clock = ContinuousClock()
            repeat {
                let t0 = clock.now
                var shownCount = 0
                for range in ranges {
                    guard let reader = try? film.source.reader(from: range.lowerBound, to: range.upperBound - 1) else { continue }
                    while let (i, pb) = reader.next() {
                        if Task.isCancelled { return }
                        if !kept[i], !(loop && !kept[range.lowerBound]) { if i == range.upperBound - 1 { break }; continue }  // left out
                        try? await Task.sleep(until: t0 + .seconds(Double(shownCount) / fps), clock: clock)
                        shownCount += 1
                        if Task.isCancelled { return }
                        await MainActor.run {
                            self.shown = (i, pb)
                            self.frame = i
                            self.redraw()
                        }
                        if i == range.upperBound - 1 { break }
                    }
                }
                if loop { ranges = [whole] }
            } while loop && !Task.isCancelled
            await MainActor.run {
                self.isPlaying = false
                if let next, !Task.isCancelled { self.open(scene: next, play: true) }
            }
        }
    }

    func stop() {
        playTask?.cancel()
        playTask = nil
        if isPlaying {
            isPlaying = false
            requestFrame()
        }
    }

    // MARK: adjustments

    func sceneOverrides(_ k: Int? = nil) -> Overrides {
        guard let plan, plan.scenes.indices.contains(k ?? scene) else { return Overrides() }
        return recipe.sceneOverrides(k ?? scene, of: plan)
    }

    var look: Overrides { recipe.look ?? Overrides() }

    /// Scene `k` is left out of the film entirely (blank film).
    func isRemoved(_ k: Int) -> Bool {
        guard let plan, plan.scenes.indices.contains(k) else { return false }
        let r = plan.range(ofScene: k)
        return recipe.removedRuns(of: plan).contains { $0.lowerBound <= r.lowerBound && $0.upperBound >= r.upperBound - 1 }
    }

    /// Scene `k` is blank film that was detected automatically (it can be kept).
    func isBlank(_ k: Int) -> Bool {
        guard let plan, plan.scenes.indices.contains(k) else { return false }
        let r = plan.range(ofScene: k)
        return (plan.blankRuns ?? []).contains { $0.count == 2 && $0[0] <= r.lowerBound && $0[1] >= r.upperBound - 1 }
    }

    func setLeftOut(_ out: Bool, scene k: Int) {
        guard let openName, let plan, plan.scenes.indices.contains(k) else { return }
        setLeftOut(out, scenes: [SceneID(film: openName, start: plan.scenes[k].start)])
    }

    // MARK: reviewing

    /// The film is marked as looked through.
    func isReviewed(_ name: String) -> Bool { organiser().films[name]?.recipe.reviewed == true }

    func setReviewed(_ on: Bool, film name: String) {
        let old = organiser()
        guard var r = old.films[name]?.recipe, (r.reviewed == true) != on else { return }
        r.reviewed = on ? true : nil
        commit([name: r], old: old)
    }

    /// The codes of the scene's flags, dismissed or not.
    private func flagCodes(_ s: SceneID) -> [String] {
        if s.film == openName, let plan, let k = plan.scenes.firstIndex(where: { $0.start == s.start }) { return plan.scenes[k].flags.map(\.code) }
        guard let f = organiser().films[s.film], let k = f.index(of: s.start), f.flagCodes.indices.contains(k) else { return [] }
        return f.flagCodes[k]
    }

    /// The scene has flags the user hasn't dismissed.
    func isFlagged(_ s: SceneID) -> Bool { sceneInfo(s).flagged }

    /// The scene had flags and they are all dismissed: it was checked.
    func isChecked(_ s: SceneID) -> Bool { !flagCodes(s).isEmpty && !isFlagged(s) }

    /// Marks scenes as checked (all their flags dismissed), or flags them again, as one undo step.
    func setChecked(_ on: Bool, scenes: [SceneID]) {
        let old = organiser()
        var changes: [String: Recipe] = [:]
        for s in scenes {
            guard let (range, rec) = sceneRange(s) else { continue }
            var r = changes[s.film] ?? rec
            r.setChecked(on, codes: flagCodes(s), scene: range)
            changes[s.film] = r
        }
        commit(changes.filter { $0.value.normalized() != old.films[$0.key]?.recipe.normalized() }, old: old)
    }

    /// Checks the flagged scenes, or flags them again when none is flagged any more.
    func toggleChecked(_ scenes: [SceneID]) {
        let withFlags = scenes.filter { !flagCodes($0).isEmpty }
        guard !withFlags.isEmpty else { return }
        setChecked(withFlags.contains(where: isFlagged), scenes: withFlags)
    }

    /// The scene is blank film the analysis found.
    func isBlank(_ s: SceneID) -> Bool {
        guard let (r, _) = sceneRange(s), let f = organiser().films[s.film] else { return false }
        return f.blankRuns.contains { $0.count == 2 && $0[0] <= r.lowerBound && $0[1] >= r.upperBound - 1 }
    }

    /// The scene is left out of its film (by hand, or as blank film).
    func isLeftOut(_ s: SceneID) -> Bool { sceneInfo(s).removed }

    /// Leaves scenes out of their films, or brings them back (blank film too), as one undo step.
    func setLeftOut(_ out: Bool, scenes: [SceneID]) {
        let old = organiser()
        var changes: [String: Recipe] = [:]
        for s in scenes {
            guard let (range, rec) = sceneRange(s), let f = old.films[s.film] else { continue }
            var r = changes[s.film] ?? rec
            r.setLeftOut(out, frames: range, blankRuns: f.blankRuns, filmFrames: f.frames)
            changes[s.film] = r
        }
        commit(changes.filter { $0.value.normalized() != old.films[$0.key]?.recipe.normalized() }, old: old)
    }

    /// Leaves the scenes out, or brings them all back when they are all left out already.
    func toggleLeftOut(_ scenes: [SceneID]) {
        guard !scenes.isEmpty else { return }
        setLeftOut(!scenes.allSatisfy(isLeftOut), scenes: scenes)
    }

    func isAdjusted(_ k: Int) -> Bool {
        guard let plan, plan.scenes.indices.contains(k) else { return false }
        return !recipe.sceneOverrides(k, of: plan).normalized().isEmpty
    }

    func setScene(_ o: Overrides, scene k: Int? = nil) {
        guard let plan, plan.scenes.indices.contains(k ?? scene) else { return }
        let k = k ?? scene
        recipe.setSceneOverrides(o, scene: k, of: plan)
        changed(scenes: [k])
    }

    func setLook(_ o: Overrides) {
        recipe.look = o
        changed(scenes: nil)
    }

    func setFPS(_ fps: Double?) {
        let wasPlaying = isPlaying
        stop()
        let old = organiser()
        let others = Set(scansInFilm + [outputFilm].compactMap { $0 }).subtracting([openName].compactMap { $0 })
        if others.isEmpty {
            recipe.fps = fps == plan?.fps ? nil : fps
            changed(scenes: [])
        } else {  // the film and all the scans it has scenes from
            var changes: [String: Recipe] = [:]
            for name in others.union([openName].compactMap { $0 }) {
                guard let f = old.films[name] else { continue }
                var r = f.recipe
                r.fps = fps == f.planFPS && !f.isCollection ? nil : fps
                if r != f.recipe { changes[name] = r }
            }
            commit(changes, old: old)
        }
        if wasPlaying { play() }
    }

    // MARK: framing, steadiness and cuts

    var framing: Framing { recipe.framingMode }

    /// How much of the picture is kept, in the film on screen: for every scan it has scenes from,
    /// so that all its scenes are framed alike.
    func setFraming(_ f: Framing) {
        guard let openName else { return }
        let old = organiser()
        var names = Set([openName])
        if let x = outputFilm { names.formUnion(old.sequence(of: x).map(\.film)) }
        var changes: [String: Recipe] = [:]
        for name in names {
            guard var r = name == openName ? recipe : old.films[name]?.recipe, r.framingMode != f else { continue }
            r.framingMode = f
            changes[name] = r
        }
        commit(changes, old: old)
    }

    static let stabilityLevels = ["off", "light", "normal", "strong"]

    func stability(_ k: Int? = nil) -> String {
        sceneOverrides(k).stability ?? recipe.stability ?? "normal"
    }

    func setStability(_ s: String, scene k: Int? = nil) {
        var o = sceneOverrides(k)
        o.stability = s == "normal" && recipe.stability == nil ? nil : s
        setScene(o, scene: k)
    }

    /// A cut can go at the current frame: not on a scene's first frame, not in left-out film.
    var canSplit: Bool {
        guard canReplan, let plan else { return false }
        return plan.scenes.indices.contains(scene) && !atSceneStart && !isRemoved(scene)
    }

    /// Scene `k` can be joined with the one before (neither is left-out blank film).
    func canJoin(_ k: Int? = nil) -> Bool {
        let k = k ?? scene
        guard canReplan, k > 0, !isRemoved(k), !isRemoved(k - 1), !isBlank(k), !isBlank(k - 1), let openName else { return false }
        // both in the same film
        let o = organiser()
        return o.owner(openName, scene: k) == o.owner(openName, scene: k - 1)
    }

    /// New scene from the current frame on (a cut the analysis found within 5 frames moves here).
    func splitScene() {
        guard canSplit, let film, let auto = try? film.automaticCuts() else { return }
        let f = frame
        var c = recipe.cuts ?? Recipe.Cuts()
        var remove = (c.remove ?? []).filter { abs($0 - f) > 5 }
        if !auto.contains(f) {
            remove += auto.filter { abs($0 - f) <= 5 }
            c.add = Array(Set((c.add ?? []) + [f])).sorted()
        }
        c.remove = remove.isEmpty ? nil : remove.sorted()
        if c.add?.isEmpty == true { c.add = nil }
        // the new scene goes where the scene it comes from goes (its film, its place)
        let old = organiser()
        var new = old
        let r = plan!.range(ofScene: scene), name = openName!
        new.didSplit(name, scene: r, at: f)
        var changes = new.changes(from: old)
        var mine = changes[name] ?? recipe
        mine.cuts = c.add == nil && c.remove == nil ? nil : c
        changes[name] = mine
        commit(changes, old: old)
    }

    /// Removes the cut at the start of scene `k`.
    func joinWithPrevious(_ k: Int? = nil) {
        let k = k ?? scene
        guard canJoin(k), let plan, let film, let auto = try? film.automaticCuts() else { return }
        let s = plan.scenes[k].start
        var c = recipe.cuts ?? Recipe.Cuts()
        c.add = (c.add ?? []).filter { $0 != s }
        if auto.contains(s) { c.remove = Array(Set((c.remove ?? []) + [s])).sorted() }
        if c.add?.isEmpty == true { c.add = nil }
        recipe.cuts = c.add == nil && c.remove == nil ? nil : c
        changed(scenes: [])
    }

    /// The open scan's scene numbers of these scenes, when they can become one: next to each
    /// other in the scan, in the same film, none left out or blank film.
    func joinable(_ scenes: [SceneID]) -> [Int]? {
        guard canReplan, scenes.count > 1, let plan, let openName, scenes.allSatisfy({ $0.film == openName }) else { return nil }
        let ks = scenes.compactMap { s in plan.scenes.firstIndex { $0.start == s.start } }.sorted()
        guard ks.count == scenes.count, ks.last! - ks.first! == ks.count - 1 else { return nil }
        return ks.dropFirst().allSatisfy { canJoin($0) } ? ks : nil
    }

    /// Makes scenes next to each other in the scan one scene (one undo step).
    func joinScenes(_ scenes: [SceneID]) {
        guard let ks = joinable(scenes), let plan, let film, let auto = try? film.automaticCuts() else { return }
        var c = recipe.cuts ?? Recipe.Cuts()
        for k in ks.dropFirst() {
            let s = plan.scenes[k].start
            c.add = (c.add ?? []).filter { $0 != s }
            if auto.contains(s) { c.remove = Array(Set((c.remove ?? []) + [s])).sorted() }
        }
        if c.add?.isEmpty == true { c.add = nil }
        recipe.cuts = c.add == nil && c.remove == nil ? nil : c
        lastEdit = .distantPast  // its own undo step
        changed(scenes: [])
    }

    // MARK: undo

    /// Recipes as they were before an edit, by film name (moving scenes touches several films).
    struct Snapshot {
        var recipes: [String: Recipe]
    }

    /// States before earlier edits; edits less than a second apart (a slider drag) are one step.
    private(set) var undoStack: [Snapshot] = []
    private(set) var redoStack: [Snapshot] = []
    @ObservationIgnored private var committed = Recipe()
    @ObservationIgnored private var lastEdit = Date.distantPast

    var canUndo: Bool { !undoStack.isEmpty || !pendingInfo.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    func undo() {
        saveInfo()
        guard let s = undoStack.popLast() else { return }
        redoStack.append(current(s))
        restore(s)
    }

    func redo() {
        saveInfo()
        guard let s = redoStack.popLast() else { return }
        undoStack.append(current(s))
        restore(s)
    }

    /// The recipes of the same films as they are now.
    private func current(_ s: Snapshot) -> Snapshot {
        var r: [String: Recipe] = [:]
        for name in s.recipes.keys {
            r[name] = name == openName ? recipe : recipeURL(name).flatMap { try? Recipe.load($0) } ?? Recipe()
        }
        return Snapshot(recipes: r)
    }

    private func restore(_ s: Snapshot) {
        lastEdit = .distantPast
        for (name, r) in s.recipes {
            if name == openName {
                recipe = r
                committed = r
                apply(scenes: nil)
            } else if let it = library.item(named: name) {
                let reframed = it.outline.map { $0.recipe.framingMode != r.framingMode } ?? false
                do { try r.save(it.files.recipe, keepEmpty: it.files.isCollection) } catch { self.error = error.localizedDescription }
                library.refresh(it.files)
                if reframed, !it.files.isCollection {
                    let t = library.replan(it.files)
                    // opened meanwhile, with the old plan
                    Task { await t.value; if name == openName { scheduleReplan() } }
                }
            }
        }
    }

    // MARK: film info

    /// Of the film on screen, whichever scan the scene comes from.
    func info(_ key: String) -> String {
        guard let name = outputFilm, name != openName else { return recipe.infoText(key) }
        return pendingInfo[name]?[key] ?? organiser().films[name]?.recipe.infoText(key) ?? ""
    }

    func setInfo(_ key: String, _ value: String) {
        guard value != info(key) else { return }
        guard let name = outputFilm, name != openName else {
            recipe.setInfo(key, value)
            changed(scenes: [])
            return
        }
        // another film's files are read again when they are saved: not at every key
        pendingInfo[name, default: [:]][key] = value
        infoTask?.cancel()
        infoTask = Task {
            try? await Task.sleep(for: .seconds(0.8))
            if !Task.isCancelled { saveInfo() }
        }
    }

    /// Typed details of films other than the open one, not saved yet.
    private var pendingInfo: [String: [String: String]] = [:]
    @ObservationIgnored private var infoTask: Task<Void, Never>?

    private func saveInfo() {
        if !pendingInfo.isEmpty { commit([:], old: organiser()) }
    }

    // MARK: copy and paste

    private(set) var copiedSettings: Overrides?

    func copySceneSettings() { copiedSettings = sceneOverrides() }

    func pasteSceneSettings() {
        guard let o = copiedSettings else { return }
        setScene(o)
    }

    // MARK: flags

    /// Flags of scene `k` that the user hasn't dismissed (dismissals show at once,
    /// before the plan is rebuilt).
    func flags(_ k: Int? = nil) -> [FilmPlan.Flag] {
        guard let plan, plan.scenes.indices.contains(k ?? scene) else { return [] }
        let k = k ?? scene
        let r = plan.range(ofScene: k)
        let gone = (recipe.dismiss ?? [:]).filter { Int($0.key).map { r.contains($0) } ?? false }.flatMap(\.value)
        return plan.scenes[k].flags.filter { !gone.contains($0.code) }
    }

    func dismissFlag(_ code: String, scene k: Int? = nil) {
        guard let plan, plan.scenes.indices.contains(k ?? scene) else { return }
        let k = k ?? scene
        let r = plan.range(ofScene: k)
        var d = recipe.dismiss ?? [:]
        let key = d.keys.first { Int($0).map { r.contains($0) } ?? false } ?? String((r.lowerBound + r.upperBound) / 2)
        d[key] = Array(Set((d[key] ?? []) + [code])).sorted()
        recipe.dismiss = d
        changed(scenes: [])
    }

    func restoreFlags(scene k: Int? = nil) {
        guard let plan, plan.scenes.indices.contains(k ?? scene) else { return }
        let r = plan.range(ofScene: k ?? scene)
        recipe.dismiss = (recipe.dismiss ?? [:]).filter { !(Int($0.key).map { r.contains($0) } ?? false) }
        if recipe.dismiss?.isEmpty == true { recipe.dismiss = nil }
        changed(scenes: [])
    }

    func hasDismissed(scene k: Int? = nil) -> Bool {
        guard let plan, plan.scenes.indices.contains(k ?? scene) else { return false }
        let r = plan.range(ofScene: k ?? scene)
        return (recipe.dismiss ?? [:]).keys.contains { Int($0).map { r.contains($0) } ?? false }
    }

    private func changed(scenes: [Int]?) {
        let now = Date()
        if recipe != committed {
            if now.timeIntervalSince(lastEdit) > 1, let openName { undoStack.append(Snapshot(recipes: [openName: committed])) }
            redoStack = []
            committed = recipe
        }
        lastEdit = now
        apply(scenes: scenes)
    }

    private func apply(scenes: [Int]?) {
        do {
            try film?.update(recipe, scenes: scenes)
        } catch {
            self.error = error.localizedDescription
        }
        scheduleReplan()
        redraw()
        scheduleSave()
        if let plan { refreshThumbnails(scenes ?? Array(plan.scenes.indices)) }
    }

    /// Renders scene thumbnails in the background, a little after the last
    /// change so dragging a slider doesn't queue a render per step.
    func refreshThumbnails(_ scenes: [Int], delay: Duration = .milliseconds(300)) {
        guard let film, !scenes.isEmpty else { return }
        staleThumbs.formUnion(scenes)
        thumbTask?.cancel()
        thumbTask = Task {
            try? await Task.sleep(for: delay)
            while !Task.isCancelled, let k = staleThumbs.min() {
                staleThumbs.remove(k)
                guard k < film.plan.scenes.count, film === self.film else { continue }  // scenes changed meanwhile
                let r = film.plan.range(ofScene: k)
                let i = (r.lowerBound + r.upperBound - 1) / 2
                let img = await Task.detached(priority: .utility) { () -> CGImage? in
                    guard let pb = try? film.source.frame(i) else { return nil }
                    return try? film.renderer.thumbnail(source: pb, frame: i)
                }.value
                if let img { thumbnails[k] = NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height)) }
                stripDone = stripDone.filter { !r.contains($0) }  // its colour changed there too
            }
            if !Task.isCancelled { renderStrip() }
        }
    }

    // MARK: filmstrip pictures

    /// Frames of the open scan shown in the filmstrip, where a scene is wide enough for several.
    private(set) var stripFrames: [Int: NSImage] = [:]
    @ObservationIgnored private var stripWanted: [Int] = []
    @ObservationIgnored private var stripDone = Set<Int>()
    @ObservationIgnored private var stripTask: Task<Void, Never>?

    func requestStrip(_ frames: [Int]) {
        stripWanted = frames
        renderStrip()
    }

    private func clearStrip() {
        stripFrames = [:]
        stripDone = []
        stripWanted = []
    }

    private func renderStrip() {
        guard stripTask == nil else { return }
        stripTask = Task {
            while let film, let i = stripWanted.first(where: { !stripDone.contains($0) && $0 < film.plan.frames }) {
                stripDone.insert(i)
                let img = await Task.detached(priority: .utility) { () -> CGImage? in
                    guard let pb = try? film.source.frame(i) else { return nil }
                    return try? film.renderer.thumbnail(source: pb, frame: i, width: 160)
                }.value
                if let img, film === self.film, stripWanted.contains(i) {
                    stripFrames[i] = NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height))
                }
            }
            stripTask = nil
        }
    }

    /// Autosave shortly after the last change; no save dialogs.
    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(400))
            if Task.isCancelled { return }
            saveNow()
        }
    }

    func saveNow() {
        saveInfo()
        guard let film else { return }
        defer { refreshLibrary() }
        do {
            let before = (try? FileManager.default.attributesOfItem(atPath: film.files.recipe.path))?[.modificationDate] as? Date
            try recipe.save(film.files.recipe)
            let after = (try? FileManager.default.attributesOfItem(atPath: film.files.recipe.path))?[.modificationDate] as? Date
            if before != after, let scan = currentScan, let it = library.item(scan: scan) { library.invalidateThumbnail(it.files) }
        } catch {
            self.error = "can't save \(film.files.recipe.lastPathComponent): \(error.localizedDescription)"
        }
    }

    // MARK: export

    var isExporting: Bool { exportTask != nil }

    func export(to url: URL) {
        guard let name = outputFilm, let planURL = outputPlanURL, exportTask == nil else { return }
        saveNow()
        exportProgress = 0
        exportMessage = "Exporting \(url.lastPathComponent)…"
        let preset = exportPreset, rate = exportRate, o = organiser()
        let recipe = o.films[name]?.recipe ?? Recipe(), title = o.title(of: name)
        exportTask = Task.detached(priority: .utility) {
            do {
                // own renderers with the settings as they are now: edits during export don't leak into them
                await self.library.finishReplans()
                let (segs, size, fps) = try await Exporter.segments(of: name, organiser: o)
                let r = try await Exporter.export(segments: segs, size: size, to: url, preset: preset, fps: fps, outputFPS: rate,
                                                  info: FilmInfo(recipe: recipe, name: title.isEmpty ? name : title)) { done, total in
                    Task { @MainActor in self.exportProgress = Double(done) / Double(total) }
                }
                try? ExportRecord(result: r, preset: preset, fps: fps, outputFPS: rate, hash: o.exportHash(name)).save(forPlan: planURL)
                await MainActor.run {
                    if let it = self.library.item(named: name) { self.library.refresh(it.files) }
                    self.refreshLibrary()
                    self.exportMessage = String(format: "Exported %@ (%d frames, checked) in %.0f s", url.lastPathComponent, r.frames, r.seconds)
                }
            } catch is CancellationError {
                await MainActor.run { self.exportMessage = "Export cancelled" }
            } catch {
                await MainActor.run {
                    self.exportMessage = nil
                    self.error = "The export failed: \(error.localizedDescription)"
                }
            }
            await MainActor.run {
                self.exportProgress = nil
                self.exportTask = nil
            }
        }
    }

    func cancelExport() { exportTask?.cancel() }

    func defaultExportURL() -> URL? {
        guard let name = outputFilm, let planURL = outputPlanURL else { return nil }
        let fps = name == openName ? self.fps : organiser().fps(of: name)
        let title = organiser().title(of: name)
        return FilmFiles(plan: planURL).output(fps: exportRate ?? fps, ext: exportPreset.fileExtension, title: title)
    }

    private var outputPlanURL: URL? {
        guard let name = outputFilm else { return nil }
        return name == openName ? film?.files.plan : library.item(named: name)?.files.plan
    }

    /// Export settings (also for the library's batch export), remembered between launches.
    var exportPreset: ExportPreset = ExportPreset(rawValue: UserDefaults.standard.string(forKey: "exportPreset") ?? "") ?? .highQuality {
        didSet { UserDefaults.standard.set(exportPreset.rawValue, forKey: "exportPreset") }
    }

    /// Standard frame rate reached by repeating frames (nil: one frame per film frame, at the film's speed).
    var exportRate: Double? = { let v = UserDefaults.standard.double(forKey: "exportRate"); return v > 0 ? v : nil }() {
        didSet { UserDefaults.standard.set(exportRate ?? 0, forKey: "exportRate") }
    }
}
