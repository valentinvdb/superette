import Foundation
import Testing
@testable import SuperetteEngine

struct PlanTests {
    @Test func pchipMatchesScipy() {
        // scipy.interpolate.PchipInterpolator(xs, ys, extrapolate=True)
        let f = Pchip([0, 0.12, 0.45, 0.8, 1.0, 1.5], [0, 0.10, 0.47, 0.79, 1.0, 1.5])
        let expected = [-0.073011042085, 0.039129172157, 0.299922140773, 0.609197053874, 0.893891517664, 1.203728271728, 1.689132867133]
        for (v, e) in zip([-0.1, 0.05, 0.3, 0.6, 0.9, 1.2, 1.7], expected) { #expect(abs(f(v) - e) < 1e-9) }
        let line = Pchip([0, 1, 1.5], [0, 1, 1.5])
        #expect(abs(line(0.3) - 0.3) < 1e-12 && abs(line(1.2) - 1.2) < 1e-12)
    }

    @Test func bandedCholeskySolves() {
        let n = 9
        let d = (0 ..< n).map { 10 + Double($0) }, e = [Double](repeating: -3, count: n - 1), f = [Double](repeating: 1, count: n - 2)
        let x = (0 ..< n).map { sin(Double($0)) }
        // b = A x
        let b = (0 ..< n).map { i -> Double in
            var s = d[i] * x[i]
            if i >= 1 { s += e[i - 1] * x[i - 1] }
            if i + 1 < n { s += e[i] * x[i + 1] }
            if i >= 2 { s += f[i - 2] * x[i - 2] }
            if i + 2 < n { s += f[i] * x[i + 2] }
            return s
        }
        let y = BandedCholesky(diag: d, off1: e, off2: f).solve(b)
        for i in 0 ..< n { #expect(abs(y[i] - x[i]) < 1e-12) }
    }

    @Test func corridorKeepsStillShotsStill() {
        // a still shot with shake: the steadied path (trajectory + correction) is nearly flat
        let t = (0 ..< 120).map { 4 * sin(Double($0) * 1.7) }
        let c = smoothInCorridor(t, lo: .init(repeating: -20, count: 120), hi: .init(repeating: 20, count: 120), strength: 30)
        let path = zip(t, c).map(+)
        #expect((path.max()! - path.min()!) < 0.5)
    }

    @Test func scanNames() {
        let f = ScanFiles(scan: URL(fileURLWithPath: "/a/raw/1990 film_18fps.mp4"), folder: URL(fileURLWithPath: "/a/processed"))
        #expect(f.name == "1990 film")
        #expect(f.plan.lastPathComponent == "1990 film.plan.json")
    }
}
