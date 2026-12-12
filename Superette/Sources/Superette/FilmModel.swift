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
    /// While a scan is being analysed: progress 0...1 and what is happening.
    private(set) var preparing: (fraction: Double, what: String)?
    @ObservationIgnored private var prepareTask: Task<Void, Never>?

    var frame = 0 {
        didSet { if !isPlaying, frame != oldValue { requestFrame() } }
    }
    var mode: ViewMode = .restored {
        didSet { redraw() }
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

    var plan: FilmPlan? { film?.plan }
    var frames: Int { plan?.frames ?? 0 }
    var fps: Double { recipe.fps ?? plan?.fps ?? 18 }
    var scene: Int { plan?.scene(of: frame) ?? 0 }
    var title: String { film?.files.name ?? "Superette" }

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
        stop()
        loading = true
        error = nil
        Task {
            do {
                let f = try await Film(plan: url)
                film = f
                recipe = f.recipe
                shown = nil
                thumbnails = [:]
                frame = min(frame, f.plan.frames - 1)
                requestFrame()
                refreshThumbnails(Array(f.plan.scenes.indices), delay: .zero)
                NSDocumentController.shared.noteNewRecentDocumentURL(url)
            } catch {
                log.error("open failed: \(error.localizedDescription, privacy: .public)")
                self.error = error.localizedDescription
            }
            loading = false
        }
    }

    private func prepare(scan: URL) {
        guard prepareTask == nil else { return }
        stop()
        saveNow()
        error = nil
        preparing = (0, "Opening the scan")
        let files = ScanFiles(scan: scan, folder: ScanFiles.defaultFolder(for: scan))
        prepareTask = Task {
            let work = Task.detached(priority: .userInitiated) {
                try await files.prepare { f, what in
                    Task { @MainActor in
                        if self.preparing != nil { self.preparing = (f, what) }
                    }
                }
            }
            do {
                _ = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                preparing = nil
                prepareTask = nil
                NSDocumentController.shared.noteNewRecentDocumentURL(scan)
                open(files.plan)
            } catch {
                preparing = nil
                prepareTask = nil
                log.error("analysis failed: \(error.localizedDescription, privacy: .public)")
                if !(error is CancellationError) { self.error = error.localizedDescription }
            }
        }
    }

    func cancelPrepare() { prepareTask?.cancel() }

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

    func nextFlagged() {
        guard let plan else { return }
        let n = plan.scenes.count
        for d in 1 ... n {
            let k = (scene + d) % n
            if !plan.scenes[k].flags.isEmpty { return goToScene(k) }
        }
    }

    // MARK: playback

    func togglePlay() { isPlaying ? stop() : play() }

    func play() {
        guard let film, let plan, !isPlaying else { return }
        let range = loopScene ? plan.range(ofScene: scene) : 0 ..< plan.frames
        var first = frame
        if !range.contains(first) || first == range.upperBound - 1 { first = range.lowerBound }
        isPlaying = true
        let fps = self.fps, loop = loopScene, kept = recipe.keptFrames(of: plan)
        playTask = Task.detached(priority: .userInitiated) {
            var from = first
            repeat {
                guard let reader = try? film.source.reader(from: from, to: range.upperBound - 1) else { break }
                let clock = ContinuousClock(), t0 = clock.now
                var shownCount = 0
                while let (i, pb) = reader.next() {
                    if Task.isCancelled { return }
                    if !kept[i], !(range.count < plan.frames && !kept[range.lowerBound]) { continue }  // left out
                    try? await Task.sleep(until: t0 + .seconds(Double(shownCount) / fps), clock: clock)
                    shownCount += 1
                    if Task.isCancelled { return }
                    await MainActor.run {
                        self.shown = (i, pb)
                        self.frame = i
                        self.redraw()
                    }
                }
                from = range.lowerBound
            } while loop && !Task.isCancelled
            await MainActor.run { self.isPlaying = false }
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
        guard let plan else { return Overrides() }
        return recipe.sceneOverrides(k ?? scene, of: plan)
    }

    var look: Overrides { recipe.look ?? Overrides() }

    /// Scene `k` is left out of the film entirely (blank film).
    func isRemoved(_ k: Int) -> Bool {
        guard let plan else { return false }
        let r = plan.range(ofScene: k)
        return recipe.removedRuns(of: plan).contains { $0.lowerBound <= r.lowerBound && $0.upperBound >= r.upperBound - 1 }
    }

    /// Scene `k` is blank film that was detected automatically (it can be kept).
    func isBlank(_ k: Int) -> Bool {
        guard let plan else { return false }
        let r = plan.range(ofScene: k)
        return (plan.blankRuns ?? []).contains { $0.count == 2 && $0[0] <= r.lowerBound && $0[1] >= r.upperBound - 1 }
    }

    func setLeftOut(_ out: Bool, scene k: Int) {
        guard let plan else { return }
        recipe.setKeepBlank(!out, containing: plan.scenes[k].start, of: plan)
        changed(scenes: [])
    }

    func isAdjusted(_ k: Int) -> Bool {
        guard let plan else { return false }
        return !recipe.sceneOverrides(k, of: plan).normalized().isEmpty
    }

    func setScene(_ o: Overrides, scene k: Int? = nil) {
        guard let plan else { return }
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
        recipe.fps = fps == plan?.fps ? nil : fps
        changed(scenes: [])
        if wasPlaying { play() }
    }

    private func changed(scenes: [Int]?) {
        do {
            try film?.update(recipe, scenes: scenes)
        } catch {
            self.error = error.localizedDescription
        }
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
                let r = film.plan.range(ofScene: k)
                let i = (r.lowerBound + r.upperBound - 1) / 2
                let img = await Task.detached(priority: .utility) { () -> CGImage? in
                    guard let pb = try? film.source.frame(i) else { return nil }
                    return try? film.renderer.thumbnail(source: pb, frame: i)
                }.value
                if let img { thumbnails[k] = NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height)) }
            }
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
        guard let film else { return }
        do {
            try recipe.save(film.files.recipe)
        } catch {
            self.error = "can't save \(film.files.recipe.lastPathComponent): \(error.localizedDescription)"
        }
    }

    // MARK: export

    var isExporting: Bool { exportTask != nil }

    func export(to url: URL) {
        guard let film, exportTask == nil else { return }
        saveNow()
        exportProgress = 0
        exportMessage = "Exporting \(url.lastPathComponent)…"
        let fps = self.fps, recipe = self.recipe
        exportTask = Task.detached(priority: .utility) {
            do {
                // own renderer with the settings as they are now: edits during export don't leak into it
                let renderer = try Renderer(plan: film.plan)
                for k in film.plan.scenes.indices { try renderer.setColor(scene: k, overrides: recipe.effective(k, of: film.plan)) }
                let r = try await Exporter.export(renderer: renderer, source: film.source, to: url, fps: fps,
                                                  kept: recipe.keptFrames(of: film.plan)) { done, total in
                    Task { @MainActor in self.exportProgress = Double(done) / Double(total) }
                }
                await MainActor.run {
                    self.exportMessage = String(format: "Exported %@ (%d frames, checked) in %.0f s", url.lastPathComponent, r.frames, r.seconds)
                }
            } catch is CancellationError {
                await MainActor.run { self.exportMessage = "Export cancelled" }
            } catch {
                await MainActor.run { self.exportMessage = "Export failed: \(error.localizedDescription)" }
            }
            await MainActor.run {
                self.exportProgress = nil
                self.exportTask = nil
            }
        }
    }

    func cancelExport() { exportTask?.cancel() }

    func defaultExportURL() -> URL? {
        film?.files.output(fps: fps)
    }
}
