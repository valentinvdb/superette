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
      write finished frames as PNG
  superette-cli export PLAN [-o FILE] [--frames A-B] [--preset highQuality|compatible|small|master] [--rate 25]
      render the film (or a frame range) to a verified MP4

  superette-cli thumbs PLAN [-o DIR]
      one thumbnail per scene (middle frame), as in the app's scene list
  superette-cli analyse SCAN [-o FILE.analysis]
      native analysis of a scan (sprocket, crop, scenes, colour statistics, motion)
  superette-cli plan SCAN [-o DIR] [--analysis FILE]
      analysis (cached in DIR) and plan: writes DIR/<name>.plan.json, applying
      DIR/<name>.recipe.json; DIR defaults to a "processed" folder near the scan

PLAN is a <name>.plan.json (from `plan`); its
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

func export(_ film: Film, out: URL, range: Range<Int>?, preset: ExportPreset, rate: Double?) async throws {
    print("\(film.files.name): \(film.plan.frames) frames, \(film.plan.outputWidth)x\(film.plan.outputHeight) at \(film.fps) fps")
    let last = LockedInt()
    let report: @Sendable (Int, Int) -> Void = { done, total in
        if done == total || done - last.value >= 100 {
            last.value = done
            print("  \(done)/\(total)", terminator: done == total ? "\n" : "\r")
            fflush(stdout)
        }
    }
    let title = Organiser.load(folder: film.files.folder).title(of: film.files.name)
    let info = FilmInfo(recipe: film.recipe, name: title.isEmpty ? film.files.name : title)
    let r: ExportResult
    if let range {
        r = try await Exporter.export(renderer: film.renderer, source: film.source, to: out, preset: preset, fps: film.fps,
                                      outputFPS: rate, frames: range, kept: film.recipe.keptFrames(of: film.plan),
                                      info: info, progress: report)
    } else {
        // the whole film as organised with the films next to it (scene order, scenes moved between films)
        let o = Organiser.load(folder: film.files.folder)
        let seq = o.sequence(of: film.files.name)
        let others = Set(seq.map(\.film)).subtracting([film.files.name])
        print("  \(seq.count) scenes" + (others.isEmpty ? "" : ", some from \(others.sorted().joined(separator: ", "))"))
        let (segs, size, fps) = try await Exporter.segments(of: film.files.name, organiser: o)
        r = try await Exporter.export(segments: segs, size: size, to: out, preset: preset, fps: fps, outputFPS: rate,
                                      info: info, progress: report)
        try? ExportRecord(result: r, preset: preset, fps: fps, outputFPS: rate, hash: o.exportHash(film.files.name)).save(forPlan: film.files.plan)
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
let rateArg = option(&args, "--rate")
let analysisArg = option(&args, "--analysis")

if command == "analyse" || command == "plan" {
    let scan = planURL
    do {
        if command == "analyse" {
            let t0 = Date()
            let an = try await FilmAnalysis.run(scan: scan) { f, what in
                print(String(format: "  %3.0f%%  %@", f * 100, what), terminator: "\r"); fflush(stdout)
            }
            let dt = Date().timeIntervalSince(t0)
            let g = an.header.geometry
            print(String(format: "\n%d frames in %.1f s (%.0f fps)", an.frames, dt, Double(an.frames) / dt))
            print("sprocket: \(g.sprocket.side) side, height \(g.sprocket.height)px; crop \(g.crop.w)x\(g.crop.h), borders \(g.crop.borderFound ? "found" : "NOT found")")
            let out = URL(fileURLWithPath: outArg ?? ScanFiles(scan: scan, folder: URL(fileURLWithPath: ".")).name + ".analysis")
            try an.save(out)
            print("-> \(out.path)")
        } else {
            let folder = outArg.map { URL(fileURLWithPath: $0) } ?? ScanFiles.defaultFolder(for: scan)
            let files = ScanFiles(scan: scan, folder: folder)
            let t0 = Date()
            let plan: FilmPlan
            if let a = analysisArg {  // a given analysis, not the cache
                let an = try FilmAnalysis.load(URL(fileURLWithPath: a))
                plan = PlanBuilder.build(an, scan: scan, recipe: try Recipe.load(files.recipe))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try writePlan(plan, to: files.plan)
            } else {
                plan = try await files.prepare { f, what in
                    print(String(format: "  %3.0f%%  %@", f * 100, what), terminator: "\r"); fflush(stdout)
                }
            }
            let recipe = (try? Recipe.load(files.recipe)) ?? Recipe()
            let flagged = plan.scenes.indices.filter { k in
                let seen = recipe.dismissed(inScene: k, of: plan)
                return plan.scenes[k].flags.contains { !seen.contains($0.code) }
            }.count
            print(String(format: "\n%d scenes (%d flagged for review), output %dx%d, trim %d/%d/%d/%d; %.1f s",
                         plan.scenes.count, flagged, plan.outputWidth, plan.outputHeight,
                         plan.trim.left, plan.trim.right, plan.trim.top, plan.trim.bottom, Date().timeIntervalSince(t0)))
            print("-> \(files.plan.path)")
        }
    } catch {
        fail("\(error.localizedDescription) \((error as NSError).userInfo)")
    }
    exit(0)
}

// a film made of scenes from the scans (`<name>.film.json`): exported as organised
if command == "export", planURL.lastPathComponent.hasSuffix(".film.json") {
    do {
        let folder = planURL.deletingLastPathComponent()
        let name = String(planURL.lastPathComponent.dropLast(".film.json".count))
        let o = Organiser.load(folder: folder)
        guard let f = o.films[name] else { fail("\(name): not found") }
        guard let preset = ExportPreset(rawValue: presetArg ?? "highQuality") else { fail("unknown preset \(presetArg!)") }
        let rate = rateArg.flatMap(Double.init)
        let (segs, size, fps) = try await Exporter.segments(of: name, organiser: o)
        let files = FilmFiles(plan: f.plan)
        let out = outArg.map { URL(fileURLWithPath: $0) } ?? files.output(fps: rate ?? fps, ext: preset.fileExtension, title: f.recipe.infoText("title"))
        print("\(name): \(o.sequence(of: name).count) scenes from \(Set(o.sequence(of: name).map(\.film)).sorted().joined(separator: ", "))")
        let r = try await Exporter.export(segments: segs, size: size, to: out, preset: preset, fps: fps, outputFPS: rate,
                                          info: FilmInfo(recipe: f.recipe, name: name)) { _, _ in }
        try? ExportRecord(result: r, preset: preset, fps: fps, outputFPS: rate, hash: o.exportHash(name)).save(forPlan: f.plan)
        print(String(format: "checked: %d frames, %.1fs -> %@", r.frames, r.duration, r.url.path))
    } catch {
        fail("\(error.localizedDescription) \((error as NSError).userInfo)")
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
        let rate = rateArg.flatMap(Double.init)
        if rateArg != nil, rate == nil || rate! < film.fps { fail("--rate needs a frame rate at least the film's (\(film.fps))") }
        let out = outArg.map { URL(fileURLWithPath: $0) } ?? film.files.output(fps: rate ?? film.fps, ext: preset.fileExtension,
                                                                                          title: Organiser.load(folder: film.files.folder).title(of: film.files.name))
        try await export(film, out: out, range: range, preset: preset, rate: rate)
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
    fail("\(error.localizedDescription) \((error as NSError).userInfo)")
}
