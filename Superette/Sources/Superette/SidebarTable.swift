import AppKit
import SuperetteEngine
import SwiftUI

/// One line of the sidebar: a film, or one of its scenes when its drawer is open.
enum SidebarRow: Hashable {
    case film(String)
    case scene(SceneID, home: String, number: Int)

    var selection: SidebarSelection {
        switch self {
        case .film(let n): .film(n)
        case .scene(let s, _, _): .scene(s)
        }
    }

    var film: String {
        switch self {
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
    var menu: (SidebarRow, Set<SidebarSelection>) -> [MenuEntry]
    var drop: ([SceneID], String, SceneID?) -> Bool
    var rename: (String) -> Void = { _ in }
    var renameScene: (SceneID) -> Void = { _ in }
    var leaveOut: ([SceneID]) -> Void = { _ in }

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
        table.setDraggingSourceOperationMask(.move, forLocal: true)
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
        table.filmDoubleClicked = { [weak c = context.coordinator] row in c?.rename(row) }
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
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: SidebarTable!
        weak var table: NSTableView?
        private var rows: [SidebarRow] = []
        private var syncing = false
        private var dragging = false
        private var shownExpanded: Set<String> = []

        func update() {
            guard let table else { return }
            // while a drag is going on, the rows stay as they are (it relies on them)
            if !dragging, rows != parent.rows {
                rows = parent.rows
                table.reloadData()
            } else if parent.expanded != shownExpanded {
                for i in rows.indices { if case .film = rows[i] { refreshCell(i) } }
            }
            shownExpanded = parent.expanded
            syncSelection()
        }

        private func refreshCell(_ i: Int) {
            guard let table, let v = table.view(atColumn: 0, row: i, makeIfNecessary: false) as? FilmCell else { return }
            v.expanded = parent.expanded.contains(rows[i].film)
        }

        private func syncSelection() {
            guard let table else { return }
            let want = IndexSet(rows.indices.filter { parent.selected.contains(rows[$0].selection) })
            guard want != table.selectedRowIndexes else { return }
            syncing = true
            table.selectRowIndexes(want, byExtendingSelection: false)
            syncing = false
            if want.count == 1, let i = want.first { table.scrollRowToVisible(i) }
        }

        // MARK: rows

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            if case .film = rows[row] { return 58 }
            return 48
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            switch rows[row] {
            case .film(let name):
                let cell = FilmCell()
                cell.configure(view: AnyView(FilmHeader(model: parent.model, name: name)),
                               expanded: parent.expanded.contains(name)) { [weak self] in self?.parent.toggle(name) }
                return cell
            case .scene(let s, let home, let n):
                return PassThroughHostingView(rootView: AnyView(
                    SceneRow(model: parent.model, scene: s, number: n, home: home).padding(.leading, 22).padding(.trailing, 6)))
            }
        }

        /// A film is selected only on its own (a drag over films selects nothing new).
        func tableView(_ tableView: NSTableView, selectionIndexesForProposedSelection proposed: IndexSet) -> IndexSet {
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

        /// Double-click on a scene: name it.
        @objc func doubleClicked() {
            guard let table, rows.indices.contains(table.clickedRow), case .scene(let s, _, _) = rows[table.clickedRow] else { return }
            parent.renameScene(s)
        }

        /// Double-click on a film: rename it.
        func leaveOutSelection() {
            guard let table else { return }
            let scenes = table.selectedRowIndexes.compactMap { i -> SceneID? in
                guard rows.indices.contains(i), case .scene(let s, _, _) = rows[i] else { return nil }
                return s
            }
            parent.leaveOut(scenes)
        }

        func rename(_ row: Int) {
            guard rows.indices.contains(row), case .film(let name) = rows[row] else { return }
            parent.rename(name)
        }

        // MARK: drag and drop

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard case .scene(let s, _, _) = rows[row] else { return nil }  // films don't move
            let item = NSPasteboardItem()
            item.setString(s.dragText, forType: .string)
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
            if op == .on, row < rows.count, case .film = rows[row] { return .move }  // onto a film: at its end
            if op == .on { tableView.setDropRow(row, dropOperation: .above) }
            return film(above: row) == nil ? [] : .move
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation op: NSTableView.DropOperation) -> Bool {
            let texts = (info.draggingPasteboard.pasteboardItems ?? []).compactMap { $0.string(forType: .string) }
            let moving = SceneID.dragged(texts)
            guard !moving.isEmpty else { return false }
            if op == .on, row < rows.count, case .film(let name) = rows[row] {
                return parent.drop(moving, name, nil)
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
            return parent.drop(moving, target, before)
        }

        // MARK: menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, table.clickedRow >= 0, table.clickedRow < rows.count else { return }
            let row = rows[table.clickedRow]
            // a right-click outside the selection acts on that row alone
            let sel = table.selectedRowIndexes.contains(table.clickedRow)
                ? Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].selection : nil })
                : [row.selection]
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
    var filmDoubleClicked: (Int) -> Void = { _ in }
    var deletePressed: () -> Void = {}

    override func keyDown(with e: NSEvent) {
        // ⌫ leaves the selected scenes out (or brings them back)
        if e.keyCode == 51 || e.keyCode == 117, e.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            deletePressed()
        } else {
            super.keyDown(with: e)
        }
    }

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        let row = row(at: p)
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
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    required init(rootView: AnyView) {
        super.init(rootView: rootView)
        sizingOptions = []
    }

    @MainActor required init?(coder: NSCoder) { fatalError("not used") }
}

/// A film's line: the drawer's disclosure triangle (a real button) and the film.
final class FilmCell: NSView {
    private let button = NSButton()
    private var host: PassThroughHostingView?
    private var onToggle: () -> Void = {}

    var expanded = false {
        didSet { button.state = expanded ? .on : .off }
    }

    func configure(view: AnyView, expanded: Bool, toggle: @escaping () -> Void) {
        onToggle = toggle
        button.bezelStyle = .disclosure
        button.setButtonType(.pushOnPushOff)
        button.title = ""
        button.target = self
        button.action = #selector(clicked)
        button.translatesAutoresizingMaskIntoConstraints = false
        let h = PassThroughHostingView(rootView: view)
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

/// A film's picture, name and state (kept up to date by itself).
struct FilmHeader: View {
    let model: FilmModel
    let name: String

    var body: some View {
        let library = model.library
        if let it = library.item(named: name) {
            FilmRow(item: it, title: model.title(of: name), status: library.status(it), scenes: model.organiser().sequence(of: name).count,
                    flagged: library.flagged(it), paused: library.paused, picture: library.thumbnails[name])
        }
    }
}
