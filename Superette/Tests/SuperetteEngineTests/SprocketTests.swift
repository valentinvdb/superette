@testable import SuperetteEngine
import Testing

struct SprocketTests {
    /// Scans with a narrow hole on the left and, on the right, a wider bright strip of picture
    /// (a white wall) whose height and place change from frame to frame.
    func frames() -> [ScanImage] {
        let w = 432, h = 324
        return (0 ..< 12).map { i in
            var px = [UInt8](repeating: 60, count: w * h * 4)
            func fill(_ xs: Range<Int>, _ ys: Range<Int>, _ v: UInt8) {
                for y in ys { for x in xs { for c in 0 ..< 3 { px[(y * w + x) * 4 + c] = v } } }
            }
            let top = 125 + i % 3
            fill(0 ..< 3, top ..< top + 76, 255)
            let wall = 80 + (i * 37) % 60
            fill(400 ..< 424, wall ..< wall + 70 + (i * 23) % 60, 250)
            return ScanImage(width: w, height: h, pixels: px)
        }
    }

    @Test func brightPictureIsNotTheHole() throws {
        let s = try findSprocket(frames())
        #expect(s.side == "left")
        #expect(s.x0 == 0 && s.x1 == 3)
        #expect(s.height == 76)
        #expect(abs(s.center - 164) <= 1)
    }

    /// A dark frame with the hole at `top`, and bright picture touching it over `bright`.
    func frame(top: Int, bright: Range<Int>?) -> ScanImage {
        let w = 432, h = 324
        var px = [UInt8](repeating: 30, count: w * h * 4)
        for y in 0 ..< h {
            for x in 0 ..< w where (x < 8 && y >= top && y < top + 76) || (bright?.contains(y) ?? false) {
                for c in 0 ..< 3 { px[(y * w + x) * 4 + c] = 252 }
            }
        }
        return ScanImage(width: w, height: h, pixels: px)
    }

    @Test(arguments: [true, false]) func brightPictureTouchingTheHoleDoesNotMoveIt(below: Bool) throws {
        let tracker = SprocketTracker(Sprocket(side: "left", x0: 0, x1: 8, height: 76, center: 163, threshold: 0.9), height: 324, width: 432)
        let tops = (0 ..< 60).map { 124 + $0 % 4 }
        let readings = tops.enumerated().map { i, top in
            let touching = 20 ..< 40 ~= i
            let bright = below ? top + 70 ..< top + 100 : top - 24 ..< top + 6
            return tracker.locate(frame(top: top, bright: touching ? bright : nil))
        }
        let t = SprocketTracker.resolve(readings)
        for (i, top) in tops.enumerated() {
            #expect(t.valid[i])
            #expect(abs(t.centers[i] - Double(top + 38)) < 1.5, "frame \(i): \(t.centers[i]) for \(top + 38), \(readings[i])")
        }
    }

    @Test func aRealSlideOfTheFilmIsFollowed() throws {
        let tracker = SprocketTracker(Sprocket(side: "left", x0: 0, x1: 8, height: 76, center: 163, threshold: 0.9), height: 324, width: 432)
        let tops = (0 ..< 60).map { $0 < 30 ? 125 : 143 }
        let t = SprocketTracker.resolve(tops.map { tracker.locate(frame(top: $0, bright: nil)) })
        for (i, top) in tops.enumerated() { #expect(abs(t.centers[i] - Double(top + 38)) < 1) }
    }
}
