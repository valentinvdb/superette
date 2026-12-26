import Foundation
import Testing
@testable import SuperetteEngine

@Suite struct SplitTests {
    @Test func aSplitOnACutTheAnalysisFoundIsKept() {
        // found by the analysis, then dropped as two pictures of one shot: it has to be the user's to stay
        let c = Recipe.Cuts().splitting(at: 300, auto: [0, 100, 300])
        #expect(c == Recipe.Cuts(add: [300]))
    }

    @Test func aCutNearbyMoves() {
        let c = Recipe.Cuts(add: [50], remove: [102, 200]).splitting(at: 103, auto: [0, 100, 200])
        #expect(c == Recipe.Cuts(add: [50, 103], remove: [100, 200]))
    }

    @Test func splittingWhereScenesWereJoinedTakesTheJoinBack() {
        let c = Recipe.Cuts(remove: [100]).splitting(at: 100, auto: [0, 100])
        #expect(c == Recipe.Cuts(add: [100]))
    }
}
