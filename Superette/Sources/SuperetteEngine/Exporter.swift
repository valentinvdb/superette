import AVFoundation
import Metal
import VideoToolbox

public enum ExportPreset: String, CaseIterable, Sendable {
    /// HEVC 10-bit: watching and keeping.
    case highQuality
    /// H.264 8-bit: older devices and TVs.
    case compatible

    var codec: AVVideoCodecType { self == .highQuality ? .hevc : .h264 }
    var pixelFormat: OSType {
        self == .highQuality ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }
    var profile: String { self == .highQuality ? kVTProfileLevel_HEVC_Main10_AutoLevel as String : AVVideoProfileLevelH264HighAutoLevel }
    /// bits per pixel per frame; about the size of the Python CRF 20 (HEVC) / CRF 18 (H.264) output
    var bitsPerPixel: Double { self == .highQuality ? 0.30 : 0.45 }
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
        fps: Double? = nil, frames range: Range<Int>? = nil, kept: [Bool]? = nil, progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> ExportResult {
        let plan = renderer.plan
        let fps = fps ?? plan.fps
        let range = range ?? 0 ..< plan.frames
        let started = Date()
        let tmp = partialURL(url)
        try? FileManager.default.removeItem(at: tmp)
        let writer = try AVAssetWriter(outputURL: tmp, fileType: .mp4)
        let w = plan.outputWidth, h = plan.outputHeight
        let rec709: [String: Any] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: preset.codec,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoColorPropertiesKey: rec709,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(Double(w * h) * fps * preset.bitsPerPixel),
                AVVideoProfileLevelKey: preset.profile,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: Int((fps * 2).rounded()),
            ],
        ])
        input.expectsMediaDataInRealTime = false
        let timescale = CMTimeScale((fps * 1000).rounded())
        input.mediaTimeScale = timescale
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: preset.pixelFormat,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        writer.add(input)
        guard writer.startWriting() else { throw EngineError("can't write \(tmp.lastPathComponent): \(writer.error?.localizedDescription ?? "")") }
        writer.startSession(atSourceTime: .zero)

        let keep = kept ?? [Bool](repeating: true, count: plan.frames)
        let expected = range.filter { keep[$0] }.count
        var written = 0, seen = 0
        do {
            let reader = try source.reader(from: range.lowerBound, to: range.upperBound - 1)
            var inFlight: [MTLCommandBuffer] = []
            var pending: [(CVPixelBuffer, Int)] = []
            func appendDone() throws {
                // keep the GPU a couple of frames ahead of the encoder
                while let cmd = inFlight.first, cmd.status == .completed || inFlight.count > 2 {
                    cmd.waitUntilCompleted()
                    if let e = cmd.error { throw EngineError("GPU error: \(e.localizedDescription)") }
                    inFlight.removeFirst()
                    let (pb, i) = pending.removeFirst()
                    while !input.isReadyForMoreMediaData {
                        if writer.status == .failed { throw writer.error ?? EngineError("encoder failed") }
                        try await_(0.002)
                    }
                    _ = i
                    let t = CMTime(value: CMTimeValue(written) * 1000, timescale: timescale)
                    guard adaptor.append(pb, withPresentationTime: t) else {
                        throw EngineError("encoder refused frame \(i): \(writer.error?.localizedDescription ?? "")")
                    }
                    written += 1
                    progress(written, expected)
                }
            }
            while let (i, pb) = reader.next() {
                try Task.checkCancellation()
                guard i == range.lowerBound + seen else {
                    throw EngineError("frame \(range.lowerBound + seen) missing in the scan (got \(i))")
                }
                seen += 1
                if !keep[i] {  // left out (blank film)
                    if i == range.upperBound - 1 { break }
                    continue
                }
                guard let pool = adaptor.pixelBufferPool else { throw EngineError("encoder has no buffer pool") }
                var out: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
                guard let out, let cmd = renderer.queue.makeCommandBuffer() else { throw EngineError("out of buffers") }
                try renderer.encodeYUV(cmd, source: pb, frame: i, into: out)
                cmd.commit()
                inFlight.append(cmd)
                pending.append((out, i))
                try appendDone()
                if i == range.upperBound - 1 { break }
            }
            if let e = reader.error { throw EngineError("decoding failed: \(e.localizedDescription)") }
            while let last = inFlight.last {
                await last.completed()
                try appendDone()
            }
            guard seen == range.count, written == expected else {
                throw EngineError("only \(seen) of \(range.count) frames could be read from the scan")
            }
            input.markAsFinished()
            await writer.finishWriting()
            if writer.status != .completed { throw writer.error ?? EngineError("writing failed") }

            let (count, duration) = try await countFrames(tmp)
            let want = Double(written) / fps
            guard count == written, abs(duration - want) <= 2 / fps else {
                throw EngineError(String(format: "output check failed: %d frames, %.2fs (expected %d frames, %.2fs)", count, duration, written, want))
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
