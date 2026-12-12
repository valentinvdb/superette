import AppKit
import ImageIO
import Observation
import SuperetteEngine
import UniformTypeIdentifiers
import UserNotifications

/// The archive: every scan in a folder (and its subfolders). Each film's files
/// (analysis, plan, recipe, export) live in the `processed` folder the Python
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
        case failed(String)
    }

    struct Item: Identifiable {
        let files: ScanFiles
        var status: Status = .waiting
        var scenes = 0
        var flagged = 0
        var id: String { files.scan.path }
        var name: String { files.name }
    }

    enum Filter: String, CaseIterable, Identifiable {
        case all = "All", review = "Review", notExported = "Not exported"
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
        case .review: items.filter { $0.flagged > 0 }
        case .notExported: items.filter { $0.status != .exported }
        }
    }

    var reviewCount: Int { items.filter { $0.flagged > 0 }.count }

    func item(scan: URL) -> Item? { items.first { $0.files.scan.standardizedFileURL == scan.standardizedFileURL } }

    // MARK: folder

    func setRoot(_ url: URL) {
        root = url
        UserDefaults.standard.set(url.path, forKey: Self.rootKey)
        rescan()
    }

    /// Finds the scans and works out each film's state from its files.
    func rescan() {
        guard let root else { return }
        skipped = []
        let fm = FileManager.default
        var scans: [URL] = []
        if let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            for case let url as URL in e where FilmModel.videoExtensions.contains(url.pathExtension.lowercased()) {
                // films the app writes itself are not scans
                if url.lastPathComponent.contains(".partial.") { continue }
                scans.append(url)
            }
        }
        var seen = Set<String>()
        var new: [Item] = []
        for scan in scans.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let files = ScanFiles(scan: scan, folder: ScanFiles.defaultFolder(for: scan))
            // the same film twice (e.g. the scan and an 18 fps conversion): keep the first
            guard seen.insert(files.name).inserted else { continue }
            if let old = items.first(where: { $0.id == scan.path }), case .analysing = old.status {
                new.append(old)
                continue
            }
            new.append(Self.state(of: files))
        }
        items = new.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        startQueue()
        startThumbnails()
    }

    nonisolated static func state(of files: ScanFiles) -> Item {
        var it = Item(files: files)
        guard files.isAnalysed, let plan = try? FilmPlan.load(files.plan) else { return it }
        let recipe = (try? Recipe.load(files.recipe)) ?? Recipe()
        it.scenes = plan.scenes.count
        it.flagged = plan.scenes.filter { !$0.flags.isEmpty }.count
        it.status = .ready
        let fm = FileManager.default
        if let rec = ExportRecord.load(forPlan: files.plan), fm.fileExists(atPath: rec.file) {
            it.status = rec.recipeHash == recipe.contentHash ? .exported : .changed
        } else if let (_, o) = files.latestOutput() {  // exported by the Python tool: compare dates
            let r = (try? fm.attributesOfItem(atPath: files.recipe.path))?[.modificationDate] as? Date
            it.status = r.map { $0 > o } == true ? .changed : .exported
        }
        return it
    }

    func refresh(_ files: ScanFiles) {
        guard let i = items.firstIndex(where: { $0.id == files.scan.path }) else { return }
        if case .analysing = items[i].status, inFlight[files.name] != nil { return }
        items[i] = Self.state(of: files)
        startThumbnails()
    }

    // MARK: thumbnails

    /// One picture per film (the middle of its longest scene, with its colour), cached on disk.
    private(set) var thumbnails: [String: NSImage] = [:]
    @ObservationIgnored private var thumbTask: Task<Void, Never>?
    @ObservationIgnored private var thumbsDone = Set<String>()

    static let thumbFolder: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("io.github.valentinvdb.superette/films", isDirectory: true)
    }()

    private func startThumbnails() {
        guard thumbTask == nil else { return }
        thumbTask = Task {
            while let it = items.first(where: { $0.scenes > 0 && !thumbsDone.contains($0.name) }) {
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

    private func update(_ name: String, _ f: Double, _ what: String) {
        guard inFlight[name] != nil else { return }  // a late callback after the end
        analysing[name] = (f, what)
        if let i = items.firstIndex(where: { $0.name == name }) { items[i].status = .analysing(f) }
    }

    private func setStatus(_ files: ScanFiles, _ s: Status) {
        guard let i = items.firstIndex(where: { $0.id == files.scan.path }) else { return }
        items[i].status = s
    }

    /// Analyses the films that need it, one after another (each uses all cores).
    private func startQueue() {
        guard queueTask == nil, !paused else { return }
        queueTask = Task {
            while !paused, let next = items.first(where: { $0.status == .waiting && !skipped.contains($0.name) }) {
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
    var toExport: [Item] { items.filter { $0.status == .ready || $0.status == .changed } }

    /// Exports every film not yet exported (or changed since), next to its plan, one after another.
    func exportAll(preset: ExportPreset = .highQuality, rate: Double? = nil) {
        guard batchTask == nil else { return }
        let films = toExport.map(\.files)
        guard !films.isEmpty else { return }
        batchMessage = nil
        // ask once, so the end of a long batch can be announced
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        batchTask = Task {
            var done = 0, failed: [String] = []
            for (n, files) in films.enumerated() {
                if Task.isCancelled { break }
                batchProgress = (n + 1, films.count, 0)
                let work = Task.detached(priority: .utility) { () throws -> Void in
                    let plan = try FilmPlan.load(files.plan)
                    let recipe = try Recipe.load(files.recipe)
                    let source = try await FrameSource(url: plan.sourceURL)
                    let renderer = try Renderer(plan: plan)
                    for k in plan.scenes.indices { try renderer.setColor(scene: k, overrides: recipe.effective(k, of: plan)) }
                    let fps = recipe.fps ?? plan.fps
                    let out = files.output(fps: rate ?? fps, ext: preset.fileExtension)
                    let r = try await Exporter.export(renderer: renderer, source: source, to: out, preset: preset,
                                                  fps: fps, outputFPS: rate, kept: recipe.keptFrames(of: plan),
                                                  info: FilmInfo(recipe: recipe, name: files.name)) { d, total in
                        Task { @MainActor in self.batchProgress = (n + 1, films.count, Double(d) / Double(total)) }
                    }
                    try ExportRecord(result: r, preset: preset, fps: fps, outputFPS: rate, recipe: recipe).save(forPlan: files.plan)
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
