import Foundation
import Testing
@testable import SuperetteEngine

struct OrganiserTests {
    func ids(_ film: String, _ starts: [Int]) -> [SceneID] { starts.map { SceneID(film: film, start: $0) } }

    func library() -> Organiser {
        Organiser([FilmOutline(name: "a", starts: [0, 100, 200, 300], frames: 400),
                   FilmOutline(name: "b", starts: [0, 50], frames: 120)])
    }

    @Test func defaultOrderIsTheScan() {
        let o = library()
        #expect(o.sequence(of: "a") == ids("a", [0, 100, 200, 300]))
        #expect(o.films["a"]!.recipe.order == nil)
    }

    @Test func reorderWithinAFilm() {
        var o = library()
        o.move(ids("a", [300]), to: "a", before: SceneID(film: "a", start: 100))
        #expect(o.sequence(of: "a") == ids("a", [0, 300, 100, 200]))
        // back where it was: no order needed
        o.move(ids("a", [300]), to: "a")
        #expect(o.sequence(of: "a") == ids("a", [0, 100, 200, 300]))
        #expect(o.films["a"]!.recipe.order == nil)
    }

    @Test func moveBetweenFilms() {
        var o = library()
        o.move(ids("a", [100]), to: "b", before: SceneID(film: "b", start: 50))
        #expect(o.sequence(of: "a") == ids("a", [0, 200, 300]))
        #expect(o.sequence(of: "b") == [SceneID(film: "b", start: 0), SceneID(film: "a", start: 100), SceneID(film: "b", start: 50)])
        #expect(o.owner("a", scene: 1) == "b")
        o.sendHome(SceneID(film: "a", start: 100))
        #expect(o.sequence(of: "a") == ids("a", [0, 100, 200, 300]))
        #expect(o.sequence(of: "b") == ids("b", [0, 50]))
        #expect(o.films["a"]!.recipe.give == nil)
    }

    @Test func anEmptiedFilmBelongsWithTheFilmThatHasMostOfIt() {
        var o = Organiser([FilmOutline(name: "a", starts: [0, 100, 200], frames: 300),
                           FilmOutline(name: "b", starts: [0], frames: 50),
                           FilmOutline(name: "c", starts: [0], frames: 50)])
        o.move(ids("a", [0]), to: "b")
        #expect(o.hosts(of: "a").isEmpty)  // it still has scenes
        o.move(ids("a", [100, 200]), to: "c")
        #expect(o.hosts(of: "a") == ["c", "b"])
        #expect(o.hosts(of: "c").isEmpty)
        o.sendHome(SceneID(film: "a", start: 0))
        #expect(o.hosts(of: "a").isEmpty)
    }

    @Test func mergeKeepsOrderAndSurvivesASplit() {
        var o = library()
        o.move(ids("b", [50]), to: "b", before: SceneID(film: "b", start: 0))
        o.merge("b", into: "a")
        #expect(o.sequence(of: "b").isEmpty)
        #expect(o.sequence(of: "a") == ids("a", [0, 100, 200, 300]) + ids("b", [50, 0]))
        // cut b's scene at 0..<50 in two at 20: the new scene follows its first half into a
        o.didSplit("b", scene: 0 ..< 50, at: 20)
        var b = o.films["b"]!
        b.starts = [0, 20, 50]
        var outlines = Array(o.films.values.filter { $0.name != "b" })
        outlines.append(b)
        let o2 = Organiser(outlines)
        #expect(o2.sequence(of: "b").isEmpty)
        #expect(o2.sequence(of: "a") == ids("a", [0, 100, 200, 300]) + ids("b", [50, 0, 20]))
    }

    @Test func moveSeveralScenesAtOnce() {
        var o = library()
        o.move(ids("a", [100, 300]), to: "b", before: SceneID(film: "b", start: 50))
        #expect(o.sequence(of: "a") == ids("a", [0, 200]))
        #expect(o.sequence(of: "b") == [SceneID(film: "b", start: 0)] + ids("a", [100, 300]) + [SceneID(film: "b", start: 50)])
    }
}

struct CollectionTests {
    func ids(_ film: String, _ starts: [Int]) -> [SceneID] { starts.map { SceneID(film: film, start: $0) } }

    @Test func splitIntoAFilmOfItsOwn() {
        let folder = URL(fileURLWithPath: "/tmp")
        var a = FilmOutline(name: "a", starts: [0, 100, 200, 300], frames: 400)
        a.planFPS = 16
        var o = Organiser([a, FilmOutline(collection: "a (part 2)", folder: folder, recipe: Recipe())])
        #expect(o.films["a (part 2)"]!.isCollection)
        o.move(ids("a", [200, 300]), to: "a (part 2)")
        #expect(o.sequence(of: "a") == ids("a", [0, 100]))
        #expect(o.sequence(of: "a (part 2)") == ids("a", [200, 300]))
        #expect(o.fps(of: "a (part 2)") == 16)  // its scenes' speed
        // the scenes' ownership is in the scan's recipe, the order in the new film's
        let changes = o.changes(from: Organiser([a, FilmOutline(collection: "a (part 2)", folder: folder, recipe: Recipe())]))
        #expect(changes["a"]?.give?.count == 2)
        #expect(changes["a (part 2)"] == nil)  // in scan order already: no order to keep
        o.move(ids("a", [300]), to: "a (part 2)", before: SceneID(film: "a", start: 200))
        #expect(o.films["a (part 2)"]!.recipe.order?.count == 2)
        #expect(o.sequence(of: "a (part 2)") == ids("a", [300, 200]))
        // deleting: the scenes go back home
        o.sendHome(SceneID(film: "a", start: 200))
        o.sendHome(SceneID(film: "a", start: 300))
        #expect(o.sequence(of: "a") == ids("a", [0, 100, 200, 300]))
        #expect(o.sequence(of: "a (part 2)").isEmpty)
    }
}
