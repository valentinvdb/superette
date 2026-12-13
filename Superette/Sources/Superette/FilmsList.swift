import AppKit
import UniformTypeIdentifiers
import SuperetteEngine
import SwiftUI

/// The archive: one line per film with its state; filters; background
/// analysis and batch export.
enum SidebarSelection: Hashable {
    case film(String)
    case scene(SceneID)
}

extension SceneID {
    /// What a scene row carries when dragged.
    var dragText: String { "superette-scene\t\(film)\t\(start)" }

    /// Several dragged scenes: one per line.
    static func dragged(_ items: [String]) -> [SceneID] {
        items.flatMap { $0.split(separator: "\n").compactMap { SceneID(dragText: String($0)) } }
    }

    init?(dragText t: String) {
        let p = t.split(separator: "\t", omittingEmptySubsequences: false)
        guard p.count == 3, p[0] == "superette-scene", let s = Int(p[2]) else { return nil }
        self.init(film: String(p[1]), start: s)
    }
}

struct FilmsList: View {
    let model: FilmModel
    var library: Library { model.library }
    @State private var expanded = Set<String>()
    /// The rows selected: ⌘-click and ⇧-click add scenes, to move several at once.
    @State private var selected = Set<SidebarSelection>()

    var selection: Binding<Set<SidebarSelection>> {
        Binding(get: { selected }, set: { new in
            let added = new.subtracting(selected)
            selected = new
            // show the row just clicked (or the only one)
            switch added.count == 1 ? added.first : (new.count == 1 ? new.first : nil) {
            case .film(let name)?: if name != model.outputFilm { model.openFilm(name) }
            case .scene(let s)?: if s != model.currentScene { model.open(scene: s) }
            case nil: break
            }
        })
    }

    /// Selected scenes in the order the list shows them.
    var selectedScenes: [SceneID] {
        let o = model.organiser()
        return library.shown.flatMap { o.sequence(of: $0.name) }.filter { selected.contains(.scene($0)) }
    }

    /// What a row's drag or menu acts on: the selection when the row is part of it, else the row alone.
    func acting(on s: SceneID) -> [SceneID] {
        selected.contains(.scene(s)) && selectedScenes.count > 1 ? selectedScenes : [s]
    }

    func expandedBinding(_ name: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(name) }, set: { if $0 { expanded.insert(name) } else { expanded.remove(name) } })
    }

    /// Scans whose scene pictures the open drawers show (other than the open film's, which has live ones).
    var scansShown: [String] {
        let o = model.organiser()
        return Array(Set(expanded.flatMap { o.sequence(of: $0).map(\.film) })).filter { $0 != model.openName }
    }

    func drop(_ items: [String], into film: String, before: SceneID?) -> Bool {
        let scenes = SceneID.dragged(items).filter { $0 != before }
        guard !scenes.isEmpty else { return false }
        model.moveScenes(scenes, to: film, before: before)
        expanded.insert(film)
        return true
    }

    @ViewBuilder
    func sceneMenu(_ s: SceneID, in film: String, seq: [SceneID]) -> some View {
        if let i = seq.firstIndex(of: s) {
            Button("Move Up") { model.moveScenes([s], to: film, before: seq[i - 1]) }.disabled(i == 0)
            Button("Move Down") { model.moveScenes([s], to: film, before: i + 2 < seq.count ? seq[i + 2] : nil) }
                .disabled(i + 1 >= seq.count)
        }
        let scenes = acting(on: s)
        Menu(scenes.count > 1 ? "Move \(scenes.count) Scenes to Film" : "Move to Film") {
            ForEach(library.items.filter { $0.outline != nil && $0.name != film }) { other in
                Button(other.name) {
                    model.moveScenes(scenes, to: other.name)
                    expanded.insert(other.name)
                }
            }
        }
        if s.film != film {
            Button("Back to \(s.film)") { model.sendHome(s) }
        }
    }

    @ViewBuilder
    func filmMenu(_ it: Library.Item) -> some View {
        Button("Show Scan in Finder") { NSWorkspace.shared.activateFileViewerSelecting([it.files.scan]) }
        if library.status(it) == .exported || library.status(it) == .changed {
            Button("Show Export in Finder") {
                if let (u, _) = it.files.latestOutput() { NSWorkspace.shared.activateFileViewerSelecting([u]) }
            }
        }
        if it.outline != nil, !model.organiser().sequence(of: it.name).isEmpty {
            Divider()
            Menu("Add All Scenes to Film") {
                ForEach(library.items.filter { $0.outline != nil && $0.name != it.name }) { other in
                    Button(other.name) {
                        model.mergeFilm(it.name, into: other.name)
                        expanded.insert(other.name)
                    }
                }
            }
        }
    }

    var body: some View {
        @Bindable var lib = model.library
        VStack(spacing: 0) {
            if library.root == nil {
                ContentUnavailableView {
                    Label("Your films", systemImage: "film.stack")
                } description: {
                    Text("Choose the folder with your scans. Every film is analysed in the background; scans are never changed.")
                } actions: {
                    Button("Choose Folder…") { chooseLibraryFolder(library) }
                }
            } else {
                Picker("Show", selection: $lib.filter) {
                    ForEach(Library.Filter.allCases) { f in
                        Text(f == .review && library.reviewCount > 0 ? "Review (\(library.reviewCount))" : f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(8)
                List(selection: selection) {
                    ForEach(library.shown) { it in
                        DisclosureGroup(isExpanded: expandedBinding(it.name)) {
                            let seq = model.organiser().sequence(of: it.name)
                            ForEach(Array(seq.enumerated()), id: \.element) { n, s in
                                SceneRow(model: model, scene: s, number: n + 1, home: it.name)
                                    .tag(SidebarSelection.scene(s))
                                    .itemProvider { NSItemProvider(object: s.dragText as NSString) }
                                    .contextMenu { sceneMenu(s, in: it.name, seq: seq) }
                            }
                            // within the film: the list's own reordering (rows make room while dragging)
                            .onMove { from, to in
                                let moving = from.map { seq[$0] }
                                let before = seq[min(to, seq.count)...].first { !moving.contains($0) }
                                withAnimation { model.moveScenes(moving, to: it.name, before: before) }
                            }
                            // from another film
                            .onInsert(of: [.plainText]) { at, providers in
                                let before = at < seq.count ? seq[at] : nil
                                Task { @MainActor in
                                    var texts: [String] = []
                                    for p in providers {
                                        if let t = try? await p.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? Data,
                                           let str = String(data: t, encoding: .utf8) { texts.append(str) }
                                        else if let t = try? await p.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String { texts.append(t) }
                                    }
                                    _ = withAnimation { drop(texts, into: it.name, before: before) }
                                }
                            }
                        } label: {
                            FilmRow(item: it, status: library.status(it), scenes: model.organiser().sequence(of: it.name).count,
                                    flagged: library.flagged(it), paused: library.paused, picture: library.thumbnails[it.name])
                                .tag(SidebarSelection.film(it.name))
                                .dropDestination(for: String.self) { items, _ in drop(items, into: it.name, before: nil) }
                                .contextMenu { filmMenu(it) }
                        }
                    }
                }
                .onChange(of: model.currentScene, initial: true) {
                    // show the scene on screen in its film's drawer, selected
                    if let f = model.outputFilm { expanded.insert(f) }
                    if let s = model.currentScene, !selected.contains(.scene(s)) { selected = [.scene(s)] }
                }
                .background(GapFeedback())
                .onChange(of: expanded, initial: true) { library.requestSceneThumbs(scansShown) }
                .onChange(of: library.organiserVersion) { library.requestSceneThumbs(scansShown) }
                Divider()
                LibraryFooter(model: model)
            }
        }
    }
}

/// One scene in a film's drawer: picture, place in the film, where it comes from.
struct SceneRow: View {
    let model: FilmModel
    let scene: SceneID
    let number: Int
    let home: String

    var body: some View {
        let info = model.sceneInfo(scene)
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal")
                .font(.caption).foregroundStyle(.tertiary)
                .help("Drag to move the scene; ⌘-click to move several")
            SceneThumb(model: model, scene: scene)
                .frame(width: 64)
                .opacity(info.removed ? 0.35 : 1)
            VStack(alignment: .leading, spacing: 1) {
                Text("Scene \(number)").strikethrough(info.removed)
                    .foregroundStyle(info.removed ? .secondary : .primary)
                if scene.film != home {
                    Text("from \(scene.film)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if info.removed {
                    Text("blank film, left out").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 2)
            if info.adjusted { Image(systemName: "slider.horizontal.3").foregroundStyle(.secondary).help("adjusted") }
            if info.flagged { Image(systemName: "flag.fill").foregroundStyle(.orange) }
            Text(info.duration).font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}

/// A scene's picture: live for the open film, from the library's cache for the others.
struct SceneThumb: View {
    let model: FilmModel
    let scene: SceneID

    var body: some View {
        Group {
            if let img = model.thumbnail(scene) {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
            } else {
                Rectangle().fill(.quaternary).aspectRatio(4 / 3, contentMode: .fit)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
    }
}

struct FilmRow: View {
    let item: Library.Item
    let status: Library.Status
    let scenes: Int
    let flagged: Int
    let paused: Bool
    let picture: NSImage?

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if let picture {
                    Image(nsImage: picture).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .frame(width: 56, height: 42)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            details
        }
    }

    var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(item.name).lineLimit(2)
                Spacer(minLength: 4)
                if flagged > 0 {
                    Label("\(flagged)", systemImage: "flag.fill").labelStyle(.titleAndIcon)
                        .font(.caption).foregroundStyle(.orange)
                        .help("\(flagged) of \(scenes) scenes to review")
                }
            }
            switch status {
            case .waiting:
                Text(paused ? "Not analysed (paused)" : "Waiting for analysis").font(.caption).foregroundStyle(.secondary)
            case .analysing(let f):
                HStack(spacing: 6) {
                    ProgressView(value: f).controlSize(.small)
                    Text("\(Int(f * 100))%").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            case .ready:
                Text("\(scenes) scenes · not exported").font(.caption).foregroundStyle(.secondary)
            case .exported:
                Label("Exported", systemImage: "checkmark.circle").font(.caption).foregroundStyle(.green)
            case .changed:
                Label("Changed since export", systemImage: "arrow.triangle.2.circlepath").font(.caption).foregroundStyle(.blue)
            case .empty:
                Text("All scenes moved to other films").font(.caption).foregroundStyle(.secondary)
            case .failed(let msg):
                Text("Failed: \(msg)").font(.caption).foregroundStyle(.red).lineLimit(2).help(msg)
            }
        }
        .padding(.vertical, 2)
    }
}

struct LibraryFooter: View {
    let model: FilmModel
    var library: Library { model.library }
    @State private var showOptions = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let analysing = library.items.filter { if case .analysing = $0.progress { true } else { false } }.count
            let waiting = library.items.filter { $0.progress == .waiting }.count
            if analysing + waiting > 0 {
                HStack {
                    Text(library.paused ? "\(waiting) films to analyse (paused)" : "Analysing · \(waiting) waiting")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(library.paused ? "Resume" : "Pause") { library.paused.toggle() }
                        .controlSize(.small)
                }
            }
            if let b = library.batchProgress {
                HStack {
                    ProgressView(value: (Double(b.film - 1) + b.fraction) / Double(b.of)).controlSize(.small)
                    Text("\(b.film)/\(b.of)").font(.caption).monospacedDigit()
                    Button("Stop") { library.cancelExport() }.controlSize(.small)
                }
            } else {
                HStack {
                    Button("Export \(library.toExport.count) Films") { library.exportAll(preset: model.exportPreset, rate: model.exportRate) }
                        .disabled(library.toExport.isEmpty)
                        .help("Exports every analysed film that is not exported yet or changed since, next to its plan")
                    Button("Options", systemImage: "gearshape") { showOptions.toggle() }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .popover(isPresented: $showOptions) { ExportOptions(model: model) }
                }
            }
            if let m = library.batchMessage {
                Text(m).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
        }
        .padding(8)
    }
}

@MainActor
func chooseLibraryFolder(_ library: Library) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.message = "Choose the folder with your scanned films"
    panel.prompt = "Choose"
    if panel.runModal() == .OK, let url = panel.url { library.setRoot(url) }
}

/// The list's rows move apart to make room for a dragged scene (as Preview's page
/// thumbnails do) instead of showing an insertion line.
struct GapFeedback: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { apply(from: v) }
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {
        DispatchQueue.main.async { apply(from: v) }
    }

    private func apply(from v: NSView) {
        // the list is the table view next to (or above) this background view
        var node: NSView? = v
        while let n = node {
            if let t = find(in: n) {
                if t.draggingDestinationFeedbackStyle != .gap { t.draggingDestinationFeedbackStyle = .gap }
                return
            }
            node = n.superview
        }
    }

    private func find(in v: NSView) -> NSTableView? {
        if let t = v as? NSTableView { return t }
        for s in v.subviews { if let t = find(in: s) { return t } }
        return nil
    }
}
