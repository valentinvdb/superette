import Foundation
import Testing
@testable import SuperetteEngine

/// Values from the former Python tool (`color.adjust`), for the same synthetic curves.
struct ColorTests {
    let base: [[Double]] = (0 ..< 256).map { Double($0) / 255 }.reduce(into: [[], [], []]) { r, x in
        r[0].append(pow(x, 1.1) * 1.05)
        r[1].append(pow(x, 0.95))
        r[2].append(pow(x, 0.9) * 0.98)
    }
    let idx = [0, 17, 64, 128, 200, 255]

    func check(_ o: Overrides, _ want: [[Double]]) {
        let out = SceneColor.adjust(base, o)
        for c in 0 ..< 3 {
            for (j, i) in idx.enumerated() {
                #expect(abs(out[c][i] - want[c][j]) < 1e-5, "channel \(c) level \(i): \(out[c][i]) vs \(want[c][j])")
            }
        }
    }

    @Test func allSliders() {
        check(Overrides(strength: 0.6, warmth: 0.8, tint: -0.3, exposure: 0.5, contrast: 0.4), [
            [0.0, 0.056189, 0.243205, 0.577121, 0.865841, 1.0],
            [0.0, 0.10813, 0.338232, 0.651497, 0.883339, 1.0],
            [0.0, 0.155, 0.403155, 0.695745, 0.896496, 0.994809],
        ])
    }

    @Test func lessContrastDarker() {
        check(Overrides(exposure: -1, contrast: -0.5), [
            [0.1125, 0.120056, 0.18698, 0.3589, 0.644843, 0.922175],
            [0.1125, 0.125739, 0.208021, 0.38094, 0.634627, 0.8625],
            [0.1125, 0.128362, 0.215642, 0.387014, 0.628069, 0.839097],
        ])
    }

    @Test func coolerMagenta() {
        check(Overrides(warmth: -1.5, tint: 1.2), [
            [0.0, 0.090478, 0.299123, 0.558958, 0.835998, 1.0],
            [0.0, 0.041168, 0.196235, 0.444006, 0.751119, 1.0],
            [0.0, 0.030514, 0.166066, 0.402714, 0.712359, 0.97172],
        ])
    }

    @Test func noOverridesIsIdentity() {
        #expect(SceneColor.adjust(base, Overrides()) == base.map { $0.map { max($0, 0) } })
    }
}

struct RecipeTests {
    func plan() -> FilmPlan {
        let lut = SceneColor.identity
        let scene = { (s: Int) in FilmPlan.Scene(start: s, autoLUT: lut, flags: []) }
        return FilmPlan(format: "superette-plan", version: 1, source: "/x.mp4", scanSize: [4, 4], sourceFrames: 300, fps: 18,
                        frames: 300, pictureSize: [4, 4], trim: .init(left: 0, right: 0, top: 0, bottom: 0), outputSize: [4, 4],
                        saturation: 1.05, matrices: [], origins: [], gains: [], scenes: [scene(0), scene(100), scene(200)])
    }

    @Test func lookAndSceneMerge() {
        let p = plan()
        var r = Recipe()
        r.look = Overrides(strength: 0.8, warmth: 0.2)
        r.scenes = ["150": Overrides(strength: 0.5, warmth: 0.3, exposure: 0.1)]
        let e = r.effective(1, of: p)
        #expect(e.strength == 0.5)
        #expect(abs(e.warmth! - 0.5) < 1e-9)
        #expect(e.exposure == 0.1)
        #expect(r.effective(0, of: p) == Overrides(strength: 0.8, warmth: 0.2))
    }

    @Test func editKeepsAnchorAndNewAnchorIsMiddle() {
        let p = plan()
        var r = Recipe()
        r.scenes = ["120": Overrides(warmth: 1)]
        r.setSceneOverrides(Overrides(tint: 0.5), scene: 1, of: p)
        #expect(r.scenes == ["120": Overrides(tint: 0.5)])
        r.setSceneOverrides(Overrides(exposure: 0.2), scene: 2, of: p)
        #expect(r.scenes?["250"] == Overrides(exposure: 0.2))
    }

    @Test func saveDropsDefaultsAndRoundTrips() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("recipe-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var r = Recipe()
        r.fps = 16
        r.info = ["year": .number(1987), "place": .string("the seaside")]
        r.scenes = ["10": Overrides(strength: 1, warmth: 0), "150": Overrides(warmth: 0.4)]
        try r.save(url)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("\"year\" : 1987"))
        #expect(!text.contains("\"10\""))
        let back = try Recipe.load(url)
        #expect(back.scenes == ["150": Overrides(warmth: 0.4)])
        #expect(back.fps == 16)
        try Recipe().save(url)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
