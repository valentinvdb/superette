import AppKit
import SuperetteEngine
import SwiftUI

/// The two ways of working on a film; each has its own inspector.
enum WorkMode: String, CaseIterable, Identifiable {
    /// Flags, cuts, order, what stays in the film.
    case review
    /// Colour, light, steadiness, framing.
    case restore
    var id: String { rawValue }
    var title: String { self == .review ? "Review" : "Restore" }
}

/// A colour for each appearance.
private func adaptive(dark: NSColor, light: NSColor) -> Color {
    Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light })
}

extension Color {
    /// The very dark grey around the picture, whatever the appearance: colours are judged against it.
    static let surroundGrey = 0.11
    static let surround = Color(white: surroundGrey)
    /// Behind the controls and the filmstrip, and the inspector.
    static let panel = adaptive(dark: NSColor(white: surroundGrey, alpha: 1), light: .windowBackgroundColor)
    /// Footage to look at.
    static let review = adaptive(dark: .systemOrange, light: NSColor(red: 0.75, green: 0.42, blue: 0, alpha: 1))
}

/// Titles, picked scenes, and what applies to a whole film.
extension FilmModel {
    // MARK: titles

    /// The film's name for people: the one the user gave it, else what its file name says.
    func displayTitle(_ name: String) -> String {
        let t = title(of: name)
        return t.isEmpty ? automaticTitle(name) : t
    }

    /// What the file name says, without the part number when the parts are together.
    func automaticTitle(_ name: String) -> String {
        let o = organiser()
        let joined = title(of: name).isEmpty ? o.title(of: name) : ""
        return FilmTitle(fileName: joined.isEmpty ? name : joined).title
    }

    /// When it was filmed, as far as is known ("June 1986").
    func dateText(_ name: String) -> String? {
        let t = FilmTitle(fileName: name)
        guard let y = organiser().year(of: name) else { return nil }
        return y == t.year ? t.date : String(y)
    }

    /// Whether the film matches a search: its title, file name, date, place or description.
    func matches(_ name: String, _ query: String) -> Bool {
        let r = organiser().films[name]?.recipe
        let text = ([displayTitle(name), name, dateText(name)] + ["year", "place", "description"].map { r?.infoText($0) })
            .compactMap { $0 }.joined(separator: " ")
        return query.split(separator: " ").allSatisfy { text.localizedStandardContains($0) }
    }

    // MARK: picked scenes

    /// The scenes of the film on screen, in its order.
    var filmScenes: [SceneID] { outputFilm.map { organiser().sequence(of: $0) } ?? [] }

    /// What scene commands act on: the scenes picked in the filmstrip while the one on screen is among them, else that one.
    var picked: [SceneID] {
        guard let here = currentScene else { return [] }
        guard selection.count > 1, selection.contains(here) else { return [here] }
        return filmScenes.filter(selection.contains)
    }

    /// A click on a scene of the film on screen (⌘ adds it or takes it away, ⇧ picks up to it).
    func click(_ s: SceneID, modifiers: NSEvent.ModifierFlags = []) {
        if modifiers.contains(.command) {
            var sel = Set(picked)
            if sel.contains(s) { if sel.count > 1 { sel.remove(s) } } else { sel.insert(s) }
            selection = sel
            // the one on screen was taken away: show another of them
            if let here = currentScene, !sel.contains(here), let other = filmScenes.first(where: sel.contains) { open(scene: other, in: outputFilm) }
        } else if modifiers.contains(.shift), let here = currentScene, let a = filmScenes.firstIndex(of: here), let b = filmScenes.firstIndex(of: s) {
            selection = Set(filmScenes[min(a, b) ... max(a, b)])
        } else {
            selection = [s]
            open(scene: s, in: outputFilm)
        }
    }

    /// Drops the dragged scenes in the film on screen, before `before` (nil: at its end).
    func dropDragged(before: SceneID?) -> Bool {
        guard let d = dragged, let film = outputFilm, !d.scenes.isEmpty else { return false }
        dragged = nil
        moveScenes(d.scenes, to: film, before: before, from: Dictionary(d.scenes.map { ($0, d.from) }, uniquingKeysWith: { a, _ in a }))
        return true
    }

    /// Drops them on a film of the library: they move there, or copies do (⌥).
    func dropDragged(on film: String, copy: Bool) -> Bool {
        guard let d = dragged, d.from != film, !d.scenes.isEmpty else { return false }
        dragged = nil
        if copy {
            copyScenes(d.scenes, to: film)
        } else {
            moveScenes(d.scenes, to: film, from: Dictionary(d.scenes.map { ($0, d.from) }, uniquingKeysWith: { a, _ in a }))
        }
        return true
    }

    /// Scenes of the film on screen that still have flags.
    var flaggedInFilm: Int { filmScenes.filter(isFlagged).count }

    /// Opens a film's first scene to review for the first time in Review mode; later the mode stays as the user left it.
    func filmShown(_ name: String) {
        let d = UserDefaults.standard
        d.set(name, forKey: "lastFilm")
        let known = d.stringArray(forKey: "seenFilms")
        guard let known else {  // first launch with modes: the films already there are not new
            d.set(library.items.map(\.name), forKey: "seenFilms")
            return
        }
        guard !known.contains(name) else { return }
        d.set(known + [name], forKey: "seenFilms")
        workMode = .review
    }

    // MARK: the whole film

    /// The scans the film on screen has scenes from.
    var scansInFilm: [String] {
        var out = openName.map { [$0] } ?? []
        for s in filmScenes where !out.contains(s.film) { out.append(s.film) }
        return out
    }

    /// Gives every scene of the film this scene's look: what it adds to the film's settings becomes the film's.
    /// Other scenes keep their own changes on top. One undo step.
    func applyToFilm() {
        guard let plan, let openName else { return }
        var look = self.look.merged(with: sceneOverrides())
        look.stability = nil
        let old = organiser()
        var changes: [String: Recipe] = [:]
        for name in scansInFilm {
            guard var r = name == openName ? recipe : old.films[name]?.recipe else { continue }
            r.look = look
            if name == openName {
                r.setSceneOverrides(Overrides(stability: sceneOverrides().stability), scene: scene, of: plan)
            }
            changes[name] = r
        }
        commit(changes, old: old)
    }

    /// The scene (or the film) has colour or light changes of its own.
    func hasLook(_ o: Overrides) -> Bool {
        var o = o
        o.stability = nil
        return !o.normalized().isEmpty
    }

    // MARK: view

    func toggleView(_ m: ViewMode) { mode = mode == m ? .restored : m }
}
