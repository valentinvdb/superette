import Foundation
import Testing
@testable import SuperetteEngine

/// A copy: one scene that plays in a second film too, and still belongs to its own.
struct CopyTests {
    func ids(_ film: String, _ starts: [Int]) -> [SceneID] { starts.map { SceneID(film: film, start: $0) } }
    func s(_ film: String, _ start: Int) -> SceneID { SceneID(film: film, start: start) }

    func library() -> Organiser {
        Organiser([FilmOutline(name: "a", starts: [0, 100, 200, 300], frames: 400),
                   FilmOutline(name: "b", starts: [0, 50], frames: 120),
                   FilmOutline(name: "c", starts: [0], frames: 80)])
    }

    @Test func aCopyPlaysInBothFilms() {
        var o = library()
        o.copy([s("a", 100), s("a", 200)], to: "b", before: s("b", 50))
        #expect(o.sequence(of: "a") == ids("a", [0, 100, 200, 300]))
        #expect(o.sequence(of: "b") == [s("b", 0), s("a", 100), s("a", 200), s("b", 50)])
        #expect(o.owner(of: s("a", 100)) == "a")
        #expect(o.isCopy(s("a", 100), in: "b") && !o.isCopy(s("a", 100), in: "a"))
        #expect(o.films["a"]!.recipe.give == nil)
    }

    @Test func copiesSurviveSavingTheRecipe() throws {
        var o = library()
        o.copy([s("a", 300)], to: "b")
        let data = try JSONEncoder().encode(o.films["b"]!.recipe)
        let back = try JSONDecoder().decode(Recipe.self, from: data)
        let again = Organiser([FilmOutline(name: "a", starts: [0, 100, 200, 300], frames: 400),
                               FilmOutline(name: "b", starts: [0, 50], frames: 120, recipe: back)])
        #expect(again.sequence(of: "b") == [s("b", 0), s("b", 50), s("a", 300)])
    }

    @Test func removingACopyLeavesTheScene() {
        var o = library()
        o.copy([s("a", 100)], to: "b")
        o.removeCopy(s("a", 100), from: "b")
        #expect(o.sequence(of: "b") == ids("b", [0, 50]))
        #expect(o.sequence(of: "a") == ids("a", [0, 100, 200, 300]))
        #expect(o.films["b"]!.recipe.order == nil)
        // not a copy: nothing happens
        o.removeCopy(s("a", 100), from: "a")
        #expect(o.sequence(of: "a") == ids("a", [0, 100, 200, 300]))
    }

    @Test func movingACopyMovesOnlyTheCopy() {
        var o = library()
        o.copy([s("a", 100)], to: "b")
        o.move([s("a", 100)], to: "c", from: [s("a", 100): "b"])
        #expect(o.sequence(of: "b") == ids("b", [0, 50]))
        #expect(o.sequence(of: "c") == [s("c", 0), s("a", 100)])
        #expect(o.owner(of: s("a", 100)) == "a")
        #expect(o.sequence(of: "a").contains(s("a", 100)))
        // reordering a copy in its film keeps it a copy
        o.move([s("a", 100)], to: "c", before: s("c", 0), from: [s("a", 100): "c"])
        #expect(o.sequence(of: "c") == [s("a", 100), s("c", 0)])
        #expect(o.owner(of: s("a", 100)) == "a")
    }

    @Test func movingTheOriginalKeepsItsCopies() {
        var o = library()
        o.copy([s("a", 100)], to: "b")
        o.move([s("a", 100)], to: "c", from: [s("a", 100): "a"])
        #expect(o.owner(of: s("a", 100)) == "c")
        #expect(o.sequence(of: "b").contains(s("a", 100)))
        #expect(!o.sequence(of: "a").contains(s("a", 100)))
    }

    @Test func mergingAFilmKeepsItsCopiesCopies() {
        var o = library()
        o.copy([s("a", 100)], to: "b")
        o.merge("b", into: "c")
        #expect(o.owner(of: s("a", 100)) == "a")
        #expect(o.owner(of: s("b", 0)) == "c")
        #expect(o.sequence(of: "c") == [s("c", 0), s("b", 0), s("b", 50), s("a", 100)])
        #expect(o.sequence(of: "b").isEmpty)
    }

    @Test func splittingACopiedSceneCopiesBothHalves() {
        var o = library()
        o.copy([s("a", 100)], to: "b")
        // the analysis now cuts scene 100..<200 at 150
        var f = o.films["a"]!
        f.starts = [0, 100, 150, 200, 300]
        var films = o.films
        films["a"] = f
        o = Organiser(Array(films.values))
        o.didSplit("a", scene: 100 ..< 200, at: 150)
        #expect(o.sequence(of: "b") == [s("b", 0), s("b", 50), s("a", 100), s("a", 150)])
        #expect(o.sequence(of: "a") == ids("a", [0, 100, 150, 200, 300]))
    }
}
