import AppKit
import ImageIO
import Observation
import SuperetteEngine
import UniformTypeIdentifiers
import UserNotifications

/// The archive: every scan in a folder (and its subfolders). Each film's files
/// (analysis, plan, recipe, export) live in the `processed` folder the former Python
/// tool uses. New films are analysed in the background, one at a time; films
/// not yet exported can be exported in one go.
@MainActor @Observable
final class Library {
    enum Status: Equatable {
        case waiting  // not analysed yet
        case analysing(Double)
        case ready  // analysed, not exported
        case exported
        case changed  // edited since it was exported
        case empty  // every scene was moved to other films
        case failed(String)
    }

    struct Item: Identifiable {
        let files: ScanFiles
        /// Waiting, analysing, failed, or ready (whether it is exported comes from `status(_:)`).
        var progress: Status = .waiting
        var outline: FilmOutline?
        var record: ExportRecord?
        /// Exported by the former Python tool (no record): whether the recipe is newer than that file.
        var olderExportChanged: Bool?
        var id: String { files.scan.path }
        var name: String { files.name }
    }

    /// Which film every scene goes to, and in what order (from the films' recipes).
    private(set) var organiser = Organiser([])

    private func reorganise() {
        organiser = Organiser(items.compactMap(\.outline))
        organiserVersion += 1
    }

    /// Observed: views that read the organisation through a cache learn from it that it changed.
    private(set) var organiserVersion = 0

    /// The film's state, its scenes counted as they are organised.
    func status(_ it: Item) -> Status {
        guard it.progress == .ready else { return it.progress }
        if organiser.sequence(of: it.name).isEmpty { return .empty }
        if let rec = it.record {
            let same = rec.recipeHash == organiser.exportHash(it.name) || rec.recipeHash == organiser.exportHash(it.name, legacy: true)
            return same ? .exported : .changed
        }
        if let c = it.olderExportChanged { return c ? .changed : .exported }
        return .ready
    }

    func scenes(_ it: Item) -> [SceneID] { organiser.sequence(of: it.name) }

    /// Scenes to review in the film (as organised).
    func flagged(_ it: Item) -> Int {
        scenes(it).filter { s in organiser.films[s.film].map { f in f.index(of: s.start).map(f.flagged.contains) ?? false } ?? false }.count
    }

    func item(named name: String) -> Item? { items.first { $0.name == name } }

    /// The film is analysed and not marked reviewed yet.
    func toReview(_ it: Item) -> Bool {
        guard let f = organiser.films[it.name] else { return false }
        return f.recipe.reviewed != true && status(it) != .empty
    }

    /// The film's last export: its record's file, else one the former Python tool wrote.
    func lastExport(_ it: Item) -> URL? {
        if let rec = it.record, FileManager.default.fileExists(atPath: rec.file) { return URL(fileURLWithPath: rec.file) }
        return it.files.latestOutput()?.0
    }

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", review = "To review", notExported = "Not exported"
        var id: String { rawValue }
    }

    private(set) var root: URL?
    private(set) var items: [Item] = []
    var filter: Filter = .all
    /// Background analysis is paused.
    var paused = false {
        didSet { if !paused { startQueue() } }
    }

    private(set) var batchProgress: (film: Int, of: Int, fraction: Double)?
    private(set) var batchMessage: String?

    /// Films being analysed: progress 0...1 and what is happening (also films opened from outside the folder).
    private(set) var analysing: [String: (fraction: Double, what: String)] = [:]
    @ObservationIgnored private var replans: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var inFlight: [String: Task<FilmPlan, Error>] = [:]
    /// Analyses the user cancelled: the background queue leaves them until the next rescan.
    @ObservationIgnored private var skipped = Set<String>()
    @ObservationIgnored private var queueTask: Task<Void, Never>?
    @ObservationIgnored private var batchTask: Task<Void, Never>?

    static let rootKey = "libraryFolder"

    init() {
        if let p = UserDefaults.standard.string(forKey: Self.rootKey), FileManager.default.fileExists(atPath: p) {
            setRoot(URL(fileURLWithPath: p))
        }
    }

    var shown: [Item] {
        switch filter {
        case .all: items
        case .review: items.filter(toReview)
        case .notExported: items.filter { status($0) != .exported && status($0) != .empty }
        }
    }

    var reviewCount: Int { items.filter(toReview).count }

    func item(scan: URL) -> Item? { items.first { $0.files.scan.standardizedFileURL == scan.standardizedFileURL } }

    // MARK: folder

    func setRoot(_ url: URL) {
        root = url
        UserDefaults.standard.set(url.path, forKey: Self.rootKey)
        rescan()
        watch(url)
    }

    // MARK: watching the folder

    @ObservationIgnored private var watcher: FSEventStreamRef?
    @ObservationIgnored private var recheck: DispatchWorkItem?

    /// Scans added to or removed from the folder (Finder, another app) show up by themselves.
    private func watch(_ url: URL) {
        if let w = watcher {
            FSEventStreamStop(w)
            FSEventStreamInvalidate(w)
            FSEventStreamRelease(w)
            watcher = nil
        }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let library = Unmanaged<Library>.fromOpaque(info).takeUnretainedValue()
            MainActor.assumeIsolated { library.lookForChanges() }  // the stream runs on the main queue
        }
        guard let stream = FSEventStreamCreate(nil, callback, &ctx, [url.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                               1.0, FSEventStreamCreateFlags(kFSEventStreamCreateFlagNoDefer)) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        watcher = stream
    }

    /// Looks again when the scans in the folder are not the ones listed (cheap: only names
    /// and dates are read); a file still being copied is looked at again a little later.
    func lookForChanges() {
        guard root != nil else { return }
        let (ready, busy) = findScans()
        scheduleRecheck(busy)
        let scans = items.filter { !$0.files.isCollection }
        let listed = Set(scans.map { $0.files.scan.standardizedFileURL.path })
        // the same film twice is listed once: compare by film name as well as by file
        let foundNames = Set(ready.map { ScanFiles(scan: $0, folder: ScanFiles.defaultFolder(for: $0)).name })
        if foundNames != Set(scans.map(\.name)) || !listed.isSubset(of: Set(ready.map { $0.standardizedFileURL.path })) { rescan() }
    }

    /// While a scan is being copied: look again in a few seconds.
    private func scheduleRecheck(_ busy: Bool) {
        recheck?.cancel()
        recheck = nil
        guard busy else { return }
        let w = DispatchWorkItem { [weak self] in self?.lookForChanges() }
        recheck = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: w)
    }

    /// The scans in the folder, without files still being written (a copy in progress):
    /// those have changed in the last few seconds, or carry the Finder's "being copied" date.
    private func findScans() -> (ready: [URL], busy: Bool) {
        guard let root else { return ([], false) }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .creationDateKey, .fileSizeKey]
        var scans: [URL] = [], busy = false
        let now = Date(), copying = Date(timeIntervalSince1970: 631_152_000)  // before 1990: the Finder's mark
        if let e = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            for case let url as URL in e where FilmModel.videoExtensions.contains(url.pathExtension.lowercased()) {
                // films the app writes itself are not scans
                if url.lastPathComponent.contains(".partial.") { continue }
                let v = try? url.resourceValues(forKeys: Set(keys))
                if (v?.fileSize ?? 0) == 0 || (v?.creationDate).map({ $0 < copying }) == true
                    || (v?.contentModificationDate).map({ now.timeIntervalSince($0) < 5 }) == true {
                    busy = true
                    continue
                }
                scans.append(url)
            }
        }
        return (scans, busy)
    }

    /// Finds the scans and works out each film's state from its files.
    func rescan() {
        guard let root else { return }
        skipped = []
        let fm = FileManager.default
        let (scans, busy) = findScans()
        scheduleRecheck(busy)  // look again once the copy is done
        var seen = Set<String>()
        var new: [Item] = []
        for scan in scans.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let files = ScanFiles(scan: scan, folder: ScanFiles.defaultFolder(for: scan))
            // the same film twice (e.g. the scan and an 18 fps conversion): keep the first
            guard seen.insert(files.name).inserted else { continue }
            if let old = items.first(where: { $0.id == scan.path }), case .analysing = old.progress {
                new.append(old)
                continue
            }
            new.append(Self.state(of: files))
        }
        // films made of other scans' scenes: `<name>.film.json` in the scans' folders
        for folder in Set(new.map(\.files.folder)) {
            let list = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for url in list where url.lastPathComponent.hasSuffix(".film.json") {
                let files = ScanFiles(collection: String(url.lastPathComponent.dropLast(".film.json".count)), folder: folder)
                guard seen.insert(files.name).inserted else { continue }
                new.append(Self.state(of: files))
            }
        }
        items = new.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        reorganise()
        // plans made with another framing: an older default, or a change that wasn't finished (the app quit)
        for it in items where it.outline?.framingChanged == true { replan(it.files) }
        startQueue()
        startThumbnails()
    }

    nonisolated static func state(of files: ScanFiles) -> Item {
        var it = Item(files: files)
        if files.isCollection {
            it.outline = FilmOutline(collection: files.name, folder: files.folder, recipe: (try? Recipe.load(files.recipe)) ?? Recipe())
            it.progress = .ready
            if let rec = ExportRecord.load(forPlan: files.plan), FileManager.default.fileExists(atPath: rec.file) { it.record = rec }
            return it
        }
        // a plan made with older scene rules waits to be made again (quick: the analysis is kept)
        guard files.isAnalysed, let plan = try? FilmPlan.load(files.plan), plan.rules == PlanBuilder.rules else { return it }
        let recipe = (try? Recipe.load(files.recipe)) ?? Recipe()
        it.outline = FilmOutline(name: files.name, plan: files.plan, plan: plan, recipe: recipe)
        it.progress = .ready
        let fm = FileManager.default
        if let rec = ExportRecord.load(forPlan: files.plan), fm.fileExists(atPath: rec.file) {
            it.record = rec
        } else if let (_, o) = files.latestOutput() {  // exported by the former Python tool: compare dates
            let r = (try? fm.attributesOfItem(atPath: files.recipe.path))?[.modificationDate] as? Date
            it.olderExportChanged = r.map { $0 > o } == true || recipe.framingMode != .normal  // it knew no other framing
        }
        return it
    }

    /// A new film made of scenes (its file is written already).
    func add(collection files: ScanFiles) {
        guard item(named: files.name) == nil else { return refresh(files) }
        items.append(Self.state(of: files))
        items.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        reorganise()
    }

    /// Takes a film made of scenes out of the list (its file is gone).
    func remove(collection name: String) {
        items.removeAll { $0.name == name && $0.files.isCollection }
        reorganise()
    }

    /// A name no film in the library or in `folder` has yet (also usable as a file name).
    func freeName(_ wanted: String, in folder: URL) -> String {
        let base = FilmFiles.fileName(wanted.trimmingCharacters(in: .whitespacesAndNewlines))
        let fm = FileManager.default
        func taken(_ n: String) -> Bool {
            item(named: n) != nil || ["film.json", "recipe.json", "plan.json"].contains { fm.fileExists(atPath: folder.appendingPathComponent("\(n).\($0)").path) }
        }
        if !taken(base) { return base }
        var i = 2
        while taken("\(base) \(i)") { i += 1 }
        return "\(base) \(i)"
    }

    func refresh(_ files: ScanFiles) {
        guard let i = items.firstIndex(where: { $0.id == files.scan.path }) else { return }
        if case .analysing = items[i].progress, inFlight[files.name] != nil { return }
        items[i] = Self.state(of: files)
        reorganise()
        dropSceneThumbs(files.name)
        startThumbnails()
    }

    // MARK: thumbnails

    /// One picture per film (the middle of its longest scene, with its colour), cached on disk.
    private(set) var thumbnails: [String: NSImage] = [:]
    @ObservationIgnored private var thumbTask: Task<Void, Never>?
    @ObservationIgnored private var thumbsDone = Set<String>()

    nonisolated static let thumbFolder: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("io.github.valentinvdb.superette/films", isDirectory: true)
    }()

    private func startThumbnails() {
        guard thumbTask == nil else { return }
        thumbTask = Task {
            while let it = items.first(where: { $0.outline != nil && !$0.files.isCollection && !thumbsDone.contains($0.name) }) {
                thumbsDone.insert(it.name)
                let files = it.files
                if let img = await Task.detached(priority: .utility, operation: { await Self.thumbnail(files) }).value {
                    thumbnails[it.name] = img
                }
            }
            thumbTask = nil
        }
    }

    /// The film changed (colour or plan): its picture is made again.
    func invalidateThumbnail(_ files: ScanFiles) {
        try? FileManager.default.removeItem(at: Self.thumbFolder.appendingPathComponent("\(files.name).jpg"))
        thumbsDone.remove(files.name)
        startThumbnails()
    }

    // MARK: scene pictures

    /// One picture per scene of films that are not open (the open one has its own, live).
    private(set) var sceneThumbs: [SceneID: NSImage] = [:]
    @ObservationIgnored private var sceneThumbsDone = Set<String>()
    @ObservationIgnored private var sceneThumbQueue: [String] = []
    @ObservationIgnored private var sceneThumbTask: Task<Void, Never>?

    /// Makes the scene pictures of these films' scans, in the background.
    func requestSceneThumbs(_ films: [String]) {
        for f in films where !sceneThumbsDone.contains(f) && !sceneThumbQueue.contains(f) && item(named: f)?.outline != nil
            && item(named: f)?.files.isCollection == false {
            sceneThumbQueue.append(f)
        }
        guard sceneThumbTask == nil, !sceneThumbQueue.isEmpty else { return }
        sceneThumbTask = Task {
            while !sceneThumbQueue.isEmpty {
                let name = sceneThumbQueue.removeFirst()
                guard let files = item(named: name)?.files else { continue }
                sceneThumbsDone.insert(name)
                let pics = await Task.detached(priority: .utility) { await Self.sceneThumbnails(files) }.value
                for (start, img) in pics { sceneThumbs[SceneID(film: name, start: start)] = img }
            }
            sceneThumbTask = nil
        }
    }

    private func dropSceneThumbs(_ name: String) {
        guard sceneThumbsDone.remove(name) != nil else { return }
        sceneThumbs = sceneThumbs.filter { $0.key.film != name }
        requestSceneThumbs([name])
    }

    nonisolated static func sceneThumbnails(_ files: ScanFiles) async -> [(Int, NSImage)] {
        let fm = FileManager.default
        func date(_ u: URL) -> Date? { (try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date }
        guard let plan = try? FilmPlan.load(files.plan), let recipe = try? Recipe.load(files.recipe) else { return [] }
        let folder = thumbFolder.appendingPathComponent(files.name, isDirectory: true)
        let newest = [date(files.plan), date(files.recipe)].compactMap { $0 }.max() ?? .distantPast
        var out: [(Int, NSImage)] = []
        var renderer: Renderer?, source: FrameSource?
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for k in plan.scenes.indices {
            let r = plan.range(ofScene: k), i = (r.lowerBound + r.upperBound - 1) / 2
            let url = folder.appendingPathComponent("\(r.lowerBound).jpg")
            if let t = date(url), t > newest, let img = NSImage(contentsOf: url) {
                out.append((r.lowerBound, img))
                continue
            }
            if renderer == nil {
                renderer = try? Renderer(plan: plan)
                source = try? await FrameSource(url: plan.sourceURL)
            }
            guard let renderer, let source, (try? renderer.setColor(scene: k, overrides: recipe.effective(k, of: plan))) != nil,
                  let pb = try? source.frame(i), let cg = try? renderer.thumbnail(source: pb, frame: i, width: 160) else { continue }
            if let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
                CGImageDestinationFinalize(dest)
            }
            out.append((r.lowerBound, NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))))
        }
        return out
    }

    nonisolated static func thumbnail(_ files: ScanFiles) async -> NSImage? {
        let url = thumbFolder.appendingPathComponent("\(files.name).jpg")
        let fm = FileManager.default
        func date(_ u: URL) -> Date? { (try? fm.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date }
        if let t = date(url), let p = date(files.plan), t > p, date(files.recipe).map({ t > $0 }) ?? true, let img = NSImage(contentsOf: url) {
            return img
        }
        guard let plan = try? FilmPlan.load(files.plan), let recipe = try? Recipe.load(files.recipe),
              let source = try? await FrameSource(url: plan.sourceURL), let renderer = try? Renderer(plan: plan) else { return nil }
        let kept = recipe.keptFrames(of: plan)
        let k = plan.scenes.indices.filter { kept[plan.range(ofScene: $0).lowerBound] }
            .max { plan.range(ofScene: $0).count < plan.range(ofScene: $1).count } ?? 0
        let r = plan.range(ofScene: k), i = (r.lowerBound + r.upperBound) / 2
        guard (try? renderer.setColor(scene: k, overrides: recipe.effective(k, of: plan))) != nil,
              let pb = try? source.frame(i), let cg = try? renderer.thumbnail(source: pb, frame: i, width: 160) else { return nil }
        try? fm.createDirectory(at: thumbFolder, withIntermediateDirectories: true)
        if let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            CGImageDestinationFinalize(dest)
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    // MARK: analysis

    /// The film's analysis and plan, made at most once at a time per film (the
    /// background queue and opening a film share the work).
    func prepare(_ files: ScanFiles) -> Task<FilmPlan, Error> {
        if let t = inFlight[files.name] { return t }
        let name = files.name
        let t = Task.detached(priority: .userInitiated) {
            try await files.prepare { f, what in
                Task { @MainActor in self.update(name, f, what) }
            }
        }
        inFlight[name] = t
        update(name, 0, "Opening the scan")
        Task {
            let result = await t.result
            inFlight[name] = nil
            analysing[name] = nil
            switch result {
            case .success: refresh(files)
            case .failure(let e) where e is CancellationError: setStatus(files, .waiting)
            case .failure(let e): setStatus(files, .failed(e.localizedDescription))
            }
        }
        return t
    }

    /// Makes the film's plan again from its kept analysis, after its recipe changed what the plan depends on
    /// while it wasn't open (quick; the film stays usable meanwhile). One at a time per film, the last recipe wins.
    @discardableResult
    func replan(_ files: ScanFiles) -> Task<Void, Never> {
        let before = replans[files.name]
        let t = Task {
            await before?.value
            let r = await Task.detached(priority: .userInitiated) { () -> Error? in
                do { try await files.prepare() } catch { return error }
                return nil
            }.value
            if let r { setStatus(files, .failed(r.localizedDescription)) } else { refresh(files) }
        }
        replans[files.name] = t
        return t
    }

    /// Waits for the plans being made again (before an export reads them).
    func finishReplans() async { for t in replans.values { await t.value } }

    private func update(_ name: String, _ f: Double, _ what: String) {
        guard inFlight[name] != nil else { return }  // a late callback after the end
        analysing[name] = (f, what)
        if let i = items.firstIndex(where: { $0.name == name }) { items[i].progress = .analysing(f) }
    }

    private func setStatus(_ files: ScanFiles, _ s: Status) {
        guard let i = items.firstIndex(where: { $0.id == files.scan.path }) else { return }
        items[i].progress = s
    }

    /// Analyses the films that need it, one after another (each uses all cores).
    private func startQueue() {
        guard queueTask == nil, !paused else { return }
        queueTask = Task {
            while !paused, let next = items.first(where: { $0.progress == .waiting && !skipped.contains($0.name) }) {
                _ = await prepare(next.files).result
            }
            queueTask = nil
        }
    }

    func cancelAnalysis(_ files: ScanFiles) {
        skipped.insert(files.name)
        inFlight[files.name]?.cancel()
    }

    // MARK: batch export

    var isExporting: Bool { batchTask != nil }

    /// Films that are ready but not (or no longer) exported.
    var toExport: [Item] { items.filter { status($0) == .ready || status($0) == .changed } }

    /// Exports every film not yet exported (or changed since), next to its plan, one after another.
    func exportAll(preset: ExportPreset = .highQuality, rate: Double? = nil) {
        guard batchTask == nil else { return }
        let films = toExport.map(\.files)
        let organiser = self.organiser
        guard !films.isEmpty else { return }
        batchMessage = nil
        // ask once, so the end of a long batch can be announced
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        batchTask = Task {
            var done = 0, failed: [String] = []
            for (n, files) in films.enumerated() {
                if Task.isCancelled { break }
                batchProgress = (n + 1, films.count, 0)
                await finishReplans()
                let work = Task.detached(priority: .utility) { () throws -> Void in
                    let recipe = organiser.films[files.name]?.recipe ?? Recipe()
                    let title = organiser.title(of: files.name)
                    let (segs, size, fps) = try await Exporter.segments(of: files.name, organiser: organiser)
                    let out = files.output(fps: rate ?? fps, ext: preset.fileExtension, title: title)
                    let r = try await Exporter.export(segments: segs, size: size, to: out, preset: preset, fps: fps, outputFPS: rate,
                                                      info: FilmInfo(recipe: recipe, name: title.isEmpty ? files.name : title)) { d, total in
                        Task { @MainActor in self.batchProgress = (n + 1, films.count, Double(d) / Double(total)) }
                    }
                    try ExportRecord(result: r, preset: preset, fps: fps, outputFPS: rate, hash: organiser.exportHash(files.name))
                        .save(forPlan: files.plan)
                }
                do {
                    try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                    done += 1
                } catch is CancellationError {
                    break
                } catch {
                    failed.append("\(files.name): \(error.localizedDescription)")
                }
                refresh(files)
            }
            batchProgress = nil
            batchTask = nil
            var msg = "Exported \(done) of \(films.count) films"
            if !failed.isEmpty { msg += "; failed: " + failed.joined(separator: "; ") }
            if Task.isCancelled { msg += " (stopped)" }
            batchMessage = msg
            let note = UNMutableNotificationContent()
            note.title = failed.isEmpty ? "Export finished" : "Export finished with problems"
            note.body = msg
            note.sound = .default
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "batch-export", content: note, trigger: nil))
        }
    }

    func cancelExport() { batchTask?.cancel() }
}
