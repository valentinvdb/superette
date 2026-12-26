import CryptoKit
import Foundation
import Testing
@testable import SuperetteEngine

struct ReviewTests {
    func oldHash(_ r: Recipe) -> String {
        // contentHash as it was before review marks existed, when a normal framing wasn't written out
        var r = r.normalized()
        #expect(r.framing == "normal")
        r.framing = nil
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let data = (try? enc.encode(r)) ?? Data()
        return SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    @Test func earlierExportRecordsStillMatch() {
        var r = Recipe()
        r.framingMode = .normal
        r.stability = "light"
        r.dismiss = ["120": ["shake"]]
        #expect(r.legacyContentHash == oldHash(r))
        r.reviewed = true
        #expect(r.legacyContentHash != oldHash(r))  // the old hash would have seen the mark
        var plain = r
        plain.reviewed = nil
        #expect(r.legacyContentHash == oldHash(plain))
    }

    @Test func reviewMarksDontChangeTheFilm() {
        var a = Recipe()
        a.stability = "light"
        var b = a
        b.reviewed = true
        b.dismiss = ["50": ["dark"]]
        #expect(a.contentHash == b.contentHash)
        b.stability = "strong"
        #expect(a.contentHash != b.contentHash)
    }

    @Test func checkAndFlagAgain() {
        var r = Recipe()
        r.dismiss = ["10": ["dark"], "500": ["shake"]]
        r.setChecked(true, codes: ["dark", "shake"], scene: 0 ..< 100)
        #expect(r.dismiss == ["10": ["dark", "shake"], "500": ["shake"]])
        r.setChecked(false, codes: ["dark", "shake"], scene: 0 ..< 100)
        #expect(r.dismiss == ["500": ["shake"]])
        r.setChecked(true, codes: ["blur"], scene: 200 ..< 300)
        #expect(r.dismiss?["250"] == ["blur"])
    }
}
