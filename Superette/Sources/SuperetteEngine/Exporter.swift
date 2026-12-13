import AVFoundation
import Metal
import VideoToolbox

public enum ExportPreset: String, CaseIterable, Sendable {
    /// HEVC 10-bit MP4: watching and keeping.
    case highQuality
    /// H.264 8-bit MP4: older devices and TVs.
    case compatible
    /// HEVC 10-bit MP4 at a lower bitrate: sharing.
    case small
    /// ProRes 422 HQ MOV: further editing; large.
    case master

    public var title: String {
        switch self {
        case .highQuality: "High quality (HEVC)"
        case .compatible: "Compatible (H.264)"
        case .small: "Small (HEVC, for sharing)"
        case .master: "Master (ProRes 422 HQ)"
        }
    }

    public var fileExtension: String { self == .master ? "mov" : "mp4" }
    var fileType: AVFileType { self == .master ? .mov : .mp4 }

    var codec: AVVideoCodecType {
        switch self {
        case .highQuality, .small: .hevc
        case .compatible: .h264
        case .master: .proRes422HQ
        }
    }

    var pixelFormat: OSType {
        self == .compatible ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    }

    var profile: String? {
        switch self {
        case .highQuality, .small: kVTProfileLevel_HEVC_Main10_AutoLevel as String
        case .compatible: AVVideoProfileLevelH264HighAutoLevel
        case .master: nil
        }
    }

    /// bits per pixel per frame; about the size of the Python CRF 20 (HEVC) / CRF 18 (H.264) output
    var bitsPerPixel: Double? {
        switch self {
        case .highQuality: 0.30
        case .compatible: 0.45
        case .small: 0.12
        case .master: nil
        }
    }
}

/// What is written into the exported file: title, year and description (with the place).
public struct FilmInfo: Sendable {
    public var title: String
    public var year: String
    public var place: String
    public var description: String

    public init(recipe r: Recipe, name: String) {
        title = r.infoText("title").isEmpty ? name : r.infoText("title")
        year = r.infoText("year")
        place = r.infoText("place")
        description = r.infoText("description")
    }

    /// MP4 takes iTunes-style tags (what players and Photos read there), MOV QuickTime ones.
    func metadataItems(mp4: Bool) -> [AVMetadataItem] {
        func item(_ id: AVMetadataIdentifier, _ v: String) -> AVMetadataItem? {
            guard !v.isEmpty else { return nil }
            let m = AVMutableMetadataItem()
            m.identifier = id
            m.value = v as NSString
            m.extendedLanguageTag = "und"
            return m
        }
        let desc = [place, description].filter { !$0.isEmpty }.joined(separator: " — ")
        if mp4 {
            return [item(.iTunesMetadataSongName, title), item(.iTunesMetadataReleaseDate, year),
                    item(.iTunesMetadataDescription, desc), item(.iTunesMetadataUserComment, desc)].compactMap { $0 }
        }
        return [item(.commonIdentifierTitle, title), item(.commonIdentifierCreationDate, year),
                item(.commonIdentifierDescription, desc)].compactMap { $0 }
    }
}

/// What a film was last exported with: `<name>.export.json` next to its plan. A film
/// counts as changed since export when its recipe no longer matches.
public struct ExportRecord: Codable, Sendable {
    public static let engineVersion = "superette-1"

    public var file: String
    public var date: Date
    public var preset: String
    public var fps: Double
    public var outputFPS: Double?
    public var frames: Int
    public var recipeHash: String
    public var engine: String

    public init(result r: ExportResult, preset: ExportPreset, fps: Double, outputFPS: Double?, recipe: Recipe) {
        self.init(result: r, preset: preset, fps: fps, outputFPS: outputFPS, hash: recipe.contentHash)
    }

    /// `hash`: `Organiser.exportHash` for a film made of scenes from several scans.
    public init(result r: ExportResult, preset: ExportPreset, fps: Double, outputFPS: Double?, hash: String) {
        file = r.url.path
        date = Date()
        self.preset = preset.rawValue
        self.fps = fps
        self.outputFPS = outputFPS
        frames = r.frames
        recipeHash = hash
        engine = Self.engineVersion
    }

    public static func url(forPlan plan: URL) -> URL {
        let f = FilmFiles(plan: plan)
        return f.folder.appendingPathComponent("\(f.name).export.json")
    }

    public func save(forPlan plan: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(self).write(to: Self.url(forPlan: plan), options: .atomic)
    }

    public static func load(forPlan plan: URL) -> ExportRecord? {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: url(forPlan: plan))).flatMap { try? dec.decode(ExportRecord.self, from: $0) }
    }
}

/// Part of one scan that goes into an export.
public struct ExportSegment: @unchecked Sendable {
    public var renderer: Renderer
    public var source: FrameSource
    public var frames: Range<Int>
    public var kept: [Bool]

    public init(renderer: Renderer, source: FrameSource, frames: Range<Int>, kept: [Bool]) {
        self.renderer = renderer
        self.source = source
        self.frames = frames
        self.kept = kept
    }
}

public struct ExportResult: Sendable {
    public var url: URL
    public var frames: Int
    public var duration: Double
    public var seconds: Double
}

/// Renders a whole film to a file: writes `<name>.partial.mp4`, checks frame
/// count and duration, then renames. A file with the final name is always complete.
public enum Exporter {
    public static func partialURL(_ url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("partial").appendingPathExtension(url.pathExtension)
    }

    public static func export(
        renderer: Renderer, source: FrameSource, to url: URL, preset: ExportPreset = .highQuality,
        fps: Double? = nil, outputFPS: Double? = nil, frames range: Range<Int>? = nil, kept: [Bool]? = nil,
        info: FilmInfo? = nil,
        progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> ExportResult {
        let plan = renderer.plan
        let seg = ExportSegment(renderer: renderer, source: source, frames: range ?? 0 ..< plan.frames,
                                kept: kept ?? [Bool](repeating: true, count: plan.frames))
        return try await export(segments: [seg], size: (plan.outputWidth, plan.outputHeight), to: url, preset: preset,
                                fps: fps ?? plan.fps, outputFPS: outputFPS, info: info, progress: progress)
    }

    /// Renders the segments one after another into one file of `size` (scenes
    /// from scans of another size fill it, centred).
    public static func export(
        segments: [ExportSegment], size: (Int, Int), to url: URL, preset: ExportPreset = .highQuality,
        fps: Double, outputFPS: Double? = nil, info: FilmInfo? = nil,
        progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> ExportResult {
        // a standard rate (24/25/30) is reached by showing film frames more than once: speed and duration don't change
        let outFPS = outputFPS ?? fps
        let started = Date()
        let tmp = partialURL(url)
        try? FileManager.default.removeItem(at: tmp)
        let writer = try AVAssetWriter(outputURL: tmp, fileType: preset.fileType)
        let w = size.0 & ~1, h = size.1 & ~1
        let rec709: [String: Any] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        var settings: [String: Any] = [
            AVVideoCodecKey: preset.codec,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoColorPropertiesKey: rec709,
        ]
        if let bpp = preset.bitsPerPixel, let profile = preset.profile {
            settings[AVVideoCompressionPropertiesKey] = [
                // repeated frames cost next to nothing: the bitrate follows the film's own frames
                AVVideoAverageBitRateKey: Int(Double(w * h) * fps * bpp),
                AVVideoProfileLevelKey: profile,
                AVVideoExpectedSourceFrameRateKey: outFPS,
                AVVideoMaxKeyFrameIntervalKey: Int((outFPS * 2).rounded()),
            ]
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let timescale = CMTimeScale((outFPS * 1000).rounded())
        input.mediaTimeScale = timescale
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: preset.pixelFormat,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        writer.add(input)
        if let info { writer.metadata = info.metadataItems(mp4: preset.fileType == .mp4) }
        guard writer.startWriting() else { throw EngineError("can't write \(tmp.lastPathComponent): \(writer.error?.localizedDescription ?? "")") }
        writer.startSession(atSourceTime: .zero)

        let expected = segments.reduce(0) { n, s in n + s.frames.filter { s.kept[$0] }.count }
        var written = 0, appended = 0
        do {
            var inFlight: [MTLCommandBuffer] = []
            var pending: [(CVPixelBuffer, Int)] = []
            func appendDone() throws {
                // keep the GPU a couple of frames ahead of the encoder
                while let cmd = inFlight.first, cmd.status == .completed || inFlight.count > 2 {
                    cmd.waitUntilCompleted()
                    if let e = cmd.error { throw EngineError("GPU error: \(e.localizedDescription)") }
                    inFlight.removeFirst()
                    let (pb, i) = pending.removeFirst()
                    // output frames showing film frame `written`: those starting in [written, written + 1) / fps
                    let copies = Int((Double(written + 1) * outFPS / fps - 1e-9).rounded(.down)) - Int((Double(written) * outFPS / fps - 1e-9).rounded(.down))
                    for _ in 0 ..< copies {
                        while !input.isReadyForMoreMediaData {
                            if writer.status == .failed { throw writer.error ?? EngineError("encoder failed") }
                            try await_(0.002)
                        }
                        let t = CMTime(value: CMTimeValue(appended) * 1000, timescale: timescale)
                        guard adaptor.append(pb, withPresentationTime: t) else {
                            throw EngineError("encoder refused frame \(i): \(writer.error?.localizedDescription ?? "")")
                        }
                        appended += 1
                    }
                    written += 1
                    progress(written, expected)
                }
            }
            for seg in segments where !seg.frames.isEmpty {
                let range = seg.frames
                let reader = try seg.source.reader(from: range.lowerBound, to: range.upperBound - 1)
                var seen = 0
                while let (i, pb) = reader.next() {
                    try Task.checkCancellation()
                    guard i == range.lowerBound + seen else {
                        throw EngineError("frame \(range.lowerBound + seen) missing in the scan (got \(i))")
                    }
                    seen += 1
                    if !seg.kept[i] {  // left out (blank film)
                        if i == range.upperBound - 1 { break }
                        continue
                    }
                    guard let pool = adaptor.pixelBufferPool else { throw EngineError("encoder has no buffer pool") }
                    var out: CVPixelBuffer?
                    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
                    guard let out, let cmd = seg.renderer.queue.makeCommandBuffer() else { throw EngineError("out of buffers") }
                    try seg.renderer.encodeYUV(cmd, source: pb, frame: i, into: out)
                    cmd.commit()
                    inFlight.append(cmd)
                    pending.append((out, i))
                    try appendDone()
                    if i == range.upperBound - 1 { break }
                }
                if let e = reader.error { throw EngineError("decoding failed: \(e.localizedDescription)") }
                guard seen == range.count else {
                    throw EngineError("only \(seen) of \(range.count) frames could be read from the scan")
                }
            }
            while let last = inFlight.last {
                await last.completed()
                try appendDone()
            }
            guard written == expected else { throw EngineError("wrote \(written) of \(expected) frames") }
            input.markAsFinished()
            await writer.finishWriting()
            if writer.status != .completed { throw writer.error ?? EngineError("writing failed") }

            let (count, duration) = try await countFrames(tmp)
            let want = Double(written) / fps
            guard count == appended, abs(duration - want) <= 2 / fps else {
                throw EngineError(String(format: "output check failed: %d frames, %.2fs (expected %d frames, %.2fs)", count, duration, appended, want))
            }
            if FileManager.default.fileExists(atPath: url.path) { _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp) }
            else { try FileManager.default.moveItem(at: tmp, to: url) }
            return ExportResult(url: url, frames: count, duration: duration, seconds: Date().timeIntervalSince(started))
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    /// Film `x` as the organiser sees it: its scenes in order, each from its own
    /// scan with that film's colour, at `x`'s speed and picture size.
    public static func segments(of x: String, organiser o: Organiser) async throws -> (segments: [ExportSegment], size: (Int, Int), fps: Double) {
        let seq = o.sequence(of: x)
        guard let fx = o.films[x], let first = seq.first.flatMap({ o.films[$0.film] }) else { throw EngineError("\(x): no scenes to export") }
        var loaded: [String: (FilmPlan, Renderer, FrameSource, [Bool])] = [:]
        var segs: [ExportSegment] = []
        for s in seq {
            guard let f = o.films[s.film], let k = f.index(of: s.start) else { continue }
            if loaded[s.film] == nil {
                let plan = try FilmPlan.load(f.plan)
                let r = try Renderer(plan: plan)
                for j in plan.scenes.indices { try r.setColor(scene: j, overrides: f.recipe.effective(j, of: plan)) }
                loaded[s.film] = (plan, r, try await FrameSource(url: plan.sourceURL), f.recipe.keptFrames(of: plan))
            }
            let (_, r, src, kept) = loaded[s.film]!
            let range = f.range(k)
            // scenes that follow each other in the same scan: one read
            if let last = segs.last, last.renderer === r, last.frames.upperBound == range.lowerBound {
                segs[segs.count - 1].frames = last.frames.lowerBound ..< range.upperBound
            } else {
                segs.append(ExportSegment(renderer: r, source: src, frames: range, kept: kept))
            }
        }
        let own = seq.contains { $0.film == x } ? fx : first
        return (segs, (own.outputSize[0], own.outputSize[1]), fx.fps)
    }

    /// Frames and duration of a written file (reads packets, no decoding).
    public static func countFrames(_ url: URL) async throws -> (Int, Double) {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw EngineError("no video in output") }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(out)
        reader.startReading()
        var n = 0
        while let sb = out.copyNextSampleBuffer() { n += CMSampleBufferGetNumSamples(sb) }
        if reader.status == .failed { throw EngineError("output doesn't decode: \(reader.error?.localizedDescription ?? "")") }
        return (n, try await asset.load(.duration).seconds)
    }
}

private func await_(_ seconds: Double) throws {
    try Task.checkCancellation()
    Thread.sleep(forTimeInterval: seconds)
}
