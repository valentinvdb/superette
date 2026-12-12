import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Metal
import SuperetteEngine
import UniformTypeIdentifiers

let usage = """
superette-cli: the Superette engine without the app

  superette-cli frame  PLAN FRAME [FRAME ...] [-o DIR] [--mode restored|before|original]
      write finished frames as PNG (to compare with tools/reference_frame.py)
  superette-cli export PLAN [-o FILE] [--frames A-B] [--preset highQuality|compatible]
      render the film (or a frame range) to a verified MP4

  superette-cli thumbs PLAN [-o DIR]
      one thumbnail per scene (middle frame), as in the app's scene list
  superette-cli analyse SCAN [-o FILE.json] [--geometry PASS1.json]
      native analysis (so far: sprocket tracking and crop), written as JSON

PLAN is a <name>.plan.json written by `super8 --preview-only`; its
<name>.recipe.json is applied if present.
"""

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("error: \(msg)\n".utf8))
    exit(1)
}

func option(_ args: inout [String], _ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]
    args.removeSubrange(i ... i + 1)
    return v
}

func writePNG(_ tex: MTLTexture, to url: URL) throws {
    let w = tex.width, h = tex.height
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    tex.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
    let provider = CGDataProvider(data: Data(bytes) as CFData)!
    let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw EngineError("can't write \(url.path)")
    }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else { throw EngineError("can't write \(url.path)") }
}

func frames(_ film: Film, _ indices: [Int], out: URL, mode: ViewMode) throws {
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let r = film.renderer
    for i in indices {
        let t0 = Date()
        guard let pb = try film.source.frame(i) else { fail("frame \(i) not found in the scan") }
        let (w, h) = r.outputSize(mode, scan: (CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb)))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.shaderWrite, .shaderRead]
        d.storageMode = .shared
        let tex = r.device.makeTexture(descriptor: d)!
        let cmd = r.queue.makeCommandBuffer()!
        try r.encodeRGB(cmd, source: pb, frame: i, mode: mode, into: tex)
        cmd.commit()
        cmd.waitUntilCompleted()
        let url = out.appendingPathComponent(String(format: "%@_%05d.png", film.files.name, i))
        try writePNG(tex, to: url)
        print(url.path, String(format: "(%.0f ms)", Date().timeIntervalSince(t0) * 1000))
    }
}

func export(_ film: Film, out: URL, range: Range<Int>?, preset: ExportPreset) async throws {
    print("\(film.files.name): \(film.plan.frames) frames, \(film.plan.outputWidth)x\(film.plan.outputHeight) at \(film.fps) fps")
    let last = LockedInt()
    let r = try await Exporter.export(renderer: film.renderer, source: film.source, to: out, preset: preset, fps: film.fps,
                                      frames: range, kept: film.recipe.keptFrames(of: film.plan)) { done, total in
        if done == total || done - last.value >= 100 {
            last.value = done
            print("  \(done)/\(total)", terminator: done == total ? "\n" : "\r")
            fflush(stdout)
        }
    }
    let size = (try? FileManager.default.attributesOfItem(atPath: r.url.path)[.size] as? Int) ?? 0
    print(String(format: "checked: %d frames, %.1fs; %.1f MB; %.1f s (%.1f fps)", r.frames, r.duration,
                 Double(size) / 1e6, r.seconds, Double(r.frames) / r.seconds))
    print("-> \(r.url.path)")
}

final class LockedInt: @unchecked Sendable {
    var value = 0
}

var args = Array(CommandLine.arguments.dropFirst())
guard args.count >= 2 else { print(usage); exit(args.first == "-h" || args.first == "--help" ? 0 : 1) }
let command = args.removeFirst()
let planURL = URL(fileURLWithPath: args.removeFirst())
let outArg = option(&args, "-o")
let modeArg = option(&args, "--mode")
let framesArg = option(&args, "--frames")
let presetArg = option(&args, "--preset")
let geometryArg = option(&args, "--geometry")

if command == "analyse" {
    do {
        let source = try await FrameSource(url: planURL)
        let t0 = Date()
        // --geometry FILE.json: reuse a pass-1 result (e.g. the Python one, to test pass 2 on its own)
        let g = try geometryArg.map { try JSONDecoder().decode(GeometryResult.self, from: Data(contentsOf: URL(fileURLWithPath: $0))) }
            ?? analyseGeometry(source, converter: try ScanConverter()) { done, total in
                if done % 200 == 0 || done == total { print("  pass 1: \(done)/\(total)", terminator: "\r"); fflush(stdout) }
            }
        let dt = Date().timeIntervalSince(t0)
        print(String(format: "\n%d frames in %.1f s (%.0f fps)", g.centers.count, dt, Double(g.centers.count) / dt))
        print("sprocket: \(g.sprocket.side) side, x \(g.sprocket.x0)-\(g.sprocket.x1), height \(g.sprocket.height)px")
        print("tracked on \(Int(Double(g.valid.filter { $0 }.count) / Double(g.valid.count) * 100))% of frames; crop \(g.crop.w)x\(g.crop.h), borders \(g.crop.borderFound ? "found" : "NOT found")")
        let t1 = Date()
        let st = try analyseStatistics(source, converter: try ScanConverter(), geometry: g) { done, total in
            if done % 200 == 0 || done == total { print("  pass 2: \(done)/\(total)", terminator: "\r"); fflush(stdout) }
        }
        let dt2 = Date().timeIntervalSince(t1)
        let cuts = detectCuts(st.diff)
        print(String(format: "\npass 2 (statistics, motion): %.1f s (%.0f fps); %d scenes", dt2, Double(st.diff.count) / dt2, cuts.count))
        struct Out: Encodable { let geometry: GeometryResult; let diff: [Double]; let cuts: [Int]; let thumbSize: [Int]; let motion: [[Double]] }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let out = URL(fileURLWithPath: outArg ?? "analysis.json")
        try enc.encode(Out(geometry: g, diff: st.diff, cuts: cuts, thumbSize: st.thumbSize, motion: st.motion)).write(to: out)
        // bulky arrays as raw binary next to it: int32 (n, 3, 256) and uint8 (n, h, w, 3)
        try st.hists.flatMap { $0.flatMap { $0 } }.withUnsafeBytes { Data($0) }.write(to: out.deletingPathExtension().appendingPathExtension("hists.bin"))
        try Data(st.thumbs.flatMap { $0 }).write(to: out.deletingPathExtension().appendingPathExtension("thumbs.bin"))
        print("-> \(out.path)")
    } catch {
        fail("\(error.localizedDescription)")
    }
    exit(0)
}

do {
    let film = try await Film(plan: planURL)
    switch command {
    case "frame":
        guard let mode = ViewMode(rawValue: modeArg ?? "restored") else { fail("unknown mode \(modeArg!)") }
        let idx = args.compactMap(Int.init)
        guard !idx.isEmpty, idx.count == args.count else { fail("frame numbers expected, got \(args)") }
        try frames(film, idx, out: URL(fileURLWithPath: outArg ?? "frames"), mode: mode)
    case "export":
        var range: Range<Int>?
        if let f = framesArg {
            let p = f.split(separator: "-").compactMap { Int($0) }
            guard p.count == 2, p[0] <= p[1], p[1] < film.plan.frames else { fail("--frames A-B with 0 <= A <= B < \(film.plan.frames)") }
            range = p[0] ..< p[1] + 1
        }
        guard let preset = ExportPreset(rawValue: presetArg ?? "highQuality") else { fail("unknown preset \(presetArg!)") }
        let out = outArg.map { URL(fileURLWithPath: $0) } ?? film.files.output(fps: film.fps)
        try await export(film, out: out, range: range, preset: preset)
    case "thumbs":
        let dir = URL(fileURLWithPath: outArg ?? "thumbs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let t0 = Date()
        for k in film.plan.scenes.indices {
            let r = film.plan.range(ofScene: k), i = (r.lowerBound + r.upperBound - 1) / 2
            guard let pb = try film.source.frame(i) else { continue }
            let img = try film.renderer.thumbnail(source: pb, frame: i)
            let url = dir.appendingPathComponent(String(format: "scene_%03d.png", k + 1))
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { continue }
            CGImageDestinationAddImage(dest, img, nil)
            CGImageDestinationFinalize(dest)
        }
        print(String(format: "%d thumbnails in %.1f s -> %@", film.plan.scenes.count, Date().timeIntervalSince(t0), dir.path))
    default:
        print(usage)
        exit(1)
    }
} catch {
    fail("\(error.localizedDescription)")
}
