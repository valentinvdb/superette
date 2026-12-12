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
                .navigationSplitViewColumnWidth(min: 210, ideal: 250)
        } content: {
            if model.film != nil {
                SceneList(model: model)
                    .navigationSplitViewColumnWidth(min: 220, ideal: 270)
            } else {
                Text(model.library.root == nil ? "" : "Choose a film").foregroundStyle(.secondary)
                    .navigationSplitViewColumnWidth(min: 220, ideal: 270)
            }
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
    let accessory = NSHostingView(rootView: ExportOptions(model: model) {
        // keep the file name in step with the format and rate
        guard let u = model.defaultExportURL() else { return }
        panel.nameFieldStringValue = u.lastPathComponent
    })
    accessory.frame.size = accessory.fittingSize
    panel.accessoryView = accessory
    if panel.runModal() == .OK, let dest = panel.url { model.export(to: dest) }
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

struct EmptyState: View {
    let model: FilmModel
    @Binding var importing: Bool

    var body: some View {
        VStack(spacing: 14) {
            if let p = model.preparing {
                Text("Analysing the scan").font(.title2)
                ProgressView(value: p.fraction).frame(width: 320)
                Text(p.what).foregroundStyle(.secondary)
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

struct SceneList: View {
    let model: FilmModel

    var body: some View {
        let plan = model.plan!
        List(selection: Binding(get: { model.scene }, set: { if let k = $0 { model.goToScene(k) } })) {
            Section("\(plan.scenes.count) scenes · \(plan.scenes.indices.filter { !model.flags($0).isEmpty }.count) to review") {
                ForEach(plan.scenes.indices, id: \.self) { k in
                    HStack(spacing: 8) {
                        Group {
                            if let img = model.thumbnails[k] {
                                Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                            } else {
                                Rectangle().fill(.quaternary).aspectRatio(4 / 3, contentMode: .fit)
                            }
                        }
                        .frame(width: 96)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                        .opacity(model.isRemoved(k) ? 0.35 : 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Scene \(k + 1)")
                                .strikethrough(model.isRemoved(k))
                                .foregroundStyle(model.isRemoved(k) ? .secondary : .primary)
                            if model.isRemoved(k) {
                                Text("blank film, left out").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if model.isAdjusted(k) {
                            Image(systemName: "slider.horizontal.3").foregroundStyle(.secondary).help("adjusted")
                        }
                        if !model.flags(k).isEmpty {
                            Image(systemName: "flag.fill").foregroundStyle(.orange)
                                .help(model.flags(k).map(\.text).joined(separator: "\n"))
                        }
                        Text(timecode(plan.scenes[k].start, fps: model.fps))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    .tag(k)
                }
            }
        }
    }
}

func timecode(_ frame: Int, fps: Double) -> String {
    let t = Double(frame) / fps
    return String(format: "%d:%04.1f", Int(t) / 60, t.truncatingRemainder(dividingBy: 60))
}

// MARK: - transport

struct Transport: View {
    @Bindable var model: FilmModel

    var body: some View {
        HStack(spacing: 12) {
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").frame(width: 16)
            }
            .buttonStyle(.borderless)
            .help("Play / pause (Space)")
            Slider(value: Binding(get: { Double(model.frame) }, set: { model.stop(); model.frame = Int($0) }),
                   in: 0 ... Double(max(model.frames - 1, 1)))
            Text("\(timecode(model.frame, fps: model.fps))  ·  frame \(model.frame)")
                .monospacedDigit().foregroundStyle(.secondary).frame(width: 150, alignment: .trailing)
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
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

// MARK: - inspector

struct Inspector: View {
    let model: FilmModel

    var body: some View {
        let k = model.scene
        let plan = model.plan!
        Form {
            Section {
                LabeledContent("Scene \(k + 1) of \(plan.scenes.count)") {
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
                if model.hasDismissed() {
                    Button("Show dismissed flags again") { model.restoreFlags() }.buttonStyle(.link)
                }
                if model.isBlank(k) {
                    Toggle(isOn: Binding(get: { model.isRemoved(k) }, set: { model.setLeftOut($0, scene: k) })) {
                        Text("Leave out (blank film)")
                        Text("Detected as blank film, e.g. where two reels were taped together.")
                    }
                }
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
        let plan = model.plan!
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 320), spacing: 10)], spacing: 12) {
                    ForEach(plan.scenes.indices, id: \.self) { k in
                        VStack(alignment: .leading, spacing: 4) {
                            Group {
                                if let img = model.thumbnails[k] {
                                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
                                } else {
                                    Rectangle().fill(.quaternary).aspectRatio(4 / 3, contentMode: .fit)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor, lineWidth: k == model.scene ? 3 : 0))
                            .opacity(model.isRemoved(k) ? 0.35 : 1)
                            HStack(spacing: 4) {
                                Text("\(k + 1)").bold()
                                Text(timecode(plan.scenes[k].start, fps: model.fps)).monospacedDigit().foregroundStyle(.secondary)
                                Spacer()
                                if model.isAdjusted(k) { Image(systemName: "slider.horizontal.3").foregroundStyle(.secondary) }
                                if !model.flags(k).isEmpty {
                                    Image(systemName: "flag.fill").foregroundStyle(.orange)
                                        .help(model.flags(k).map(\.text).joined(separator: "\n"))
                                }
                            }
                            .font(.caption)
                        }
                        .id(k)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            model.goToScene(k)
                            model.contactSheet = false
                        }
                        .onTapGesture { model.goToScene(k) }
                        .help("Click to select, double-click to open in the viewer")
                    }
                }
                .padding(12)
            }
            .onAppear { proxy.scrollTo(model.scene, anchor: .center) }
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
