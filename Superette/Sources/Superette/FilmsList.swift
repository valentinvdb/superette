import AppKit
import UniformTypeIdentifiers
import SuperetteEngine
import SwiftUI

/// The archive: one line per film with its state; filters; background
/// analysis and batch export.
enum SidebarSelection: Hashable {
    case film(String)
    /// A scene as listed in a film (a copy is listed in two).
    case scene(SceneID, in: String)
}

extension SceneID {
    /// What a scene row carries when dragged: the scene, and the film it is listed in.
    func dragText(from listed: String) -> String { "superette-scene\t\(film)\t\(start)\t\(listed)" }

    /// Several dragged scenes: one per line.
    static func dragged(_ items: [String]) -> [SceneID] { draggedFrom(items).map(\.0) }

    /// Dragged scenes, each with the film it was listed in.
    static func draggedFrom(_ items: [String]) -> [(SceneID, String?)] {
        items.flatMap { $0.split(separator: "\n").compactMap { line -> (SceneID, String?)? in
            let p = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard p.count >= 3, p[0] == "superette-scene", let s = Int(p[2]) else { return nil }
            return (SceneID(film: String(p[1]), start: s), p.count > 3 ? String(p[3]) : nil)
        } }
    }

    /// Where each dragged scene was listed (for `moveScenes`).
    static func listedIn(_ items: [String]) -> [SceneID: String] {
        Dictionary(draggedFrom(items).compactMap { s, f in f.map { (s, $0) } }, uniquingKeysWith: { a, _ in a })
    }
}

struct FilmsList: View {
    let model: FilmModel
    var library: Library { model.library }
    @State private var expanded = Set<String>()
    /// Years whose films are hidden (0: no year), kept between launches.
    @State private var closedYears = Set(UserDefaults.standard.array(forKey: "closedYears") as? [Int] ?? [])
    /// The rows selected: ⌘-click and ⇧-click add scenes, to move several at once.
    @State private var selected = Set<SidebarSelection>()

    /// The table's selection changed: keep it, and show the row just clicked (or the only one).
    func select(_ new: Set<SidebarSelection>, shown: SidebarSelection?) {
        selected = new
        switch shown {
        case .film(let name)?: if name != model.outputFilm { model.openFilm(name) }
        case .scene(let s, let film)?: if s != model.currentScene || film != model.outputFilm { model.open(scene: s, in: film) }
        case nil: break
        }
    }

    /// The lines of the table: the years, each film, and the scenes of open drawers.
    var rows: [SidebarRow] {
        let o = model.organiser()
        var out: [SidebarRow] = []
        let years = model.filmsByYear
        for (year, films) in years {
            // no headings when no film has a year
            if years.count > 1 || year != nil {
                let open = !closedYears.contains(year ?? 0)
                out.append(.year(year, films: films.count, open: open))
                if !open { continue }
            }
            for it in films {
                out.append(.film(it.name))
                guard expanded.contains(it.name) else { continue }
                for s in o.sequence(of: it.name) { out.append(.scene(s, home: it.name, number: model.sceneNumber(s))) }
            }
        }
        return out
    }

    func setYear(_ year: Int?, open: Bool) {
        guard closedYears.contains(year ?? 0) == open else { return }
        if open { closedYears.remove(year ?? 0) } else { closedYears.insert(year ?? 0) }
        UserDefaults.standard.set(closedYears.sorted(), forKey: "closedYears")
    }

    /// The film on screen and its year: when either changes, the year opens (not at each scene:
    /// a year closed while its film plays stays closed).
    struct FilmShown: Equatable {
        var name: String
        var year: Int?
    }

    var filmShown: FilmShown? { model.outputFilm.map { FilmShown(name: $0, year: model.organiser().year(of: $0)) } }

    func expandedBinding(_ name: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(name) }, set: { if $0 { expanded.insert(name) } else { expanded.remove(name) } })
    }

    /// Scans whose scene pictures the open drawers show (other than the open film's, which has live ones).
    var scansShown: [String] {
        let o = model.organiser()
        return Array(Set(expanded.flatMap { o.sequence(of: $0).map(\.film) })).filter { $0 != model.openName }
    }

    /// `copy`: ⌥ held, copies go there (the scenes stay where they are).
    func drop(_ scenes: [SceneID], from: [SceneID: String], into film: String, before: SceneID?, copy: Bool) -> Bool {
        let scenes = scenes.filter { $0 != before }
        guard !scenes.isEmpty else { return false }
        if copy { model.copyScenes(scenes, to: film, before: before) } else { model.moveScenes(scenes, to: film, before: before, from: from) }
        expanded.insert(film)
        return true
    }

    /// Right-click menu of a row (`selection`: what it acts on).
    func menu(for row: SidebarRow, selection: Set<SidebarSelection>) -> [MenuEntry] {
        let others = { (film: String) in library.items.filter { $0.outline != nil && $0.name != film } }
        switch row {
        case .year: return []
        case .scene(let s, let film, _):
            let o = model.organiser()
            let seq = o.sequence(of: film)
            // the selected rows, in the list's order, with the film each is listed in
            var picked = model.filmsByYear.flatMap(\.films).flatMap { it in o.sequence(of: it.name).map { ($0, it.name) } }
                .filter { selection.contains(.scene($0.0, in: $0.1)) }
            if picked.isEmpty { picked = [(s, film)] }
            var scenes: [SceneID] = []
            for (x, _) in picked where !scenes.contains(x) { scenes.append(x) }
            let from = Dictionary(picked.map { ($0.0, $0.1) }, uniquingKeysWith: { a, _ in a })
            let isCopy = o.owner(of: s) != film
            var m: [MenuEntry] = []
            let allOut = scenes.allSatisfy(model.isLeftOut)
            let what = scenes.count > 1 ? "\(scenes.count) Scenes" : "Scene"
            m.append(.action(allOut ? "Bring Back \(what)" : "Leave Out \(what)") { model.setLeftOut(!allOut, scenes: scenes) })
            if scenes.contains(where: model.isFlagged) {
                m.append(.action("Mark \(what) as Checked") { model.setChecked(true, scenes: scenes) })
            } else if scenes.contains(where: model.isChecked) {
                m.append(.action("Flag \(what) Again") { model.setChecked(false, scenes: scenes) })
            }
            m.append(.separator)
            if scenes.count > 1 {
                let ok = model.joinable(scenes) != nil
                m.append(.action(ok ? "Join \(scenes.count) Scenes into One" : "Join Scenes (only scenes next to each other in the open scan)",
                                 enabled: ok) { model.joinScenes(scenes) })
            } else if s.film == model.openName, let plan = model.plan, let k = plan.scenes.firstIndex(where: { $0.start == s.start }) {
                m.append(.action("Join with Previous Scene", enabled: model.canJoin(k)) { model.joinWithPrevious(k) })
                if k + 1 < plan.scenes.count {
                    let next = SceneID(film: s.film, start: plan.scenes[k + 1].start)
                    m.append(.action("Join with Next Scene", enabled: model.canJoin(k + 1)) { model.joinScenes([s, next]) })
                }
            }
            m.append(.separator)
            if let i = seq.firstIndex(of: s), scenes.count == 1 {
                m.append(.action("Move Up", enabled: i > 0) { model.moveScenes([s], to: film, before: seq[i - 1], from: from) })
                m.append(.action("Move Down", enabled: i + 1 < seq.count) {
                    model.moveScenes([s], to: film, before: i + 2 < seq.count ? seq[i + 2] : nil, from: from)
                })
            }
            let titled = { (name: String) in model.title(of: name).isEmpty ? name : model.title(of: name) }
            m.append(.submenu(scenes.count > 1 ? "Move \(scenes.count) Scenes to Film" : "Move to Film", [
                .action("New Film…") {
                    if let n = model.newFilm(title: model.untitledFilm(), scenes: scenes, from: from) { expanded.insert(n) }
                },
                .separator,
            ] + others(film).map { other in
                .action(titled(other.name)) {
                    model.moveScenes(scenes, to: other.name, from: from)
                    expanded.insert(other.name)
                }
            }))
            // copies: the scenes stay here and play there too (not in a film they already belong to)
            m.append(.submenu(scenes.count > 1 ? "Copy \(scenes.count) Scenes to Film" : "Copy to Film", [
                .action("New Film…") {
                    if let n = model.newFilm(title: model.untitledFilm(), scenes: scenes, copy: true) { expanded.insert(n) }
                },
                .separator,
            ] + others(film).filter { other in !scenes.allSatisfy { o.owner(of: $0) == other.name } }.map { other in
                .action(titled(other.name)) {
                    model.copyScenes(scenes, to: other.name)
                    expanded.insert(other.name)
                }
            }))
            m.append(.action("New Film from \(what)") {
                if let n = model.newFilm(title: model.untitledFilm(), scenes: scenes, from: from) { expanded.insert(n) }
            })
            if scenes.count == 1, let i = seq.firstIndex(of: s), i > 0 {
                m.append(.action("Split Film Here") {
                    model.splitFilm(at: s, in: film)
                    if let n = model.renameRequest { expanded.insert(n) }
                })
            }
            if scenes.count == 1 {
                if isCopy {
                    m.append(.separator)
                    m.append(.action("Remove Copy from This Film") { model.removeCopy(s, from: film) })
                } else if s.film != film {
                    m.append(.action("Back to \(s.film)") { model.sendHome(s) })
                }
            }
            return m
        case .film(let name):
            guard let it = library.item(named: name) else { return [] }
            var m: [MenuEntry] = []
            if it.outline != nil {
                let done = model.isReviewed(name)
                m.append(.action(done ? "Mark as Not Reviewed" : "Mark as Reviewed") { model.setReviewed(!done, film: name) })
                m.append(.separator)
            }
            if it.files.isCollection {
                let o = model.organiser()
                let n = o.sequence(of: name).filter { o.owner(of: $0) == name }.count
                m.append(.action(n == 0 ? "Delete Film" : "Delete Film (\(n) scenes go back to their scans)") { model.deleteFilm(name) })
            } else {
                m.append(.action("Show Scan in Finder") { NSWorkspace.shared.activateFileViewerSelecting([it.files.scan]) })
            }
            if library.status(it) == .exported || library.status(it) == .changed {
                m.append(.action("Show Export in Finder") {
                    if let u = library.lastExport(it) { NSWorkspace.shared.activateFileViewerSelecting([u]) }
                })
            }
            if it.outline != nil, !model.organiser().sequence(of: name).isEmpty {
                m.append(.separator)
                m.append(.submenu("Add All Scenes to Film", others(name).map { other in
                    .action(other.name) {
                        model.mergeFilm(name, into: other.name)
                        expanded.insert(other.name)
                    }
                }))
            }
            return m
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
                        Text(f == .review && library.reviewCount > 0 ? "To review (\(library.reviewCount))" : f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(8)
                SidebarTable(model: model, rows: rows, selected: selected, expanded: expanded,
                             setSelected: { sel, shown in select(sel, shown: shown) },
                             toggle: { name in if expanded.contains(name) { expanded.remove(name) } else { expanded.insert(name) } },
                             toggleYear: { setYear($0, open: closedYears.contains($0 ?? 0)) },
                             menu: { row, sel in menu(for: row, selection: sel) },
                             drop: { scenes, from, film, before, copy in drop(scenes, from: from, into: film, before: before, copy: copy) },
                             leaveOut: { model.toggleLeftOut($0) },
                             editRequest: model.renameRequest.map { .film($0) },
                             editStarted: { model.renameRequest = nil })
                .onChange(of: model.currentScene, initial: true) {
                    // show the scene on screen in its film's drawer, selected
                    if let f = model.outputFilm { expanded.insert(f) }
                    if let s = model.currentScene {
                        let row = SidebarSelection.scene(s, in: model.outputFilm ?? s.film)
                        if !selected.contains(row) { selected = [row] }
                    }
                }
                .onChange(of: filmShown, initial: true) { if let f = filmShown { setYear(f.year, open: true) } }
                .onChange(of: model.renameRequest) {  // a new film, to be named in the list
                    if let n = model.renameRequest { setYear(model.organiser().year(of: n), open: true) }
                }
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
                .help("Drag to move the scene, ⌥-drag to copy it; ⌘-click to pick several")
            SceneThumb(model: model, scene: scene)
                .frame(width: 64)
                .opacity(info.removed ? 0.35 : 1)
            VStack(alignment: .leading, spacing: 1) {
                let name = model.sceneName(scene)
                Text(name.isEmpty ? "Scene \(number)" : name).lineLimit(1).strikethrough(info.removed)
                    .foregroundStyle(info.removed ? .secondary : .primary)
                    .opacity(model.editingName == .scene(scene, in: home) ? 0 : 1)
                    .sidebarTitle()
                let copy = model.isCopy(scene, in: home)
                let notes = [name.isEmpty ? nil : "Scene \(number)",
                             copy ? "copy" : nil,
                             scene.film != home ? "from \(scene.film)" : nil,
                             info.removed ? (model.isBlank(scene) ? "blank film, left out" : "left out") : nil].compactMap { $0 }
                if !notes.isEmpty {
                    Text(notes.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 2)
            if model.isCopy(scene, in: home) {
                Image(systemName: "square.on.square").foregroundStyle(.secondary)
                    .help("A copy: the scene belongs to \(model.organiser().owner(of: scene)) and plays here too. Its name, colour and steadiness are the same in both films.")
            }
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
    var title = ""
    let status: Library.Status
    let scenes: Int
    let flagged: Int
    let paused: Bool
    let picture: NSImage?
    /// Marked as looked through; nil before the film is analysed (nothing to review yet).
    var reviewed: Bool? = nil
    /// Its name is being typed in (the text field covers it).
    var editing = false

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
            .overlay(alignment: .topLeading) {
                // like unread mail: a dot until the film is marked reviewed, then a green tick
                if reviewed == true {
                    Image(systemName: "checkmark.circle.fill")
                        .symbolRenderingMode(.palette).foregroundStyle(.white, .green)
                        .font(.system(size: 14)).offset(x: -5, y: -5)
                        .help("Reviewed")
                } else if reviewed == false {
                    Circle().fill(Color.accentColor).frame(width: 9, height: 9)
                        .overlay(Circle().stroke(.background, lineWidth: 1.5))
                        .offset(x: -4, y: -4)
                        .help("Not reviewed yet (⇧⌘R marks it)")
                }
            }
            details
        }
    }

    var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                VStack(alignment: .leading, spacing: 0) {
                    Text(title.isEmpty ? item.name : title).lineLimit(2).opacity(editing ? 0 : 1).sidebarTitle()
                    if item.files.isCollection {
                        Text("Made of scenes from the scans").font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    } else if !title.isEmpty {
                        Text(item.name).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                    }
                }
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
