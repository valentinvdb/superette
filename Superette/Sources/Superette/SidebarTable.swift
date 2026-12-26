import AppKit
import SuperetteEngine
import SwiftUI

/// One line of the sidebar: a year above its films, a film, or one of its scenes when its drawer is open.
enum SidebarRow: Hashable {
    /// nil: the films without a year.
    case year(Int?, films: Int, open: Bool)
    case film(String)
    case scene(SceneID, home: String, number: Int)

    /// nil for a year, which can't be selected.
    var selection: SidebarSelection? {
        switch self {
        case .year: nil
        case .film(let n): .film(n)
        case .scene(let s, let home, _): .scene(s, in: home)
        }
    }

    var film: String? {
        switch self {
        case .year: nil
        case .film(let n): n
        case .scene(_, let home, _): home
        }
    }
}

/// A context-menu entry for a row.
enum MenuEntry {
    case action(String, enabled: Bool = true, () -> Void)
    case submenu(String, [MenuEntry])
    case separator
}

/// The films and their scene drawers, in an AppKit table: dragging scenes makes
/// room for them (the rows move apart, as Preview's page thumbnails do), several
/// selected scenes drag together, and scenes can be dropped into another film.
struct SidebarTable: NSViewRepresentable {
    let model: FilmModel
    let rows: [SidebarRow]
    let selected: Set<SidebarSelection>
    let expanded: Set<String>
    var setSelected: (Set<SidebarSelection>, SidebarSelection?) -> Void
    var toggle: (String) -> Void
    var toggleYear: (Int?) -> Void
    var menu: (SidebarRow, Set<SidebarSelection>) -> [MenuEntry]
    /// Scenes dropped: where each was listed, the film they go to, before which scene, and whether as copies (⌥).
    var drop: ([SceneID], [SceneID: String], String, SceneID?, Bool) -> Bool
    var leaveOut: ([SceneID]) -> Void = { _ in }
    /// A row to start renaming as soon as it is shown (a new film).
    var editRequest: SidebarRow? = nil
    var editStarted: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let table = SidebarTableView()
        let column = NSTableColumn(identifier: .init("main"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .sourceList
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.registerForDraggedTypes([.string])
        table.setDraggingSourceOperationMask([.move, .copy], forLocal: true)  // ⌥-drag copies
        table.draggingDestinationFeedbackStyle = .gap
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        let m = NSMenu()
        m.delegate = context.coordinator
        table.menu = m
        context.coordinator.table = table
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked)
        table.isFilm = { [weak c = context.coordinator] row in c?.isFilm(row) ?? false }
        table.isYear = { [weak c = context.coordinator] row in c?.isYear(row) ?? false }
        table.filmDoubleClicked = { [weak c = context.coordinator] row in c?.beginEditing(row) }
        table.returnPressed = { [weak c = context.coordinator] in c?.editSelection() }
        table.deletePressed = { [weak c = context.coordinator] in c?.leaveOutSelection() }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        c.update()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSTextFieldDelegate {
        var parent: SidebarTable!
        weak var table: NSTableView?
        private var rows: [SidebarRow] = []
        private var syncing = false
        private var dragging = false
        /// The year just opened or closed.
        private var toggled: Int??
        private var shownExpanded: Set<String> = []

        func update() {
            guard let table else { return }
            // while a drag is going on, the rows stay as they are (it relies on them)
            // nor while a name is being typed (the reload would take its row away)
            if !dragging, editor == nil, rows != parent.rows {
                rows = parent.rows
                table.reloadData()
                // closed from its place at the top of the list, a year would be out of view
                if let y = toggled, let i = rows.firstIndex(where: { if case .year(y, _, _) = $0 { true } else { false } }) {
                    table.scrollRowToVisible(i)
                }
                toggled = nil
            } else if parent.expanded != shownExpanded {
                for i in rows.indices { if case .film = rows[i] { refreshCell(i) } }
            }
            shownExpanded = parent.expanded
            syncSelection()
            if let want = parent.editRequest, let i = rows.firstIndex(of: want), editor == nil {
                parent.editStarted()
                DispatchQueue.main.async { [weak self] in
                    self?.table?.scrollRowToVisible(i)
                    self?.table?.layoutSubtreeIfNeeded()
                    self?.beginEditing(i)
                }
            }
        }

        private func refreshCell(_ i: Int) {
            guard let table, let v = table.view(atColumn: 0, row: i, makeIfNecessary: false) as? FilmCell else { return }
            v.expanded = rows[i].film.map(parent.expanded.contains) ?? false
        }

        private func syncSelection() {
            guard let table else { return }
            let want = IndexSet(rows.indices.filter { rows[$0].selection.map(parent.selected.contains) ?? false })
            guard want != table.selectedRowIndexes else { return }
            syncing = true
            table.selectRowIndexes(want, byExtendingSelection: false)
            syncing = false
            if want.count == 1, let i = want.first { table.scrollRowToVisible(i) }
        }

        // MARK: rows

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            switch rows[row] {
            case .year: 22
            case .film: 58
            case .scene: 48
            }
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            switch rows[row] {
            case .year(let year, let films, let open):
                let cell = YearCell()
                cell.configure(view: YearRow(year: year, films: films, open: open)) { [weak self] in
                    self?.finishEditing(commit: true)
                    self?.toggled = .some(year)
                    self?.parent.toggleYear(year)
                }
                return cell
            case .film(let name):
                let cell = FilmCell()
                cell.configure(view: FilmHeader(model: parent.model, name: name),
                               expanded: parent.expanded.contains(name)) { [weak self] in self?.parent.toggle(name) }
                return cell
            case .scene(let s, let home, let n):
                return PassThroughHostingView(row: SceneRow(model: parent.model, scene: s, number: n, home: home)
                    .padding(.leading, 22).padding(.trailing, 6))
            }
        }

        /// A year stays in view at the top while its films scroll by.
        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { isYear(row) }

        func isYear(_ row: Int) -> Bool {
            guard rows.indices.contains(row), case .year = rows[row] else { return false }
            return true
        }

        /// A film is selected only on its own (a drag over films selects nothing new), a year never:
        /// the arrow keys step over it.
        func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
            if proposed.count == 1, let i = proposed.first, isYear(i) {
                let now = tableView.selectedRowIndexes
                let step = (now.first ?? -1) < i ? 1 : -1
                var next = i + step
                while isYear(next) { next += step }
                return NSApp.currentEvent?.type == .keyDown && rows.indices.contains(next) ? [next] : now
            }
            guard proposed.count > 1 else { return proposed }
            let scenes = proposed.filteredIndexSet { i in
                guard rows.indices.contains(i), case .scene = rows[i] else { return false }
                return true
            }
            return scenes.isEmpty ? tableView.selectedRowIndexes : scenes
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !syncing, let table else { return }
            let sel = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].selection : nil })
            let clicked = table.clickedRow
            let shown: SidebarSelection? =
                clicked >= 0 && clicked < rows.count && table.selectedRowIndexes.contains(clicked) ? rows[clicked].selection
                : sel.count == 1 ? sel.first : nil
            parent.setSelected(sel, shown)
        }

        func isFilm(_ row: Int) -> Bool {
            guard rows.indices.contains(row), case .film = rows[row] else { return false }
            return true
        }

        /// Double-click on a scene: name it, in place.
        @objc func doubleClicked() {
            guard let table, rows.indices.contains(table.clickedRow), case .scene = rows[table.clickedRow] else { return }
            beginEditing(table.clickedRow)
        }

        func leaveOutSelection() {
            guard let table else { return }
            let scenes = table.selectedRowIndexes.compactMap { i -> SceneID? in
                guard rows.indices.contains(i), case .scene(let s, _, _) = rows[i] else { return nil }
                return s
            }
            parent.leaveOut(scenes)
        }

        // MARK: renaming in place

        private var editor: NSTextField?
        private var editingRow: SidebarRow?

        /// Return on one selected row: rename it (as in the Finder).
        func editSelection() {
            guard let table, table.selectedRowIndexes.count == 1, let i = table.selectedRowIndexes.first else { return }
            beginEditing(i)
        }

        /// The name shown on a row, and what it shows when the name is empty.
        private func names(_ row: SidebarRow) -> (name: String, fallback: String) {
            let m = parent.model
            switch row {
            case .year: return ("", "")
            case .film(let name): return (m.title(of: name), name)
            case .scene(let s, _, _): return (m.sceneName(s), "Scene \(m.sceneNumber(s))")
            }
        }

        /// Films get a name once analysed (it goes into their recipe).
        private func canRename(_ row: SidebarRow) -> Bool {
            switch row {
            case .year: false
            case .film(let name): parent.model.library.item(named: name)?.outline != nil
            case .scene: true
            }
        }

        /// A text field over the row's name, as in the Finder: Return or clicking
        /// elsewhere keeps the new name, Escape leaves it as it was.
        func beginEditing(_ row: Int) {
            finishEditing(commit: true)
            guard let table, rows.indices.contains(row), canRename(rows[row]),
                  let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) else { return }
            guard let host = (cell as? PassThroughHostingView) ?? (cell as? FilmCell)?.host,
                  let title = host.titleBox?.frame, title.width > 0 else { return }
            table.scrollRowToVisible(row)
            // SwiftUI measures from the top
            let top = host.isFlipped ? title : NSRect(x: title.minX, y: host.bounds.height - title.maxY, width: title.width, height: title.height)
            let line = host.convert(top, to: table)
            let rowRect = table.rect(ofRow: row)
            let height: CGFloat = 22
            let x = line.minX - 3
            let mid = min(line.midY, line.minY + 8)  // a film's name can take two lines: the first one
            let (name, fallback) = names(rows[row])
            let field = NSTextField(string: name.isEmpty ? fallback : name)
            field.placeholderString = fallback
            field.font = .systemFont(ofSize: NSFont.systemFontSize)
            field.isBordered = true
            field.isBezeled = true
            field.bezelStyle = .squareBezel
            field.drawsBackground = true
            field.backgroundColor = .textBackgroundColor
            field.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.cell?.wraps = false
            field.lineBreakMode = .byClipping
            let frame = NSRect(x: x, y: mid - height / 2, width: max(80, rowRect.maxX - 6 - x), height: height)
            field.delegate = self
            field.wantsLayer = true
            field.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
            // in the row's own view, above its content (a redrawn row can't cover it)
            let container: NSView = (cell as? FilmCell) ?? cell
            field.frame = container.convert(frame, from: table)
            container.addSubview(field)
            editor = field
            parent.model.editingName = rows[row].selection  // the row hides its name meanwhile
            editingRow = rows[row]
            table.window?.makeFirstResponder(field)
            field.currentEditor()?.selectAll(nil)
        }

        func finishEditing(commit: Bool) {
            guard let field = editor, let row = editingRow else { return }
            editor = nil
            parent.model.editingName = nil
            editingRow = nil
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if let table, table.window?.firstResponder === field.currentEditor() { table.window?.makeFirstResponder(table) }
            field.removeFromSuperview()
            DispatchQueue.main.async { [weak self] in self?.update() }  // a reload held back while typing
            guard commit else { return }
            let (name, fallback) = names(row)
            let new = text == fallback ? "" : text  // the name it shows anyway: no name of its own
            guard new != name else { return }
            switch row {
            case .year: break
            case .film(let film): parent.model.rename(film, to: new)
            case .scene(let s, _, _): parent.model.renameScene(s, to: new)
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard (obj.object as? NSTextField) === editor else { return }
            finishEditing(commit: true)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
            guard control === editor else { return false }
            if sel == #selector(NSResponder.cancelOperation(_:)) {
                finishEditing(commit: false)
                return true
            }
            return false
        }

        // MARK: drag and drop

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard case .scene(let s, let home, _) = rows[row] else { return nil }  // films don't move
            let item = NSPasteboardItem()
            item.setString(s.dragText(from: home), forType: .string)
            return item
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
            dragging = true
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            dragging = false
            DispatchQueue.main.async { self.update() }
        }

        /// The film a drop at `row` (above it) goes into: the nearest film above.
        private func film(above row: Int) -> String? {
            var i = min(row, rows.count) - 1
            while i >= 0 {
                if case .film(let n) = rows[i] { return n }
                i -= 1
            }
            return nil
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
            guard info.draggingPasteboard.string(forType: .string)?.hasPrefix("superette-scene") == true else { return [] }
            // ⌥ held: a copy
            let kind: NSDragOperation = info.draggingSourceOperationMask == .copy ? .copy : .move
            if op == .on, row < rows.count, case .film = rows[row] { return kind }  // onto a film: at its end
            // under a year: at the end of the film above the year
            var row = row
            while row > 0, isYear(row - 1) { row -= 1 }
            tableView.setDropRow(row, dropOperation: .above)
            return film(above: row) == nil ? [] : kind
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation op: NSTableView.DropOperation) -> Bool {
            let texts = (info.draggingPasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: .string) }
            let moving = SceneID.dragged(texts)
            guard !moving.isEmpty else { return false }
            let from = SceneID.listedIn(texts), copy = info.draggingSourceOperationMask == .copy
            if op == .on, row < rows.count, case .film(let name) = rows[row] {
                return parent.drop(moving, from, name, nil, copy)
            }
            guard let target = film(above: row) else { return false }
            // before the first scene from here on in the same film that is not being moved
            var before: SceneID?
            var i = row
            while i < rows.count, case .scene(let s, let home, _) = rows[i], home == target {
                if !moving.contains(s) {
                    before = s
                    break
                }
                i += 1
            }
            dragging = false
            return parent.drop(moving, from, target, before, copy)
        }

        // MARK: menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, table.clickedRow >= 0, table.clickedRow < rows.count else { return }
            let row = rows[table.clickedRow]
            // a right-click outside the selection acts on that row alone
            let sel = table.selectedRowIndexes.contains(table.clickedRow)
                ? Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].selection : nil })
                : Set([row.selection].compactMap { $0 })
            if sel.count == 1, canRename(row) {
                let i = table.clickedRow
                let title = if case .film = row { "Rename…" } else { "Rename Scene…" }
                menu.addItem(ClosureMenuItem(title: title) { [weak self] in self?.beginEditing(i) })
            }
            for e in parent.menu(row, sel) { menu.addItem(Self.item(e)) }
        }

        static func item(_ e: MenuEntry) -> NSMenuItem {
            switch e {
            case .separator:
                return .separator()
            case .action(let title, let enabled, let run):
                let it = ClosureMenuItem(title: title, run: run)
                it.isEnabled = enabled
                return it
            case .submenu(let title, let entries):
                let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let sub = NSMenu(title: title)
                for x in entries { sub.addItem(item(x)) }
                it.submenu = sub
                return it
            }
        }
    }
}

/// The table, with film lines that only take clicks: a drag that starts on a
/// film does nothing (films don't move, and it shouldn't select a run of rows).
final class SidebarTableView: NSTableView {
    var isFilm: (Int) -> Bool = { _ in false }
    var isYear: (Int) -> Bool = { _ in false }
    var filmDoubleClicked: (Int) -> Void = { _ in }
    var deletePressed: () -> Void = {}
    var returnPressed: () -> Void = {}

    override func keyDown(with e: NSEvent) {
        // ⌫ leaves the selected scenes out (or brings them back)
        if e.keyCode == 36 || e.keyCode == 76, e.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            returnPressed()
        } else if e.keyCode == 51 || e.keyCode == 117, e.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            deletePressed()
        } else {
            super.keyDown(with: e)
        }
    }

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let row = row(at: p)
        if isYear(row) { return }  // beside its line, which takes its own clicks
        // ⌘/⇧-clicks, and the drawer's triangle, work as usual
        if row < 0 || !isFilm(row) || !e.modifierFlags.intersection([.command, .shift]).isEmpty
            || superview.flatMap({ hitTest(convert(p, to: $0)) }) is NSButton {
            return super.mouseDown(with: e)
        }
        window?.makeFirstResponder(self)
        if e.clickCount >= 2 {
            filmDoubleClicked(row)
        } else if selectedRowIndexes != [row] {
            selectRowIndexes([row], byExtendingSelection: false)
        }
        // swallow the rest of the gesture
        while let next = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]), next.type != .leftMouseUp {}
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let run: () -> Void

    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func fire() { run() }
}

/// SwiftUI content that leaves every click and drag to the table (selection,
/// dragging, menus work as in any AppKit list).
final class PassThroughHostingView: NSHostingView<AnyView> {
    /// Where the row's name is (for renaming in place).
    private(set) var titleBox: TitleBox?

    /// A row: filling the cell, reporting where its name (marked `sidebarTitle()`) is.
    convenience init<V: View>(row: V) {
        let box = TitleBox()
        self.init(rootView: AnyView(row
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .coordinateSpace(name: TitleBox.space)
            .onPreferenceChange(TitleFrameKey.self) { box.frame = $0 }))
        titleBox = box
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // only a name being typed in (renaming in place) takes clicks
        let p = superview.map { convert(point, from: $0) } ?? point
        for case let field as NSTextField in subviews { if let v = field.hitTest(p) { return v } }
        return nil
    }

    required init(rootView: AnyView) {
        super.init(rootView: rootView)
        sizingOptions = []
    }

    @MainActor required init?(coder: NSCoder) { fatalError("not used") }
}

/// A film's line: the drawer's disclosure triangle (a real button) and the film.
final class FilmCell: NSView {
    private let button = NSButton()
    private(set) var host: PassThroughHostingView?
    private var onToggle: () -> Void = {}

    var expanded = false {
        didSet { button.state = expanded ? .on : .off }
    }

    func configure<V: View>(view: V, expanded: Bool, toggle: @escaping () -> Void) {
        onToggle = toggle
        button.bezelStyle = .disclosure
        button.setButtonType(.pushOnPushOff)
        button.title = ""
        button.target = self
        button.action = #selector(clicked)
        button.translatesAutoresizingMaskIntoConstraints = false
        let h = PassThroughHostingView(row: view)
        h.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        addSubview(h)
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
            h.leadingAnchor.constraint(equalTo: button.trailingAnchor, constant: 2),
            h.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            h.topAnchor.constraint(equalTo: topAnchor),
            h.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        host = h
        self.expanded = expanded
    }

    @objc private func clicked() { onToggle() }
}

/// A year's line. It takes its clicks itself: while it is pinned at the top of the list,
/// it isn't in the table.
final class YearCell: NSView {
    private var onClick: () -> Void = {}

    func configure<V: View>(view: V, onClick: @escaping () -> Void) {
        self.onClick = onClick
        let h = PassThroughHostingView(row: view)
        h.frame = bounds
        h.autoresizingMask = [.width, .height]
        addSubview(h)
    }

    override func mouseDown(with e: NSEvent) { onClick() }
}

/// A year, above its films.
struct YearRow: View {
    let year: Int?
    let films: Int
    let open: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 10)
            Text(year.map(String.init) ?? "No year").fontWeight(.semibold)
            Spacer()
            Text(films == 1 ? "1 film" : "\(films) films").foregroundStyle(.tertiary)
        }
        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.quaternary)
        .background(Color(nsColor: .windowBackgroundColor))  // opaque: films scroll under it
    }
}

/// A film's picture, name and state (kept up to date by itself).
struct FilmHeader: View {
    let model: FilmModel
    let name: String

    var body: some View {
        let library = model.library
        if let it = library.item(named: name) {
            let o = model.organiser()
            let seq = o.sequence(of: name)
            let flagged = seq.filter { s in o.films[s.film].map { f in f.index(of: s.start).map(f.flagged.contains) ?? false } ?? false }.count
            FilmRow(item: it, title: model.title(of: name), status: library.status(it), scenes: seq.count,
                    flagged: flagged, paused: library.paused, picture: library.thumbnails[name] ?? seq.first.flatMap(model.thumbnail),
                    reviewed: it.outline == nil || seq.isEmpty ? nil : model.isReviewed(name),
                    editing: model.editingName == .film(name))
        }
    }
}

/// Where a row's name is, in the row (SwiftUI reports it; the table puts its text field there).
final class TitleBox: @unchecked Sendable {
    static let space = "sidebar-row"
    var frame: CGRect = .zero
}

struct TitleFrameKey: PreferenceKey {
    static let defaultValue = CGRect.zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let n = nextValue()
        if n != .zero { value = n }
    }
}

extension View {
    /// Marks the row's name: renaming in place puts its text field here.
    func sidebarTitle() -> some View {
        background(GeometryReader { g in
            Color.clear.preference(key: TitleFrameKey.self, value: g.frame(in: .named(TitleBox.space)))
        })
    }
}
