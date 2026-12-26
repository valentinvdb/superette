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

    // MARK: parts of one film

    func parts(_ names: [String]) -> Organiser { Organiser(names.map { FilmOutline(name: $0, starts: [0, 50], frames: 100) }) }

    @Test func partsAreFoundInFileNames() {
        #expect(FilmTitle.part(of: "1986-06_Garden_pt2")! == ("1986-06_Garden", 2))
        #expect(FilmTitle.part(of: "Garden Part 10")! == ("Garden", 10))
        for n in ["Garden", "Garden_2", "pt2", "Script2", "1986-06"] { #expect(FilmTitle.part(of: n) == nil) }
    }

    @Test func partsJoinInOrderOfTheirNumbers() {
        var o = parts(["G_pt10", "G_pt2", "G_pt1", "H_pt1", "1986_G_pt3", "G"])
        o.joinParts()
        #expect(o.sequence(of: "G_pt1") == ids("G_pt1", [0, 50]) + ids("G_pt2", [0, 50]) + ids("G_pt10", [0, 50]))
        #expect(o.sequence(of: "H_pt1").count == 2)
        #expect(o.sequence(of: "1986_G_pt3").count == 2)
        #expect(o.sequence(of: "G").count == 2)
        #expect(o.title(of: "G_pt1") == "G")
        #expect(o.title(of: "H_pt1") == "")
    }

    @Test func partsWaitForTheFirstAndLaterOnesFindTheirPlace() {
        var o = parts(["G_pt3", "G_pt4"])
        o.joinParts(waiting: ["G_pt1"])
        #expect(o.sequence(of: "G_pt3").count == 2)
        o = parts(["G_pt1", "G_pt3"])
        o.joinParts(waiting: ["G_pt2"])
        #expect(o.sequence(of: "G_pt1").count == 4)
        // the second one, analysed later, goes between them
        o = Organiser(Array(o.films.values) + [FilmOutline(name: "G_pt2", starts: [0], frames: 50)])
        o.joinParts()
        #expect(o.sequence(of: "G_pt1").map(\.film) == ["G_pt1", "G_pt1", "G_pt2", "G_pt3", "G_pt3"])
    }

    @Test func partsTakenOutStayOut() {
        var o = parts(["G_pt1", "G_pt2"])
        o.joinParts()
        for s in ids("G_pt2", [0, 50]) { o.sendHome(s) }
        o.joinParts()
        #expect(o.sequence(of: "G_pt2") == ids("G_pt2", [0, 50]))
        #expect(o.title(of: "G_pt1") == "")
        // also when they were put together by hand
        o = parts(["G_pt1", "G_pt2"])
        o.merge("G_pt2", into: "G_pt1")
        for s in ids("G_pt2", [0, 50]) { o.sendHome(s) }
        o.joinParts()
        #expect(o.sequence(of: "G_pt2").count == 2)
    }

    @Test func partsTheUserOrganisedStayAsTheyAre() {
        var o = parts(["G_pt1", "G_pt2", "Trip"])
        o.move(ids("G_pt2", [0]), to: "Trip")
        var after = o
        after.joinParts()
        #expect(after.changes(from: o).isEmpty)
        // all merged by hand already: nothing to do
        o = parts(["G_pt1", "G_pt2"])
        o.merge("G_pt1", into: "G_pt2")
        after = o
        after.joinParts()
        #expect(after.changes(from: o).isEmpty)
        // the first part is in another film: the others don't follow
        o = parts(["G_pt1", "G_pt2", "Trip"])
        o.merge("G_pt1", into: "Trip")
        after = o
        after.joinParts()
        #expect(after.changes(from: o).isEmpty)
    }

    @Test func joiningMarksTheFilmToReviewAgainButIsNoChangeOfThePart() {
        var o = parts(["G_pt1", "G_pt2"])
        var r = Recipe()
        r.reviewed = true
        o = Organiser([FilmOutline(name: "G_pt1", starts: [0], frames: 50, recipe: r), o.films["G_pt2"]!])
        o.joinParts()
        #expect(o.films["G_pt1"]!.recipe.reviewed == nil)
        var j = Recipe()
        j.joined = true
        #expect(j.contentHash == Recipe().contentHash)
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
