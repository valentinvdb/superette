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

    @Test func oldAnalysesWithTheHoleOnTheRightAreMadeAgain() throws {
        func header(_ version: Int, _ side: String) -> FilmAnalysis.Header {
            let s = Sprocket(side: side, x0: 0, x1: 3, height: 76, center: 164, threshold: 0.9)
            let c = Crop(x: 0, w: 4, top: 0, h: 4, frameTop: 0, frameBottom: 4, frameLeft: 0, frameRight: 4, borderFound: true)
            return .init(version: version, key: try! .init(scan: .init(fileURLWithPath: "/")),
                         geometry: .init(sprocket: s, crop: c, centers: [], edges: [], valid: []),
                         diff: [], motion: [], thumbSize: [1, 1], scanSize: [4, 4], sourceFrames: 0)
        }
        #expect(header(1, "left").isCurrent)
        #expect(!header(1, "right").isCurrent)
        #expect(header(2, "right").isCurrent)
    }
}
