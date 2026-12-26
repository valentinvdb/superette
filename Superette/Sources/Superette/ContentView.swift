import SuperetteEngine
import SwiftUI
import UniformTypeIdentifiers

/// The window: the library, the film with its controls and filmstrip, and the inspector.
struct ContentView: View {
    @Bindable var model: FilmModel
    @AppStorage("showInspector") private var showInspector = true
    /// The sidebar as the user left it (picture-only viewing hides it for a while).
    @AppStorage("showSidebar") private var showSidebar = true
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var importing = false

    var ready: Bool { model.film != nil && model.preparing == nil }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            LibraryView(model: model)
                .navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 420)
        } detail: {
            if ready {
                workspace
                    .frame(minWidth: 380, minHeight: 300)
                    .inspector(isPresented: Binding(get: { showInspector && !model.focusMode }, set: { if !model.focusMode { showInspector = $0 } })) {
                        Inspector(model: model)
                            .inspectorColumnWidth(min: 260, ideal: 300, max: 420)
                    }
            } else {
                EmptyState(model: model, importing: $importing)
            }
        }
        .navigationTitle(model.outputFilm.map(model.displayTitle) ?? "Superette")
        .navigationSubtitle(subtitle)
        .toolbar { toolbar }
        .toolbar(model.focusMode ? .hidden : .automatic, for: .windowToolbar)
        .toolbarBackground(model.focusMode ? .hidden : .automatic, for: .windowToolbar)
        .onChange(of: model.focusMode) {
            withAnimation { columns = model.focusMode || !showSidebar ? .detailOnly : .all }
        }
        .onChange(of: columns) { if !model.focusMode { showSidebar = columns != .detailOnly } }
        .onAppear { columns = showSidebar ? .all : .detailOnly }
        // a film was analysed: it may be a part of another
        .onChange(of: model.library.items.filter { $0.outline != nil }.map(\.name), initial: true) { model.joinParts() }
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

    @ViewBuilder var workspace: some View {
        if model.contactSheet, !model.focusMode {
            ContactSheet(model: model).background(Color.panel)
        } else {
            VStack(spacing: 0) {
                ViewerView(model: model)
                    .frame(minWidth: 380, minHeight: 200)
                    .overlay { if model.focusMode { FocusControls(model: model) } }
                    .accessibilityLabel("Picture")
                    .ignoresSafeArea(edges: model.focusMode ? .all : [])
                if !model.focusMode {
                    VStack(spacing: 0) {
                        PlaybackBar(model: model)
                        Filmstrip(model: model)
                    }
                    .background(Color.panel)
                }
            }
        }
    }

    /// When it was filmed, and whether the exported file is up to date.
    var subtitle: String {
        guard let name = model.outputFilm, ready else { return "" }
        if let p = model.exportProgress { return "Exporting, \(Int(p * 100))%" }
        let export: String? = model.library.item(named: name).flatMap {
            switch model.library.status($0) {
            case .exported: "Exported"
            case .changed: "Changed since export"
            case .ready: "Not exported"
            default: nil
            }
        }
        return [model.dateText(name), export].compactMap { $0 }.joined(separator: " · ")
    }

    @ToolbarContentBuilder var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("Mode", selection: $model.workMode) {
                ForEach(WorkMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            .frame(width: 180)
            .disabled(!ready)
            .help("Review: flags, cuts, order (⌘1). Restore: colour, light, steadiness (⌘2).")
            .onChange(of: model.workMode) { if ready { showInspector = true } }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Toggle(isOn: $model.contactSheet) { Label("Contact Sheet", systemImage: "square.grid.2x2") }
                .disabled(!ready).help("All scenes at a glance (G)")
            Button("Inspector", systemImage: "sidebar.right") { showInspector.toggle() }
                .disabled(!ready).help("Show or hide the inspector (⌥⌘I)")
        }
        ToolbarItem(placement: .primaryAction) {
            if let p = model.exportProgress {
                HStack(spacing: 6) {
                    ProgressView(value: p).frame(width: 90)
                    Button("Cancel Export", systemImage: "xmark.circle.fill") { model.cancelExport() }.labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                .padding(.horizontal, 6)
            } else {
                Button { exportPanel(model) } label: { Label("Export", systemImage: "square.and.arrow.up") }
                    .labelStyle(.titleAndIcon)
                    .buttonStyle(.borderedProminent)
                    .tint(.accentColor)
                    .disabled(!ready || model.isExporting)
                    .help("Export this film (⌘E). “Export all”, under the library, does every film that needs it.")
            }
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
