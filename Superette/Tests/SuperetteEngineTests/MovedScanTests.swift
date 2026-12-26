import Foundation
import Testing
@testable import SuperetteEngine

@Suite struct MovedScanTests {
    @Test func aPlanFollowsItsScanToAnotherFolder() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        for d in ["raw/converted", "processed"] { try fm.createDirectory(at: dir.appendingPathComponent(d), withIntermediateDirectories: true) }
        let old = dir.appendingPathComponent("raw/converted/garden_18fps.mp4"), new = dir.appendingPathComponent("raw/garden_18fps.mp4")
        try Data("scan".utf8).write(to: old)
        let processed = dir.appendingPathComponent("processed")
        let before = ScanFiles(scan: old, folder: processed), after = ScanFiles(scan: new, folder: processed)
        var an = try FramingTests().analysis()
        an.header.version = FilmAnalysis.version
        an.header.key = try FilmAnalysis.Key(scan: old)
        try an.save(before.analysis)
        try writePlan(PlanBuilder.build(an, scan: old, recipe: Recipe()), to: before.plan)
        #expect(try before.loadPlan()?.source == old.path)

        // the scan is still where the plan says: a copy elsewhere changes nothing
        try fm.copyItem(at: old, to: new)
        #expect(try after.loadPlan()?.source == old.path)

        try fm.removeItem(at: new)
        try fm.moveItem(at: old, to: new)
        #expect(try after.loadPlan()?.source == new.path)
        #expect(try FilmPlan.load(after.plan).source == new.path)

        // another file under the same name isn't that scan
        try Data("something else".utf8).write(to: new)
        #expect(try after.loadPlan() == nil)
    }
}
