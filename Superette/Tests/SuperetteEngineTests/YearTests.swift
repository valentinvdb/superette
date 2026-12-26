import Foundation
@testable import SuperetteEngine
import Testing

struct YearTests {
    @Test func yearsAtTheStartOfNames() {
        for (text, year) in [("1989", 1989), ("1989-04-12 Birthday", 1989), ("1989_-_Birthday", 1989), ("2001 Beach", 2001)] {
            #expect(Organiser.year(startOf: text) == year)
        }
        for text in ["", "Clip 12", "19890", "1024x768", "89-04", "Beach 1989"] { #expect(Organiser.year(startOf: text) == nil) }
    }

    @Test func infoThenTitleThenName() {
        var r = Recipe()
        let year = { (r: Recipe) in Organiser([FilmOutline(name: "1989 Beach", starts: [0], frames: 10, recipe: r)]).year(of: "1989 Beach") }
        #expect(year(r) == 1989)
        r.setInfo("title", "Beach")
        #expect(year(r) == 1989)
        r.setInfo("title", "1990 Beach")
        #expect(year(r) == 1990)
        r.setInfo("year", "1991")
        #expect(year(r) == 1991)
        r.setInfo("year", "199")  // half typed
        #expect(year(r) == 1990)
        #expect(Organiser([]).year(of: "1989 Beach") == 1989)  // not analysed yet
    }

    @Test func filmMadeOfScenes() {
        var o = Organiser([FilmOutline(name: "1989 A", starts: [0, 5], frames: 10), FilmOutline(name: "1989 B", starts: [0], frames: 10),
                           FilmOutline(name: "1990 C", starts: [0], frames: 10), FilmOutline(name: "Mix", starts: [], frames: 0)])
        #expect(o.year(of: "Mix") == nil)
        o.move([SceneID(film: "1989 A", start: 0), SceneID(film: "1989 B", start: 0)], to: "Mix")
        #expect(o.year(of: "Mix") == 1989)
        o.move([SceneID(film: "1990 C", start: 0)], to: "Mix")
        #expect(o.year(of: "Mix") == nil)
    }
}
