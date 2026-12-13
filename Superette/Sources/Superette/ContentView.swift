import SuperetteEngine
import SwiftUI
import UniformTypeIdentifiers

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
        .background(.bar)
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

    var controls: some View {
        HStack(spacing: 12) {
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").frame(width: 16)
            }
            .buttonStyle(.borderless)
            .help("Play / pause (Space)")
            Text(position).monospacedDigit().foregroundStyle(.secondary)
                .help("Time in the film as exported (left-out scenes don't count), and the frame in the scan")
            Spacer()
            Toggle("Loop scene", isOn: $model.loopScene).toggleStyle(.button).help("Loop the scene (L)")
            Picker("View", selection: $model.mode) {
                Text("Restored").tag(ViewMode.restored)
                Text("Before").tag(ViewMode.before)
                Text("Scan").tag(ViewMode.original)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)
            .help("Before (B): colour corrections off. Scan (⇧B): the untouched scan.")
            Toggle("100%", isOn: $model.zoom100).toggleStyle(.button).help("Pixel zoom (Z)")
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

    func sceneTitle(_ k: Int, of plan: FilmPlan) -> String {
        let name = model.openName.map { model.sceneName(SceneID(film: $0, start: plan.scenes[k].start)) } ?? ""
        return "Scene \(k + 1) of \(plan.scenes.count)" + (name.isEmpty ? "" : ": \(name)")
    }

    var body: some View {
        let k = model.scene
        let plan = model.plan!
        Form {
            Section {
                LabeledContent(sceneTitle(k, of: plan)) {
                    Text(timecode(plan.scenes[k].start, fps: model.fps)).monospacedDigit()
                }
                ForEach(model.flags(k), id: \.code) { f in
                    HStack {
                        Label(f.text, systemImage: "flag.fill").foregroundStyle(.orange)
                        Spacer()
                        Button("Dismiss", systemImage: "xmark.circle") { model.dismissFlag(f.code) }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .help("Looked at it: don't flag this scene for this again")
                    }
                }
                if model.flags(k).count > 1, let s = model.currentScene {
                    Button("Mark Scene as Checked", systemImage: "checkmark") { model.setChecked(true, scenes: [s]) }
                        .help("Looked at it: dismiss all its flags (C)")
                }
                if model.hasDismissed() {
                    Button("Show dismissed flags again") { model.restoreFlags() }.buttonStyle(.link)
                }
                Toggle(isOn: Binding(get: { model.isRemoved(model.scene) }, set: { model.setLeftOut($0, scene: model.scene) })) {
                    Text("Leave out of the film")
                    if model.isBlank(k) {
                        Text("Detected as blank film, e.g. where two reels were taped together.")
                    }
                }
                .help("Not played or exported; the scene stays in the list (X)")
                HStack {
                    Button("Split Here") { model.splitScene() }.disabled(!model.canSplit)
                        .help("Start a new scene at the current frame (K)")
                    Button("Join with Previous") { model.joinWithPrevious() }.disabled(!model.canJoin())
                        .help("Remove the cut at the start of this scene (⇧K)")
                }
            }
            Section {
                Picker("Steadiness", selection: Binding(get: { model.stability() }, set: { model.setStability($0) })) {
                    Text("Off").tag("off")
                    Text("Light").tag("light")
                    Text("Normal").tag("normal")
                    Text("Strong").tag("strong")
                }
                .pickerStyle(.segmented)
                .disabled(!model.canReplan || model.isRemoved(k))
            } header: {
                Text("Camera shake")
            } footer: {
                if !model.canReplan {
                    Text("Open the scan itself (not its plan) to change steadiness and cuts.").foregroundStyle(.secondary)
                } else {
                    Text("Light keeps more of the camera's own movement; strong holds the picture steadier and crops a little more.")
                        .foregroundStyle(.secondary)
                }
            }
            ColorSection(title: "Colour and light", overrides: model.sceneOverrides(), reset: "Reset scene") {
                model.setScene($0)
            }
            Section("Speed") {
                Picker("Shot at", selection: Binding(get: { model.fps }, set: { model.setFPS($0) })) {
                    ForEach([16.0, 18, 24], id: \.self) { Text("\(Int($0)) fps").tag($0) }
                    if ![16.0, 18, 24].contains(model.fps) { Text(String(format: "%g fps", model.fps)).tag(model.fps) }
                }
            }
            ColorSection(title: "Film look (all scenes)", overrides: model.look, reset: "Reset look") {
                model.setLook($0)
            }
            FilmInfoSection(model: model)
        }
        .formStyle(.grouped)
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
        Section("Film") {
            TextField("Title", text: $title, prompt: Text(model.title)).onSubmit(save)
            TextField("Year", text: $year).onSubmit(save)
            TextField("Place", text: $place).onSubmit(save)
            TextField("Description", text: $description, axis: .vertical).lineLimit(2 ... 5).onSubmit(save)
        }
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

struct ColorSection: View {
    let title: String
    let overrides: Overrides
    let reset: String
    let set: (Overrides) -> Void

    var body: some View {
        Section {
            slider("Auto strength", \.strength, 0 ... 1, neutral: 1, format: { "\(Int(($0 * 100).rounded()))%" })
            slider("Warmth", \.warmth, -2 ... 2, left: "cooler", right: "warmer")
            slider("Tint", \.tint, -2 ... 2, left: "green", right: "magenta")
            slider("Exposure", \.exposure, -2 ... 2, left: "darker", right: "brighter")
            slider("Contrast", \.contrast, -1 ... 1, left: "less", right: "more")
            slider("Saturation", \.saturation, -1 ... 1, left: "less", right: "more")
        } header: {
            HStack {
                Text(title)
                Spacer()
                let adjusted = !overrides.normalized().isEmpty
                Text(adjusted ? "Adjusted" : "Auto").foregroundStyle(adjusted ? .primary : .secondary)
                if adjusted {
                    Button(reset) { var o = Overrides(); o.stability = overrides.stability; set(o) }
                        .buttonStyle(.link)
                }
            }
        }
    }

    func slider(_ label: String, _ key: WritableKeyPath<Overrides, Double?>, _ range: ClosedRange<Double>,
                neutral: Double = 0, left: String? = nil, right: String? = nil,
                format: (Double) -> String = { String(format: "%+.2f", $0) }) -> some View {
        let value = overrides[keyPath: key] ?? neutral
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                Spacer()
                Text(abs(value - neutral) < 1e-6 ? "Auto" : format(value))
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { value }, set: { v in
                var o = overrides
                let snapped = abs(v - neutral) < (range.upperBound - range.lowerBound) * 0.01 ? neutral : v
                o[keyPath: key] = (snapped * 100).rounded() / 100
                set(o)
            }), in: range) {
                EmptyView()
            } minimumValueLabel: {
                Text(left ?? "").font(.caption2).foregroundStyle(.secondary)
            } maximumValueLabel: {
                Text(right ?? "").font(.caption2).foregroundStyle(.secondary)
            }
            .labelsHidden()
        }
    }
}
