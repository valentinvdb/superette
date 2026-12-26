import AppKit
import SuperetteEngine
import SwiftUI

/// The archive: every film, by year, with its state; search, filters, background analysis and batch export.
struct LibraryView: View {
    let model: FilmModel
    var library: Library { model.library }
    @State private var selected: String?
    @State private var query = ""
    /// Years whose films are hidden (0: no year), kept between launches.
    @State private var closedYears = Set(UserDefaults.standard.array(forKey: "closedYears") as? [Int] ?? [])
    @State private var renaming: String?
    /// The emptied film clicked last: it stays selected while the film with its scenes shows.
    @State private var clickedEmptied: String?
    @FocusState private var listFocused: Bool

    var body: some View {
        @Bindable var lib = model.library
        if library.root == nil {
            ContentUnavailableView {
                Label("Your films", systemImage: "film.stack")
            } description: {
                Text("Choose the folder with your scans. Every film is analysed in the background; scans are never changed.")
            } actions: {
                Button("Choose Folder…") { chooseLibraryFolder(library) }
            }
        } else {
            let emptied = model.emptiedFilms
            let years = model.filmsByYear.compactMap { g -> (year: Int?, films: [Library.Item])? in
                let f = query.isEmpty ? g.films : g.films.filter { f in
                    // an emptied film is found with the film it is listed under
                    model.matches(f.name, query) || emptied[f.name]?.contains { model.matches($0.name, query) } == true
                }
                return f.isEmpty ? nil : (g.year, f)
            }
            ScrollViewReader { proxy in
                List(selection: $selected) {
                    ForEach(years, id: \.year) { year, films in
                        // a search shows all it finds
                        let open = !query.isEmpty || !closedYears.contains(year ?? 0)
                        Section {
                            if open {
                                ForEach(films, id: \.name) { it in
                                    FilmRow(model: model, item: it, renaming: $renaming).tag(it.name)
                                    let inside = library.filter == .all ? emptied[it.name] ?? [] : []
                                    ForEach(inside, id: \.name) { e in
                                        EmptiedRow(model: model, item: e, host: it.name, last: e.name == inside.last?.name, renaming: $renaming).tag(e.name)
                                    }
                                }
                            }
                        } header: {
                            // no headings when no film has a year
                            if years.count > 1 || year != nil {
                                YearHeader(year: year, films: films.count, open: open) { setYear(year, open: !open) }
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .focused($listFocused)
                .contextMenu(forSelectionType: String.self) { names in
                    if let n = names.first { FilmMenu(model: model, name: n, rename: { renaming = n }) }
                } primaryAction: { names in  // double-click
                    if let n = names.first, library.item(named: n)?.outline != nil { renaming = n }
                }
                .onKeyPress(.return) {
                    guard let s = selected, renaming == nil, library.item(named: s)?.outline != nil else { return .ignored }
                    renaming = s
                    return .handled
                }
                .overlay {
                    if years.isEmpty {
                        if !query.isEmpty { ContentUnavailableView.search(text: query) }
                        else if library.filter == .review { ContentUnavailableView("Every film is reviewed", systemImage: "checkmark.circle") }
                        else if library.filter == .notExported { ContentUnavailableView("Every film is exported", systemImage: "checkmark.circle") }
                    }
                }
                .onChange(of: selected) {
                    guard let s = selected, s != model.outputFilm else { return }
                    if model.organiser().hosts(of: s).isEmpty {
                        model.openFilm(s)
                    } else {
                        clickedEmptied = s
                        model.showMoved(s)
                    }
                }
                .onChange(of: shown, initial: true) {
                    guard let f = shown else { return }
                    let keep = selected != nil && selected == clickedEmptied && model.organiser().hosts(of: selected!).first == f.name
                    if !keep { selected = f.name }
                    model.filmShown(f.name)
                    setYear(f.year, open: true)
                    proxy.scrollTo(f.name)
                }
                .onChange(of: model.renameRequest) {  // a new film, to be named in the list
                    guard let n = model.renameRequest else { return }
                    model.renameRequest = nil
                    setYear(model.organiser().year(of: n), open: true)
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(150))  // once its row is there
                        proxy.scrollTo(n)
                        renaming = n
                    }
                }
            }
            .edgeBar(.top) {
                Picker("Show", selection: $lib.filter) {
                    ForEach(Library.Filter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .padding(.horizontal, 10).padding(.bottom, 10)
            }
            .searchable(text: $query, placement: .sidebar, prompt: "Search films")
            .edgeBar(.bottom) { LibraryFooter(model: model) }
        }
    }

    /// The film on screen and its year: when either changes, the year opens (not at each scene:
    /// a year closed while its film plays stays closed).
    struct FilmShown: Equatable {
        var name: String
        var year: Int?
    }

    var shown: FilmShown? { model.outputFilm.map { FilmShown(name: $0, year: model.organiser().year(of: $0)) } }

    func setYear(_ year: Int?, open: Bool) {
        guard closedYears.contains(year ?? 0) == open else { return }
        if open { closedYears.remove(year ?? 0) } else { closedYears.insert(year ?? 0) }
        UserDefaults.standard.set(closedYears.sorted(), forKey: "closedYears")
    }
}

/// A year, above its films: a click hides or shows them.
struct YearHeader: View {
    let year: Int?
    let films: Int
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                    .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 10)
                    .foregroundStyle(.secondary)
                Text(year.map(String.init) ?? "No year").font(.headline).foregroundStyle(.primary)
                Spacer()
                Text(films == 1 ? "1 film" : "\(films) films").font(.caption).foregroundStyle(.secondary)
            }
            .monospacedDigit()
            .padding(.trailing, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(year.map(String.init) ?? "No year"), \(films) films")
        .accessibilityValue(open ? "expanded" : "collapsed")
    }
}

struct FilmRow: View {
    let model: FilmModel
    let item: Library.Item
    @Binding var renaming: String?
    @State private var targeted = false
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        let library = model.library
        let o = model.organiser()
        let scenes = o.sequence(of: item.name)
        let flagged = scenes.filter(model.isFlagged).count
        let status = library.status(item)
        // like unread mail: a dot until the film is marked reviewed, then a tick
        let reviewed: Bool? = item.outline == nil || scenes.isEmpty ? nil : model.isReviewed(item.name)
        HStack(spacing: 10) {
            Group {
                if let img = library.thumbnails[item.name] ?? scenes.first.flatMap(model.thumbnail) {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .frame(width: 60, height: 42)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                FilmName(model: model, name: item.name, renaming: $renaming)
                Text(details(scenes.count)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                state(status)
            }
            Spacer(minLength: 0)
            if flagged > 0, reviewed != true {
                Label("\(flagged)", systemImage: "flag.fill").labelStyle(TightLabel())
                    .font(.caption).monospacedDigit()
                    .foregroundStyle(prominence == .increased ? .white : Color.review)  // on the selection's blue
                    .help("\(flagged) of \(scenes.count) scenes to review")
                    .accessibilityLabel("\(flagged) scenes to review")
            } else if reviewed == true {
                Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(.secondary)
                    .help("Reviewed").accessibilityLabel("Reviewed")
            } else if reviewed == false {
                Circle().fill(prominence == .increased ? AnyShapeStyle(.white) : AnyShapeStyle(.tint)).frame(width: 7, height: 7)
                    .help("Not reviewed yet (⇧⌘R marks it)").accessibilityLabel("Not reviewed yet")
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .background { if targeted { RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 2).padding(-3) } }
        .onDrop(of: [.plainText], isTargeted: $targeted) { _ in
            item.outline != nil && model.dropDragged(on: item.name, copy: NSEvent.modifierFlags.contains(.option))
        }
        .help(item.files.isCollection ? "Made of scenes from the scans" : item.files.scan.lastPathComponent)
    }

    func details(_ scenes: Int) -> String {
        [model.dateText(item.name), item.outline == nil ? nil : scenes == 1 ? "1 scene" : "\(scenes) scenes"]
            .compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder func state(_ s: Library.Status) -> some View {
        Group {
            switch s {
            case .waiting: Text(model.library.paused ? "Not analysed (paused)" : "Waiting for analysis").foregroundStyle(.secondary)
            case .analysing(let f):
                ProgressView(value: f).controlSize(.small).accessibilityLabel("Analysing")
            case .ready: EmptyView()
            case .exported: Text("Exported").foregroundStyle(.tertiary)
            case .changed: Text("Changed since export").foregroundStyle(.secondary)
            case .empty: Text("No scenes").foregroundStyle(.secondary)
            case .failed(let msg): Text("Failed: \(msg)").foregroundStyle(.red).lineLimit(2).help(msg)
            }
        }
        .font(.caption)
    }
}

/// A film's title in the list, or the field to type another.
struct FilmName: View {
    let model: FilmModel
    let name: String
    @Binding var renaming: String?
    @State private var text = ""
    @FocusState private var typing: Bool

    var body: some View {
        if renaming == name {
            TextField("Name", text: $text, prompt: Text(model.automaticTitle(name)))
                .textFieldStyle(.roundedBorder)
                .focused($typing)
                .onSubmit { finish() }
                .onExitCommand { renaming = nil }
                .onChange(of: typing) { if !typing { finish() } }
                .onAppear {
                    text = model.displayTitle(name)
                    typing = true
                }
        } else {
            Text(model.displayTitle(name)).lineLimit(1)
        }
    }

    func finish() {
        guard renaming == name else { return }
        renaming = nil
        let new = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard new != model.displayTitle(name) else { return }
        // what the file name says anyway: no name of its own
        model.rename(name, to: new == model.automaticTitle(name) ? "" : new)
    }
}

/// A film whose scenes all went to another one: smaller, hanging from the film that has them.
struct EmptiedRow: View {
    let model: FilmModel
    let item: Library.Item
    let host: String
    /// The line goes on to the next one unless this is the last.
    let last: Bool
    @Binding var renaming: String?
    @State private var targeted = false

    var body: some View {
        let o = model.organiser()
        let all = o.films[item.name]?.starts.count ?? 0
        let here = o.sequence(of: host).filter { $0.film == item.name }.count
        let others = o.hosts(of: item.name).dropFirst().map(model.displayTitle)
        let place = others.isEmpty ? (all == 1 ? "1 scene, in this film" : "\(all) scenes, in this film")
            : "\(here) of \(all) scenes, others in \(others.formatted())"
        HStack(spacing: 8) {
            Connector(last: last)
                .stroke(.tertiary, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .frame(width: 18)
                .padding(.leading, 20)
                .accessibilityHidden(true)
            Group {
                if let img = model.library.thumbnails[item.name] {
                    Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Rectangle().fill(.quaternary)
                }
            }
            .frame(width: 34, height: 24)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .opacity(0.8)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                FilmName(model: model, name: item.name, renaming: $renaming).font(.callout)
                Text(place).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .frame(height: 30)
        .contentShape(Rectangle())
        .background { if targeted { RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 2).padding(-3) } }
        .onDrop(of: [.plainText], isTargeted: $targeted) { _ in
            model.dropDragged(on: item.name, copy: NSEvent.modifierFlags.contains(.option))
        }
        .help("\(item.files.scan.lastPathComponent)\nAll its scenes are in \(([model.displayTitle(host)] + others).formatted()). Click to see them there.")
        .accessibilityElement(children: .combine)
    }

    /// An L from the picture above to this row, or a T when more follow.
    struct Connector: Shape {
        let last: Bool
        /// Rows have a gap between them; the line crosses it.
        static let gap: CGFloat = 9

        func path(in r: CGRect) -> Path {
            var p = Path()
            let bend: CGFloat = 5
            p.move(to: CGPoint(x: r.minX, y: r.minY - Self.gap + 2))
            p.addLine(to: CGPoint(x: r.minX, y: r.midY - bend))
            p.addQuadCurve(to: CGPoint(x: r.minX + bend, y: r.midY), control: CGPoint(x: r.minX, y: r.midY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.midY))
            if !last {
                p.move(to: CGPoint(x: r.minX, y: r.midY - bend))
                p.addLine(to: CGPoint(x: r.minX, y: r.maxY + Self.gap))
            }
            return p
        }
    }
}

extension View {
    /// Controls above or below a list, which scrolls away under them.
    @ViewBuilder func edgeBar<C: View>(_ edge: VerticalEdge, @ViewBuilder content: () -> C) -> some View {
        if #available(macOS 26, *) {
            safeAreaBar(edge: edge, spacing: 0, content: content).scrollEdgeEffectStyle(.hard, for: edge == .top ? .top : .bottom)
        } else {
            safeAreaInset(edge: edge, spacing: 0) { content().background(.bar) }
        }
    }
}

struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
            configuration.title
        }
    }
}

/// A film's right-click menu.
struct FilmMenu: View {
    let model: FilmModel
    let name: String
    let rename: () -> Void

    var body: some View {
        let library = model.library
        if let it = library.item(named: name) {
            let status = library.status(it)
            if it.outline != nil {
                Button("Rename…", action: rename)
                if status != .empty {
                    let done = model.isReviewed(name)
                    Button(done ? "Mark as Not Reviewed" : "Mark as Reviewed") { model.setReviewed(!done, film: name) }
                }
                Divider()
            }
            if !it.files.isCollection {
                Button("Show Scan in Finder") { NSWorkspace.shared.activateFileViewerSelecting([it.files.scan]) }
            }
            if status == .exported || status == .changed {
                Button("Show Export in Finder") {
                    if let u = library.lastExport(it) { NSWorkspace.shared.activateFileViewerSelecting([u]) }
                }
            }
            if !model.organiser().hosts(of: name).isEmpty {
                Button("Bring Its Scenes Back") { model.bringBack(name) }
            }
            if it.outline != nil, !model.organiser().sequence(of: name).isEmpty {
                Menu("Add All Scenes to Film") {
                    ForEach(model.otherFilms(name)) { other in
                        Button(model.displayTitle(other.name)) { model.mergeFilm(name, into: other.name) }
                    }
                }
            }
            if it.files.isCollection {
                let o = model.organiser()
                let n = o.sequence(of: name).filter { o.owner(of: $0) == name }.count
                Divider()
                Button(n == 0 ? "Delete Film" : "Delete Film (\(n) scenes go back to their scans)", role: .destructive) { model.deleteFilm(name) }
            }
        }
    }
}

extension FilmModel {
    /// The analysed films scenes can go to, other than `name`.
    func otherFilms(_ name: String) -> [Library.Item] { library.items.filter { $0.outline != nil && $0.name != name } }
}

/// Analysis under way and the export of all films, apart from the toolbar's export of the one on screen.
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
                    Button(library.paused ? "Resume" : "Pause") { library.paused.toggle() }.controlSize(.small)
                }
            }
            if let b = library.batchProgress {
                HStack {
                    ProgressView(value: (Double(b.film - 1) + b.fraction) / Double(b.of)).controlSize(.small)
                    Text("\(b.film) of \(b.of)").font(.caption).monospacedDigit()
                    Button("Stop") { library.cancelExport() }.controlSize(.small)
                }
            } else {
                let n = library.toExport.count
                HStack {
                    Button(n == 0 ? "All films exported" : "Export all \(n) not exported") {
                        library.exportAll(preset: model.exportPreset, rate: model.exportRate)
                    }
                    .disabled(n == 0)
                    .help("Exports every analysed film that is not exported yet or changed since, next to its plan")
                    Spacer()
                    Button("Export options", systemImage: "gearshape") { showOptions.toggle() }
                        .labelStyle(.iconOnly)
                        .popover(isPresented: $showOptions) { ExportOptions(model: model) }
                }
                .buttonStyle(.borderless).font(.callout)
            }
            if let m = library.batchMessage {
                Text(m).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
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
