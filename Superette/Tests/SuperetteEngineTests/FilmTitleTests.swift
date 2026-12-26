@testable import SuperetteEngine
import Testing

struct FilmTitleTests {
    @Test(arguments: [
        ("1989-04-12_-_Summer_fair_pt2", "Summer fair · Part 2", "12 Apr 1989"),
        ("1986-06_Garden_pt1", "Garden · Part 1", "June 1986"),
        ("1989_-_18_candles", "18 candles", "1989"),
        ("1983-04-13 first steps", "First steps", "13 Apr 1983"),
        ("1990", "1990", "1990"),
        ("1990-07", "July 1990", "July 1990"),
        ("1985-13_Odd", "13 Odd", "1985"),
        ("1987-12 Départ", "Départ", "December 1987"),
        ("Tape (part 2)", "Tape (part 2)", nil),
        ("Clip0012", "Clip0012", nil),
        ("party", "Party", nil),
    ] as [(String, String, String?)])
    func readableNames(name: String, title: String, date: String?) {
        let t = FilmTitle(fileName: name)
        #expect(t.title == title)
        #expect(t.date == date)
    }
}
