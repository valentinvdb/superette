import Foundation
@testable import SuperetteEngine
import Testing

struct FramingTests {
    /// A film with a picture of 1600x1200 that the camera shakes sideways, more in some frames than others.
    func analysis(left: Int = 0) throws -> FilmAnalysis {
        let n = 200, tw = 8, th = 6
        var g = SystemRandomNumberGenerator.seeded(7)
        let motion = (0 ..< n).map { _ in [Double.random(in: -12 ... 12, using: &g), Double.random(in: -12 ... 12, using: &g), 0, 100] }
        let crop = Crop(x: left + 12, w: 1576 - left, top: -588, h: 1176, frameTop: -600, frameBottom: 600, frameLeft: left, frameRight: 1600, borderFound: true)
        let geo = GeometryResult(sprocket: .init(side: "left", x0: 0, x1: 20, height: 300, center: 650, threshold: 0.9), crop: crop,
                                 centers: .init(repeating: 650, count: n), edges: .init(repeating: 20, count: n), valid: .init(repeating: true, count: n))
        let h = FilmAnalysis.Header(version: FilmAnalysis.version, key: try .init(scan: URL(fileURLWithPath: "/")), geometry: geo,
                                    diff: .init(repeating: 1, count: n), motion: motion, thumbSize: [tw, th], scanSize: [1728, 1296], sourceFrames: n)
        return FilmAnalysis(header: h, hists: .init(repeating: 1, count: n * 768), thumbs: .init(repeating: 90, count: n * tw * th * 3))
    }

    func plan(_ f: Framing, left: Int = 0) throws -> FilmPlan {
        var r = Recipe()
        r.framingMode = f
        return PlanBuilder.build(try analysis(left: left), scan: URL(fileURLWithPath: "/x.mp4"), recipe: r)
    }

    @Test func wideKeepsMoreAndTightLess() throws {
        let w = try plan(.wide), n = try plan(.normal), t = try plan(.tight)
        for k in 0 ..< 2 {
            #expect(w.outputSize[k] > n.outputSize[k])
            #expect(n.outputSize[k] > t.outputSize[k])
        }
        for p in [w, n, t] {
            #expect(p.outputSize.allSatisfy { $0 % 2 == 0 })
            #expect(p.outputSize[0] <= 1620 && p.outputSize[1] <= 1200)
        }
        #expect(n.pictureSize == [1576, 1176])  // normal is the analysis's own crop
        #expect(n.framing == nil && w.framing == "wide")
        // the same picture stays in the middle
        let c = { (p: FilmPlan) in p.origins[0][0] + Double(p.pictureSize[0]) / 2 }
        #expect(abs(c(w) - c(n)) <= 1 && abs(c(t) - c(n)) <= 1)
    }

    @Test(arguments: [Framing.normal, .tight]) func theSprocketHoleStaysOut(f: Framing) throws {
        // the picture goes on 50 px past the hole's inner edge (at x = 20 in the scan)
        let p = try plan(f, left: -50)
        #expect(p.origins.allSatisfy { $0[0] >= 30 })
        #expect(p.pictureSize[0] % 2 == 0 && p.outputSize[0] % 2 == 0)
        #expect(p.outputSize[0] == p.pictureSize[0] - p.trim.left - p.trim.right)
    }

    @Test func wideShowsTheHoleAndTheSides() throws {
        let p = try plan(.wide, left: -50)
        #expect(p.trim.left == 0 && p.trim.right == 0)
        #expect(p.origins.allSatisfy { $0[0] < 20 - 50 + 1 })  // past the picture's left border
        #expect(p.outputSize[0] >= 1650)
    }

    @Test func recipeKeepsOnlyOtherFramings() throws {
        var r = Recipe()
        let plain = r.contentHash
        #expect(r.framingMode == .wide)  // the default
        r.framingMode = .normal
        #expect(r.framing == "normal")
        #expect(r.contentHash != plain)  // an export made before is out of date
        let back = try JSONDecoder().decode(Recipe.self, from: JSONEncoder().encode(r))
        #expect(back.framingMode == .normal)
        r.framingMode = .wide
        #expect(r.framing == nil && r.contentHash == plain)
        r.framing = "wide"  // as written when normal was the default
        #expect(r.contentHash == plain && r.normalized() == Recipe())
    }

    /// Exports made when normal was the default: still up to date only for films that are normal now.
    @Test func exportsFromBeforeWideWasTheDefault() {
        let before = "44136fa355b3678a1146ad16"  // of an empty recipe then
        var r = Recipe()
        #expect(r.contentHash != before)
        r.framingMode = .normal
        #expect(r.contentHash == before)
    }
}

/// Repeatable numbers for tests.
struct Seeded: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 {
        s = s &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return s ^ (s >> 29)
    }
}
extension SystemRandomNumberGenerator { static func seeded(_ s: UInt64) -> Seeded { Seeded(s: s) } }
