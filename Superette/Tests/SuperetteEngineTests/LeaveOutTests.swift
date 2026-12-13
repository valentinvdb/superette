import Testing
@testable import SuperetteEngine

struct LeaveOutTests {
    let blank = [[200, 260]]

    func out(_ r: Recipe) -> [ClosedRange<Int>] { r.removedRuns(blankRuns: blank, frames: 400) }

    @Test func leaveOutAndBringBack() {
        var r = Recipe()
        r.setLeftOut(true, frames: 100 ..< 150, blankRuns: blank, filmFrames: 400)
        #expect(r.remove == [[100, 149]])
        #expect(out(r) == [100 ... 149, 200 ... 260])
        r.setLeftOut(false, frames: 100 ..< 150, blankRuns: blank, filmFrames: 400)
        #expect(r.remove == nil && r.keep == nil)
    }

    @Test func blankFilmCanBeKeptAndLeftOutAgain() {
        var r = Recipe()
        r.setLeftOut(false, frames: 200 ..< 261, blankRuns: blank, filmFrames: 400)
        #expect(r.keep == [200])
        #expect(out(r).isEmpty)
        r.setLeftOut(true, frames: 200 ..< 261, blankRuns: blank, filmFrames: 400)
        #expect(r.keep == nil && r.remove == nil)
        #expect(out(r) == [200 ... 260])
    }

    @Test func bringingBackCutsAWiderRemovalAround() {
        var r = Recipe()
        r.remove = [[0, 199]]
        r.setLeftOut(false, frames: 100 ..< 150, blankRuns: blank, filmFrames: 400)
        #expect(r.remove == [[0, 99], [150, 199]])
    }
}
