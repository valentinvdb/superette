import Foundation
import Testing
@testable import SuperetteEngine

/// Photos-style light controls and curves.
struct LightTests {
    let ramp = SceneColor.identity

    func isMonotone(_ c: [Double]) -> Bool { zip(c, c.dropFirst()).allSatisfy { $0 <= $1 + 1e-9 } }

    @Test func eachControlKeepsBlackWhiteAndOrder() {
        let keys: [WritableKeyPath<Overrides, Double?>] = [\.brilliance, \.highlights, \.shadows, \.brightness]
        for k in keys {
            for v in [-1.0, -0.5, 0.5, 1.0] {
                var o = Overrides()
                o[keyPath: k] = v
                let out = SceneColor.adjust(ramp, o)
                for ch in out {
                    #expect(abs(ch[0]) < 1e-9 && abs(ch[255] - 1) < 1e-9, "\(k) \(v) moved black or white")
                    #expect(isMonotone(ch), "\(k) \(v) folds over")
                }
            }
        }
    }

    @Test func controlsGoTheRightWay() {
        func mid(_ o: Overrides, _ i: Int) -> Double { SceneColor.adjust(ramp, o)[1][i] }
        let base = Double(85) / 255
        #expect(mid(Overrides(shadows: 1), 85) > base)
        #expect(mid(Overrides(highlights: -1), 170) < 170.0 / 255)
        #expect(mid(Overrides(brightness: 1), 128) > 128.0 / 255)
        #expect(mid(Overrides(brilliance: 1), 85) > base && mid(Overrides(brilliance: 1), 200) < 200.0 / 255)
        // black point: + crushes the darkest tones, - lifts black
        #expect(mid(Overrides(blackPoint: 1), 20) == 0)
        #expect(mid(Overrides(blackPoint: -1), 0) > 0)
    }

    @Test func curvesAreSmoothAndThroughTheirPoints() {
        let p: [[Double]] = [[0, 0], [0.25, 0.4], [0.75, 0.7], [1, 1]]
        #expect(abs(ToneCurve.apply(p, 0.25) - 0.4) < 1e-9)
        #expect(abs(ToneCurve.apply(p, 0.75) - 0.7) < 1e-9)
        #expect(isMonotone((0 ... 100).map { ToneCurve.apply(p, Double($0) / 100) }))
        #expect(abs(ToneCurve.apply(ToneCurve.identity, 0.3) - 0.3) < 1e-9)
        // flat beyond the ends
        #expect(abs(ToneCurve.apply([[0.1, 0.2], [1, 1]], 0.05) - 0.2) < 1e-9)
    }

    @Test func channelCurvesTouchOnlyTheirChannel() {
        var o = Overrides()
        o.curves = ["r": [[0, 0], [0.5, 0.7], [1, 1]]]
        let out = SceneColor.adjust(ramp, o)  // B, G, R
        #expect(out[2][128] > 0.6)
        #expect(abs(out[0][128] - 128.0 / 255) < 1e-9 && abs(out[1][128] - 128.0 / 255) < 1e-9)
    }

    @Test func savedWithPythonStyleKeysAndMerged() throws {
        var o = Overrides(exposure: 0.5)
        o.blackPoint = 0.3
        o.curves = ["rgb": [[0, 0], [0.5, 0.6], [1, 1]]]
        let json = String(decoding: try JSONEncoder().encode(o), as: UTF8.self)
        #expect(json.contains("\"black_point\"") && json.contains("\"curves\""))
        #expect(try JSONDecoder().decode(Overrides.self, from: Data(json.utf8)) == o)
        var look = Overrides()
        look.shadows = 0.2
        look.curves = ["rgb": [[0, 0.1], [1, 1]], "b": [[0, 0], [0.5, 0.4], [1, 1]]]
        let m = look.merged(with: o)
        #expect(m.shadows == 0.2 && m.blackPoint == 0.3)
        #expect(m.curves?["rgb"] == o.curves?["rgb"] && m.curves?["b"] != nil)
        // straight curves are dropped
        var s = Overrides()
        s.curves = ["g": ToneCurve.identity]
        #expect(s.normalized().isEmpty)
    }
}
