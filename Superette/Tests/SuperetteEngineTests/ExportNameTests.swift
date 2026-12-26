import Foundation
import Testing
@testable import SuperetteEngine

@Suite struct ExportNameTests {
    @Test func theFormatIsInTheNameAndTheSpeedIsNot() {
        let f = FilmFiles(plan: URL(fileURLWithPath: "/a/processed/1990_garden.plan.json"))
        #expect(f.output(.highQuality).lastPathComponent == "1990_garden (Archive).mp4")
        #expect(f.output(.compatible, title: "Garden: spring").lastPathComponent == "Garden- spring (Sharing).mp4")
        #expect(f.output(.master).lastPathComponent == "1990_garden (ProRes).mov")
        #expect(Set(ExportPreset.allCases.map { f.output($0) }).count == ExportPreset.allCases.count)
    }

    @Test func exportsOfEarlierVersionsAreStillFound() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = FilmFiles(plan: dir.appendingPathComponent("garden.plan.json"))
        for n in ["garden_party_18fps.mp4", "garden (Archive).partial.mp4", "garden (2).mp4"] { try Data().write(to: dir.appendingPathComponent(n)) }
        #expect(f.latestOutput() == nil)
        try Data().write(to: dir.appendingPathComponent("garden_18fps.mp4"))
        #expect(f.latestOutput()?.0.lastPathComponent == "garden_18fps.mp4")
        let new = dir.appendingPathComponent("garden (Sharing).mp4")
        try Data().write(to: new)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: new.path)
        #expect(f.latestOutput()?.0.lastPathComponent == "garden (Sharing).mp4")
    }
}
