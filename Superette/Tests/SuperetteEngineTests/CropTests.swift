import Metal
import simd
@testable import SuperetteEngine
import Testing

struct CropTests {
    /// A 100x80 scan; the picture is the scan moved by (-10, -20), then trimmed by 5 and 4.
    func renderer() throws -> Renderer {
        try Renderer(plan: FilmPlan(
            format: "superette-plan", version: 1, source: "/x.mp4", scanSize: [100, 80], sourceFrames: 1, fps: 18,
            frames: 1, pictureSize: [70, 50], trim: .init(left: 5, right: 5, top: 4, bottom: 4), outputSize: [60, 42],
            saturation: 1, matrices: [[1, 0, -10, 0, 1, -20]], origins: [[10, 20]], gains: [1],
            scenes: [.init(start: 0, autoLUT: SceneColor.identity, flags: [])]))
    }

    @Test func cornersAreThePictureOnTheScan() throws {
        let c = try renderer().cropCorners(frame: 0)
        let want: [SIMD2<Double>] = [[15, 24], [75, 24], [15, 66], [75, 66]]
        for (a, b) in zip(c, want) { #expect(simd_distance(a, b) < 1e-3) }
    }

    @Test func thinLinesOnTheEdgesOnly() throws {
        let r = try renderer()
        // the scan at 4 drawable pixels per scan pixel, filling the drawable
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 400, height: 320, mipmapped: false)
        d.usage = [.renderTarget]
        d.storageMode = .shared
        let tex = try #require(r.device.makeTexture(descriptor: d))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = tex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0.4, green: 0.4, blue: 0.4, alpha: 1)
        pass.colorAttachments[0].storeAction = .store
        let cmd = try #require(r.queue.makeCommandBuffer())
        let enc = try #require(cmd.makeRenderCommandEncoder(descriptor: pass))
        try r.drawCropMarks(enc, frame: 0, scan: (100, 80), half: [1, 1], drawable: (400, 320), line: 2, format: .bgra8Unorm)
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        var b = [UInt8](repeating: 0, count: 400 * 320 * 4)
        tex.getBytes(&b, bytesPerRow: 1600, from: MTLRegionMake2D(0, 0, 400, 320), mipmapLevel: 0)
        let row = (0 ..< 400).map { b[(160 * 400 + $0) * 4] }, column = (0 ..< 320).map { b[($0 * 400 + 200) * 4] }
        // white, two pixels wide, on each edge
        #expect(row.indices.filter { row[$0] > 200 } == [59, 60, 299, 300])
        #expect(column.indices.filter { column[$0] > 200 } == [95, 96, 263, 264])
        // the dark rim is one pixel on each side; everything else is untouched
        #expect(row.indices.filter { row[$0] < 90 } == [58, 61, 298, 301])
        #expect(row.filter { $0 == 102 }.count == 392)
    }
}
