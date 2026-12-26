import SuperetteEngine
import SwiftUI
import UniformTypeIdentifiers

extension Color {
    /// The very dark grey around the picture and behind the inspector.
    static let panelGrey = 0.11
    static let panel = Color(white: panelGrey)
}

struct ContentView: View {
    @Bindable var model: FilmModel
    @State private var showInspector = true
    @State private var importing = false

    var body: some View {
        NavigationSplitView {
            FilmsList(model: model)
                .navigationSplitViewColumnWidth(min: 240, ideal: 300)
        } detail: {
            if model.film != nil, model.preparing == nil {
                Group {
                    if model.contactSheet {
                        ContactSheet(model: model)
                    } else {
                        VStack(spacing: 0) {
                            ViewerView(model: model)
                                .frame(minWidth: 400, minHeight: 300)
                            Transport(model: model)
                        }
                    }
                }
                .frame(minWidth: 400, minHeight: 300)
                .inspector(isPresented: $showInspector) {
                    Inspector(model: model)
                        .inspectorColumnWidth(min: 250, ideal: 280)
                }
            } else {
                EmptyState(model: model, importing: $importing)
            }
        }
        .navigationTitle(model.title)
        .toolbar {
            ToolbarItemGroup {
                if let p = model.exportProgress {
                    ProgressView(value: p).frame(width: 120)
                    Button("Cancel", systemImage: "xmark.circle") { model.cancelExport() }
                }
                Button("Export…", systemImage: "square.and.arrow.up") { exportPanel(model) }
                    .disabled(model.film == nil || model.isExporting)
                Toggle(isOn: $model.contactSheet) { Label("Contact Sheet", systemImage: "square.grid.2x2") }
                    .disabled(model.film == nil).help("All scenes at a glance (G)")
                Button("Inspector", systemImage: "sidebar.right") { showInspector.toggle() }
                    .disabled(model.film == nil)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.movie, .json]) { result in
            if case .success(let url) = result { model.open(url) }
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            _ = providers.first?.loadObject(ofClass: URL.self) { url, _ in
                if let url { Task { @MainActor in model.open(url) } }
            }
            return true
        }
        .alert("Superette", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
    }
}

@MainActor
func exportPanel(_ model: FilmModel) {
    guard let url = model.defaultExportURL() else { return }
    let panel = NSSavePanel()
    panel.nameFieldStringValue = url.lastPathComponent
    panel.directoryURL = url.deletingLastPathComponent()
    panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie]
    // AppKit pop-ups: SwiftUI's menus don't open in a save panel's accessory
    let options = ExportPanelOptions(model: model) {
        // keep the file name in step with the format and rate
        guard let u = model.defaultExportURL() else { return }
        panel.nameFieldStringValue = u.lastPathComponent
    }
    panel.accessoryView = options.view
    if panel.runModal() == .OK, let dest = panel.url { model.export(to: dest) }
    withExtendedLifetime(options) {}
}

/// Format and frame rate in the export panel.
@MainActor
final class ExportPanelOptions: NSObject {
    let view: NSView
    private let model: FilmModel
    private let changed: () -> Void
    private let format = NSPopUpButton()
    private let rate = NSPopUpButton()
    private static let rates: [Double?] = [nil, 24, 25, 30]

    init(model: FilmModel, changed: @escaping () -> Void) {
        self.model = model
        self.changed = changed
        for p in ExportPreset.allCases { format.addItem(withTitle: p.title) }
        format.selectItem(at: ExportPreset.allCases.firstIndex(of: model.exportPreset) ?? 0)
        for r in Self.rates { rate.addItem(withTitle: r.map { "\(Int($0)) fps (frames repeated)" } ?? "Film speed (one frame per film frame)") }
        rate.selectItem(at: Self.rates.firstIndex(of: model.exportRate) ?? 0)
        let grid = NSGridView(views: [[NSTextField(labelWithString: "Format:"), format],
                                      [NSTextField(labelWithString: "Frame rate:"), rate]])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.translatesAutoresizingMaskIntoConstraints = false
        let box = NSView()
        box.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 20),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: box.trailingAnchor, constant: -20),
            grid.topAnchor.constraint(equalTo: box.topAnchor, constant: 12),
            grid.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -12),
        ])
        box.frame.size = box.fittingSize
        view = box
        super.init()
        for b in [format, rate] {
            b.target = self
            b.action = #selector(picked)
        }
    }

    @objc private func picked() {
        model.exportPreset = ExportPreset.allCases[max(format.indexOfSelectedItem, 0)]
        model.exportRate = Self.rates[max(rate.indexOfSelectedItem, 0)]
        changed()
    }
}

/// Format and frame rate for exports (single film and the library's batch).
struct ExportOptions: View {
    @Bindable var model: FilmModel
    var changed: () -> Void = {}

    var body: some View {
        Form {
            Picker("Format", selection: $model.exportPreset) {
                ForEach(ExportPreset.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("Frame rate", selection: $model.exportRate) {
                Text("Film speed (one frame per film frame)").tag(Double?.none)
                ForEach([24.0, 25, 30], id: \.self) { Text("\(Int($0)) fps (frames repeated)").tag(Double?.some($0)) }
            }
        }
        .padding(12)
        .frame(width: 420)
        .onChange(of: model.exportPreset) { changed() }
        .onChange(of: model.exportRate) { changed() }
    }
}

/// The analysis as a checklist: steps done get a green tick, the one under way its own progress bar.
struct AnalysisSteps: View {
    let fraction: Double
    let what: String

    /// Each step: its title, and the share of the overall progress it covers (as the engine reports it).
    private static let steps: [(title: String, from: Double, to: Double)] = [
        ("Opening the scan", 0, 0),
        ("Finding the sprocket holes and picture borders", 0, 0.28),
        ("Measuring scenes, colour and camera motion", 0.28, 1),
        ("Planning colour and stabilization", 1, 1),
    ]

    /// The step under way: the one the engine names, else the one its progress falls in.
    private var current: Int {
        if let i = Self.steps.firstIndex(where: { $0.title == what }) { return i }
        return Self.steps.lastIndex { fraction >= $0.from } ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Self.steps.indices, id: \.self) { i in
                let step = Self.steps[i]
                HStack(alignment: .top, spacing: 10) {
                    Group {
                        if i < current {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        } else if i == current {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "circle").foregroundStyle(.tertiary)
                        }
                    }
                    .font(.system(size: 16))
                    .frame(width: 18, height: 18)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(step.title).foregroundStyle(i <= current ? .primary : .secondary)
                        if i == current, step.to > step.from {
                            let f = min(max((fraction - step.from) / (step.to - step.from), 0), 1)
                            HStack(spacing: 8) {
                                ProgressView(value: f)
                                Text("\(Int(f * 100))%").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                                    .frame(width: 34, alignment: .trailing)
                            }
                        }
                    }
                }
            }
        }
        .animation(.default, value: current)
    }
}

struct EmptyState: View {
    let model: FilmModel
    @Binding var importing: Bool

    var body: some View {
        VStack(spacing: 14) {
            if let p = model.preparing {
                Text("Analysing the scan").font(.title2)
                AnalysisSteps(fraction: p.fraction, what: p.what).frame(width: 360)
                Text("About a minute; this is only done once per scan.").font(.caption).foregroundStyle(.tertiary)
                Button("Cancel") { model.cancelPrepare() }
            } else if model.loading {
                ProgressView("Opening…")
            } else {
                Image(systemName: "film.stack").font(.system(size: 48)).foregroundStyle(.secondary)
                Text("Open a film").font(.title2)
                Text("Choose or drop a scanned film (MP4 or MOV), or a `<name>.plan.json`.")
                    .foregroundStyle(.secondary)
                Button("Open…") { importing = true }.keyboardShortcut("o")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - scenes

func timecode(_ frame: Int, fps: Double) -> String {
    let t = Double(frame) / fps
    return String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60))
}

// MARK: - transport

struct Transport: View {
    @Bindable var model: FilmModel

    var body: some View {
        VStack(spacing: 6) {
            // the scan's position, across the whole width, one segment per scene
            ChapterBar(model: model)
            controls
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.panel)
    }

    /// Where the picture is in the film (its scenes in order, without the left-out ones), and in the scan.
    var position: String {
        let bar = model.filmTimeline()
        var t = 0, total = 0
        for s in bar where !s.out {
            if s.id == model.currentScene { t = total + max(model.frame - s.frames.lowerBound, 0) }
            total += s.frames.count
        }
        if bar.isEmpty { return "\(timecode(model.frame, fps: model.fps))  ·  frame \(model.frame)" }
        return "\(timecode(t, fps: model.fps)) / \(timecode(total, fps: model.fps))  ·  frame \(model.frame)"
    }

    /// Play and time on the left, view options on the right; on two lines when the window is narrow.
    var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                playAndTime
                Spacer(minLength: 8)
                options
            }
            VStack(alignment: .leading, spacing: 6) {
                playAndTime
                HStack(spacing: 12) {
                    Spacer(minLength: 0)
                    options
                }
            }
        }
    }

    var playAndTime: some View {
        HStack(spacing: 12) {
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").frame(width: 16)
            }
            .buttonStyle(.borderless)
            .help("Play / pause (Space)")
            Text(position).monospacedDigit().foregroundStyle(.secondary)
                .lineLimit(1).fixedSize()
                .help("Time in the film as exported (left-out scenes don't count), and the frame in the scan")
        }
    }

    var options: some View {
        HStack(spacing: 12) {
            Toggle("Loop scene", isOn: $model.loopScene).toggleStyle(.button).fixedSize().help("Loop the scene (L)")
            Picker("View", selection: $model.mode) {
                Text("Restored").tag(ViewMode.restored)
                Text("Before").tag(ViewMode.before)
                Text("Scan").tag(ViewMode.original)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)
            .help("Before (B): colour corrections off. Scan (⇧B): the untouched scan.")
            Toggle("100%", isOn: $model.zoom100).toggleStyle(.button).fixedSize().help("Pixel zoom (Z)")
        }
    }
}

/// The film as a thick bar of scenes in its order (as it plays and is exported, with
/// scenes from other scans), like chapters: played time filled, scene numbers below.
/// Click or drag to move; a scene from another scan opens that scan where you let go.
struct ChapterBar: View {
    let model: FilmModel
    /// While dragging over a scene of another scan: where in the film (frames from the start).
    @State private var dragging: Int?

    var body: some View {
        let bar = model.filmTimeline()
        let offsets = bar.reduce(into: [0]) { $0.append($0.last! + $1.frames.count) }
        let n = max(offsets.last!, 1)
        let current = bar.firstIndex { $0.id == model.currentScene }
        let here = current.map { offsets[$0] + min(max(model.frame - bar[$0].frames.lowerBound, 0), bar[$0].frames.count - 1) } ?? 0
        let pos = dragging ?? here
        let shown = dragging.map { d in offsets.lastIndex { $0 <= d }.map { min($0, bar.count - 1) } } ?? current
        GeometryReader { geo in
            let w = geo.size.width
            let x = { (f: Int) in CGFloat(f) / CGFloat(n) * w }
            let played = x(pos + 1)
            ZStack(alignment: .topLeading) {
                ForEach(bar.indices, id: \.self) { k in
                    let a = x(offsets[k]), b = x(offsets[k + 1])
                    let gap: CGFloat = bar.count > 1 ? 1 : 0
                    let segW = max(b - a - 2 * gap, 1)
                    let out = bar[k].out
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color.primary.opacity(out ? 0.07 : 0.18))
                        Rectangle().fill(Color.accentColor.opacity(out ? 0.35 : 1))
                            .frame(width: min(max(played - a - gap, 0), segW))
                    }
                    .frame(width: segW, height: 8)
                    .clipShape(RoundedRectangle(cornerRadius: 2.5))
                    .offset(x: a + gap)
                    .help(tip(bar[k]))
                    if segW >= 14 || k == shown {
                        Text("\(bar[k].number)")
                            .font(.system(size: 9, weight: k == shown ? .bold : .regular)).monospacedDigit()
                            .italic(bar[k].id.film != model.openName)
                            .foregroundStyle(k == shown ? Color.accentColor : .secondary)
                            .fixedSize()
                            .position(x: a + (b - a) / 2, y: 17)
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    guard !bar.isEmpty else { return }
                    let p = min(max(Int(g.location.x / max(w, 1) * CGFloat(n)), 0), n - 1)
                    let k = min(offsets.lastIndex { $0 <= p } ?? 0, bar.count - 1)
                    model.stop()
                    if bar[k].id.film == model.openName {
                        dragging = nil
                        model.open(scene: bar[k].id, at: bar[k].frames.lowerBound + p - offsets[k])
                    } else {
                        dragging = p  // another scan: opened when the drag ends
                    }
                }
                .onEnded { _ in
                    defer { dragging = nil }
                    guard let p = dragging, !bar.isEmpty else { return }
                    let k = min(offsets.lastIndex { $0 <= p } ?? 0, bar.count - 1)
                    model.open(scene: bar[k].id, at: bar[k].frames.lowerBound + p - offsets[k])
                })
        }
        .frame(height: 22)
    }

    private func tip(_ s: FilmModel.TimelineScene) -> String {
        var t = s.name.isEmpty ? "Scene \(s.number)" : "Scene \(s.number): \(s.name)"
        if s.id.film != model.openName { t += " · from \(s.id.film)" }
        if s.out { t += " · left out" }
        return t
    }
}

// MARK: - inspector

struct Inspector: View {
    let model: FilmModel
    /// What the colour and light sliders change: the scene on screen, or the film's look (every scene).
    @AppStorage("inspectorScope") private var wholeFilm = false

    func sceneTitle(_ k: Int, of plan: FilmPlan) -> String {
        let name = model.openName.map { model.sceneName(SceneID(film: $0, start: plan.scenes[k].start)) } ?? ""
        return name.isEmpty ? "Scene \(k + 1) of \(plan.scenes.count)" : name
    }

    var body: some View {
        let k = model.scene
        let plan = model.plan!
        let out = model.isRemoved(k)
        // the toolbar's height, counted once: the scroll view starts under the toolbar and its content below it
        GeometryReader { geo in
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: max(geo.safeAreaInsets.top, 52)).id("top")  // under the toolbar
                // the scene: name, time, flags, leaving out, cuts
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(sceneTitle(k, of: plan)).font(.headline).lineLimit(2)
                        Spacer()
                        Text(timecode(plan.scenes[k].start, fps: model.fps)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    ForEach(model.flags(k), id: \.code) { f in
                        HStack(alignment: .top) {
                            Image(systemName: "flag.fill").foregroundStyle(.orange)
                            Text(f.text).fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button("Dismiss", systemImage: "xmark.circle.fill") { model.dismissFlag(f.code) }
                                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                                .help("Looked at it: don't flag this scene for this again")
                        }
                        .font(.callout)
                    }
                    HStack {
                        if model.flags(k).count > 1, let s = model.currentScene {
                            Button("Mark as Checked", systemImage: "checkmark") { model.setChecked(true, scenes: [s]) }
                                .help("Looked at it: dismiss all its flags (C)")
                        }
                        if model.hasDismissed() {
                            Button("Show Dismissed Flags") { model.restoreFlags() }.buttonStyle(.link)
                        }
                    }
                    .controlSize(.small)
                    Toggle(isOn: Binding(get: { model.isRemoved(model.scene) }, set: { model.setLeftOut($0, scene: model.scene) })) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Leave out of the film")
                            if model.isBlank(k) {
                                Text("Detected as blank film, e.g. where two reels were taped together.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .toggleStyle(.switch).controlSize(.small)
                    .help("Not played or exported; the scene stays in the list (X)")
                    HStack {
                        Button("Split Here", systemImage: "scissors") { model.splitScene() }.disabled(!model.canSplit)
                            .help("Start a new scene at the current frame (K)")
                        Button("Join with Previous", systemImage: "arrow.up.and.line.horizontal.and.arrow.down") { model.joinWithPrevious() }
                            .disabled(!model.canJoin())
                            .help("Remove the cut at the start of this scene (⇧K)")
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 14).padding(.vertical, 12)

                Divider().padding(.horizontal, 14)

                HStack {
                    Text("Adjust").font(.title3.weight(.semibold))
                    Spacer()
                    Picker("Adjust", selection: $wholeFilm) {
                        Text("This Scene").tag(false)
                        Text("All Scenes").tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .help("This scene: its own corrections. All scenes: the film's look, applied under every scene's own.")
                }
                .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 4)

                let o = wholeFilm ? model.look : model.sceneOverrides()
                let set: (Overrides) -> Void = { wholeFilm ? model.setLook($0) : model.setScene($0) }
                AdjustGroup("Light", icon: "sun.max", key: "light", overrides: o,
                            keys: [\.brilliance, \.exposure, \.highlights, \.shadows, \.brightness, \.contrast, \.blackPoint], set: set) {
                    BarSlider("Brilliance", value: o.brilliance, range: -1 ... 1) { v in var x = o; x.brilliance = v; set(x) }
                        .help("Brings out detail at both ends: lifts the shadows and holds back the highlights")
                    BarSlider("Exposure", value: o.exposure, range: -2 ... 2) { v in var x = o; x.exposure = v; set(x) }
                    BarSlider("Highlights", value: o.highlights, range: -1 ... 1) { v in var x = o; x.highlights = v; set(x) }
                    BarSlider("Shadows", value: o.shadows, range: -1 ... 1) { v in var x = o; x.shadows = v; set(x) }
                    BarSlider("Brightness", value: o.brightness, range: -1 ... 1) { v in var x = o; x.brightness = v; set(x) }
                    BarSlider("Contrast", value: o.contrast, range: -1 ... 1) { v in var x = o; x.contrast = v; set(x) }
                    BarSlider("Black Point", value: o.blackPoint, range: -1 ... 1) { v in var x = o; x.blackPoint = v; set(x) }
                }
                .disabled(out)
                AdjustGroup("Colour", icon: "circle.lefthalf.filled.righthalf.striped.horizontal", key: "colour", overrides: o,
                            keys: [\.saturation, \.warmth, \.tint], set: set) {
                    BarSlider("Saturation", value: o.saturation, range: -1 ... 1) { v in var x = o; x.saturation = v; set(x) }
                    BarSlider("Warmth", value: o.warmth, range: -2 ... 2) { v in var x = o; x.warmth = v; set(x) }
                    BarSlider("Tint", value: o.tint, range: -2 ... 2) { v in var x = o; x.tint = v; set(x) }
                }
                .disabled(out)
                AdjustGroup("Curves", icon: "point.bottomleft.forward.to.point.topright.scurvepath", key: "curves",
                            adjusted: o.curves.map { !$0.isEmpty } ?? false, reset: { var x = o; x.curves = nil; set(x) }) {
                    CurveEditor(curves: o.curves ?? [:]) { c in var x = o; x.curves = c.isEmpty ? nil : c; set(x) }
                }
                .disabled(out)
                AdjustGroup("Correction", icon: "wand.and.stars", key: "auto", overrides: o, keys: [\.strength], set: set) {
                    BarSlider("Strength", value: o.strength, range: 0 ... 1, neutral: 1) { v in var x = o; x.strength = v; set(x) }
                        .help("How much of the measured correction (colour cast, fading, levels) is applied")
                }
                .disabled(out)
                if !wholeFilm {
                    AdjustGroup("Steadiness", icon: "camera.metering.center.weighted", key: "steady",
                                adjusted: model.stability() != "normal", reset: { model.setStability("normal") }) {
                        Picker("Steadiness", selection: Binding(get: { model.stability() }, set: { model.setStability($0) })) {
                            Text("Off").tag("off")
                            Text("Light").tag("light")
                            Text("Normal").tag("normal")
                            Text("Strong").tag("strong")
                        }
                        .pickerStyle(.segmented).labelsHidden()
                        Text(model.canReplan ? "Light keeps more of the camera's own movement; strong holds the picture steadier and crops a little more."
                             : "Open the scan itself (not its plan) to change steadiness and cuts.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .disabled(!model.canReplan || out)
                }

                Divider().padding(.horizontal, 14).padding(.top, 10)

                AdjustGroup("Framing", icon: "crop", key: "framing",
                            adjusted: model.framing != .wide, reset: { model.setFraming(.wide) }) {
                    Picker("Framing", selection: Binding(get: { model.framing }, set: { model.setFraming($0) })) {
                        Text("Wide").tag(Framing.wide)
                        Text("Normal").tag(Framing.normal)
                        Text("Tight").tag(Framing.tight)
                    }
                    .pickerStyle(.segmented).labelsHidden()
                    Text("For the whole film. Wide shows all there is, with the film's rough black sides and the sprocket hole; normal hides them; tight crops a little more.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .disabled(!model.canReplan)
                AdjustGroup("Speed", icon: "speedometer", key: "speed", adjusted: false, reset: nil) {
                    Picker("Shot at", selection: Binding(get: { model.fps }, set: { model.setFPS($0) })) {
                        ForEach([16.0, 18, 24], id: \.self) { Text("\(Int($0)) fps").tag($0) }
                        if ![16.0, 18, 24].contains(model.fps) { Text(String(format: "%g fps", model.fps)).tag(model.fps) }
                    }
                }
                AdjustGroup("Film", icon: "film", key: "info", adjusted: false, reset: nil) {
                    FilmInfoSection(model: model)
                }
            }
            .padding(.bottom, 14)
        }
        .contentMargins(.top, 0, for: .scrollContent)
        .defaultScrollAnchor(.top)
        // it may open scrolled down (the toolbar's inset): start at the top
        .onAppear { DispatchQueue.main.async { proxy.scrollTo("top", anchor: .top) } }
        }
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(Color.panel)
    }
}

/// A collapsible group of adjustments, as in Photos: a header with its icon and title,
/// a revert arrow while it is changed and an AUTO button, lit while it is left to the automatic correction (both go back to it).
struct AdjustGroup<Content: View>: View {
    let title: String
    let icon: String
    let adjusted: Bool
    let reset: (() -> Void)?
    @ViewBuilder let content: Content
    @AppStorage private var open: Bool

    init(_ title: String, icon: String, key: String, adjusted: Bool, reset: (() -> Void)?, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.adjusted = adjusted
        self.reset = reset
        self.content = content()
        _open = AppStorage(wrappedValue: true, "inspectorGroup." + key)
    }

    /// A group of colour sliders: changed when any of `keys` is set; the arrow puts them back to automatic.
    init(_ title: String, icon: String, key: String, overrides: Overrides, keys: [WritableKeyPath<Overrides, Double?>],
         set: @escaping (Overrides) -> Void, @ViewBuilder content: () -> Content) {
        var cleared = overrides
        for k in keys { cleared[keyPath: k] = nil }
        self.init(title, icon: icon, key: key, adjusted: cleared != overrides, reset: { set(cleared) }, content: content)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                // only this part opens and closes the group, not the buttons beside it (also when they do nothing)
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .frame(width: 12)
                    Image(systemName: icon).foregroundStyle(.secondary).frame(width: 20)
                    Text(title).font(.title3)
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.easeInOut(duration: 0.15)) { open.toggle() } }
                if let reset {
                    Button { reset() } label: { Image(systemName: "arrow.uturn.backward") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(adjusted ? .primary : .tertiary)
                        .disabled(!adjusted)
                        .help("Back to automatic")
                    Button { if adjusted { reset() } } label: {
                        Text("AUTO")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .foregroundStyle(adjusted ? Color.secondary : Color.primary)
                            .background(Capsule().fill(adjusted ? Color.clear : Color.primary.opacity(0.12)))
                            .overlay(Capsule().stroke(Color.secondary.opacity(0.6), lineWidth: 1))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(adjusted ? "Changed by hand: click to go back to automatic" : "Automatic")
                }
            }
            if open {
                VStack(alignment: .leading, spacing: 6) { content }
                    .padding(.leading, 20)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }
}

/// A Photos-style slider: the whole bar is the control. The name on the left, the value on
/// the right; drag sideways to change it (relative, so a click doesn't jump), double-click to reset.
struct BarSlider: View {
    let label: String
    let value: Double?
    let range: ClosedRange<Double>
    var neutral: Double = 0
    let set: (Double?) -> Void
    @State private var dragStart: Double?
    @State private var hovering = false

    init(_ label: String, value: Double?, range: ClosedRange<Double>, neutral: Double = 0, set: @escaping (Double?) -> Void) {
        self.label = label
        self.value = value
        self.range = range
        self.neutral = neutral
        self.set = set
    }

    var body: some View {
        let v = value ?? neutral
        let span = range.upperBound - range.lowerBound
        GeometryReader { geo in
            let w = geo.size.width
            let x = { (t: Double) in CGFloat((t - range.lowerBound) / span) * w }
            // filled from the neutral point (or the start, when neutral is an end) to the value
            let origin = neutral > range.lowerBound && neutral < range.upperBound ? neutral : range.lowerBound
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(hovering || dragStart != nil ? 0.10 : 0.07))
                Rectangle().fill(Color.primary.opacity(0.16))
                    .frame(width: abs(x(v) - x(origin)))
                    .offset(x: min(x(v), x(origin)))
                Rectangle().fill(Color.primary.opacity(value == nil ? 0.35 : 0.9))
                    .frame(width: 2)
                    .offset(x: min(max(x(v) - 1, 0), w - 2))
                HStack {
                    Text(label)
                    Spacer()
                    Text(value == nil ? "Auto" : String(format: neutral == 1 ? "%.0f%%" : "%+.2f", neutral == 1 ? v * 100 : v))
                        .monospacedDigit()
                        .foregroundStyle(value == nil ? .secondary : .primary)
                }
                .padding(.horizontal, 10)
            }
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { g in
                    let start = dragStart ?? v
                    if dragStart == nil { dragStart = start }
                    var t = start + Double(g.translation.width / max(w, 1)) * span
                    t = min(max(t, range.lowerBound), range.upperBound)
                    if abs(t - neutral) < span * 0.01 { t = neutral }  // a small catch at neutral
                    t = (t * 100).rounded() / 100
                    set(t == neutral ? nil : t)
                }
                .onEnded { _ in dragStart = nil })
            .simultaneousGesture(TapGesture(count: 2).onEnded { set(nil) })
            .onHover { hovering = $0 }
        }
        .frame(height: 26)
        .help("Drag sideways to change; double-click for automatic")
    }
}

/// Title, year, place and description: kept in the recipe, written into exported files.
struct FilmInfoSection: View {
    let model: FilmModel
    @State private var title = ""
    @State private var year = ""
    @State private var place = ""
    @State private var description = ""

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 6) {
            GridRow {
                Text("Title").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                TextField("Title", text: $title, prompt: Text(model.title)).onSubmit(save)
            }
            GridRow {
                Text("Year").foregroundStyle(.secondary)
                TextField("Year", text: $year).onSubmit(save)
            }
            GridRow {
                Text("Place").foregroundStyle(.secondary)
                TextField("Place", text: $place).onSubmit(save)
            }
            GridRow {
                Text("About").foregroundStyle(.secondary)
                TextField("Description", text: $description, axis: .vertical).lineLimit(2 ... 5).onSubmit(save)
            }
        }
        .textFieldStyle(.roundedBorder)
        .labelsHidden()
        .onAppear(perform: load)
        .onChange(of: model.title) { load() }
        .onChange(of: [title, year, place, description]) { save() }
    }

    func load() {
        title = model.info("title")
        year = model.info("year")
        place = model.info("place")
        description = model.info("description")
    }

    func save() {
        model.setInfo("title", title)
        model.setInfo("year", year)
        model.setInfo("place", place)
        model.setInfo("description", description)
    }
}

/// All scenes of the film at a glance, with their current colour: for spotting a
/// scene that doesn't match the others without playing the film.
struct ContactSheet: View {
    let model: FilmModel

    var body: some View {
        let o = model.organiser()
        let film = model.outputFilm ?? ""
        let seq = o.sequence(of: film)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 320), spacing: 10)], spacing: 12) {
                    ForEach(seq, id: \.self) { s in
                        let info = model.sceneInfo(s)
                        VStack(alignment: .leading, spacing: 4) {
                            SceneThumb(model: model, scene: s)
                                .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.accentColor, lineWidth: s == model.currentScene ? 3 : 0))
                                .opacity(info.removed ? 0.35 : 1)
                            HStack(spacing: 4) {
                                Text(model.sceneLabel(s)).bold().lineLimit(1)
                                Text(info.duration).monospacedDigit().foregroundStyle(.secondary)
                                if s.film != film { Text("from \(s.film)").foregroundStyle(.secondary).lineLimit(1) }
                                Spacer()
                                if info.adjusted { Image(systemName: "slider.horizontal.3").foregroundStyle(.secondary) }
                                if info.flagged { Image(systemName: "flag.fill").foregroundStyle(.orange) }
                            }
                            .font(.caption)
                        }
                        .id(s)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            model.open(scene: s, in: film)
                            model.contactSheet = false
                        }
                        .onTapGesture { model.open(scene: s, in: film) }
                        .draggable(s.dragText(from: film))
                        .dropDestination(for: String.self) { items, _ in
                            let moving = SceneID.dragged(items).filter { $0 != s }
                            guard !moving.isEmpty else { return false }
                            model.moveScenes(moving, to: film, before: s, from: SceneID.listedIn(items))
                            return true
                        }
                        .help("Click to select, double-click to open in the viewer, drag to reorder")
                    }
                }
                .padding(12)
            }
            .onAppear { if let s = model.currentScene { proxy.scrollTo(s, anchor: .center) } }
            .onAppear { model.library.requestSceneThumbs(Array(Set(seq.map(\.film))).filter { $0 != model.openName }) }
        }
    }
}


/// Photos-style curves: one for all channels (RGB) and one per channel. Click on the curve to
/// add a point, drag points, double-click a point to remove it (the two ends stay).
struct CurveEditor: View {
    let curves: [String: [[Double]]]
    let set: ([String: [[Double]]]) -> Void
    @State private var channel = "rgb"
    @State private var dragging: Int?

    static let channels: [(key: String, title: String, color: Color)] = [
        ("rgb", "RGB", .primary), ("r", "Red", .red), ("g", "Green", .green), ("b", "Blue", .blue),
    ]

    var points: [[Double]] { (curves[channel] ?? ToneCurve.identity).sorted { $0[0] < $1[0] } }
    var color: Color { Self.channels.first { $0.key == channel }?.color ?? .primary }

    func store(_ p: [[Double]]) {
        var c = curves
        c[channel] = ToneCurve.isIdentity(p) && p.count == 2 ? nil : p.map { $0.map { ($0 * 1000).rounded() / 1000 } }
        set(c)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Channel", selection: $channel) {
                ForEach(Self.channels, id: \.key) { ch in
                    Text(ch.title + (curves[ch.key] == nil ? "" : " •")).tag(ch.key)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            GeometryReader { geo in
                let size = CGSize(width: geo.size.width - 12, height: geo.size.height - 12)  // room for the end points
                let pos = { (p: [Double]) in CGPoint(x: p[0] * size.width, y: (1 - p[1]) * size.height) }
                ZStack {
                    RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(0.06))
                    // quarter grid and the straight line
                    Path { path in
                        for i in 1 ..< 4 {
                            let f = CGFloat(i) / 4
                            path.move(to: CGPoint(x: f * size.width, y: 0)); path.addLine(to: CGPoint(x: f * size.width, y: size.height))
                            path.move(to: CGPoint(x: 0, y: f * size.height)); path.addLine(to: CGPoint(x: size.width, y: f * size.height))
                        }
                    }
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    Path { path in
                        path.move(to: CGPoint(x: 0, y: size.height)); path.addLine(to: CGPoint(x: size.width, y: 0))
                    }
                    .stroke(Color.primary.opacity(0.15), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    // the other channels' curves, faint
                    ForEach(Self.channels.filter { $0.key != channel && curves[$0.key] != nil }, id: \.key) { ch in
                        curvePath(curves[ch.key]!, size).stroke(ch.color.opacity(0.35), lineWidth: 1)
                    }
                    curvePath(points, size).stroke(color, lineWidth: 1.5)
                    ForEach(points.indices, id: \.self) { i in
                        Circle().fill(Color.panel).overlay(Circle().stroke(color, lineWidth: 1.5))
                            .frame(width: 10, height: 10)
                            .position(pos(points[i]))
                            .onTapGesture(count: 2) {
                                var p = points
                                guard i > 0, i < p.count - 1 else { return }
                                p.remove(at: i)
                                store(p)
                            }
                    }
                }
                .frame(width: size.width, height: size.height)
                .padding(6)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        var p = points
                        let x = min(max((g.location.x - 6) / size.width, 0), 1)
                        let y = min(max(1 - (g.location.y - 6) / size.height, 0), 1)
                        if dragging == nil {
                            // a point near the press, else a new one on the curve there
                            let start = CGPoint(x: g.startLocation.x - 6, y: g.startLocation.y - 6)
                            if let near = p.indices.min(by: { hypot(pos(p[$0]).x - start.x, pos(p[$0]).y - start.y) < hypot(pos(p[$1]).x - start.x, pos(p[$1]).y - start.y) }),
                               hypot(pos(p[near]).x - start.x, pos(p[near]).y - start.y) < 12 {
                                dragging = near
                            } else {
                                let sx = min(max(start.x / size.width, 0), 1)
                                let i = p.firstIndex { $0[0] > sx } ?? p.count
                                guard i > 0, i < p.count else { return }
                                p.insert([sx, ToneCurve.apply(p, sx)], at: i)
                                dragging = i
                            }
                        }
                        guard let i = dragging, p.indices.contains(i) else { return }
                        // a point stays between its neighbours
                        let lo = i > 0 ? p[i - 1][0] + 0.01 : 0
                        let hi = i < p.count - 1 ? p[i + 1][0] - 0.01 : 1
                        p[i] = [min(max(x, lo), hi), y]
                        store(p)
                    }
                    .onEnded { _ in dragging = nil })
            }
            .aspectRatio(1, contentMode: .fit)
            HStack {
                Text("Click the curve to add a point; double-click a point to remove it.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if curves[channel] != nil {
                    Button("Reset") { store(ToneCurve.identity) }.buttonStyle(.link).font(.caption)
                }
            }
        }
    }

    func curvePath(_ pts: [[Double]], _ size: CGSize) -> Path {
        Path { path in
            for i in 0 ... 64 {
                let x = Double(i) / 64
                let y = min(max(ToneCurve.apply(pts, x), 0), 1)
                let pt = CGPoint(x: x * size.width, y: (1 - y) * size.height)
                if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
            }
        }
    }
}
