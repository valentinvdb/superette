import AVFoundation
import CoreVideo

/// Decodes a scan by frame index. Frames are numbered from 0 in presentation
/// order, as in the Python reference (OpenCV): frame i is shown at
/// start + i / fps. Pixels come out as 8-bit 4:2:0 YCbCr, untouched; the
/// renderer does the YCbCr to RGB conversion itself so it is explicit.
public final class FrameSource: @unchecked Sendable {
    public let url: URL
    public let fps: Double
    public let frameCount: Int
    public let width: Int
    public let height: Int
    let asset: AVURLAsset
    let track: AVAssetTrack
    let start: CMTime
    let timescale: CMTimeScale
    /// Time of frame 0 after `start`. When the file's edit list starts in the
    /// middle of a frame, AVFoundation shows that cut-off frame first and
    /// FFmpeg drops it; frame 0 is the first whole frame, as in FFmpeg.
    var phase = 0.0

    public init(url: URL) async throws {
        self.url = url
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw EngineError("scan not found: \(url.path)")
        }
        asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let t = try await asset.loadTracks(withMediaType: .video).first else {
            throw EngineError("\(url.lastPathComponent): no video track")
        }
        track = t
        let (rate, range, size) = try await t.load(.nominalFrameRate, .timeRange, .naturalSize)
        guard rate > 0 else { throw EngineError("\(url.lastPathComponent): unknown frame rate") }
        fps = Double(rate)
        start = range.start
        timescale = max(range.duration.timescale, 600)
        frameCount = Int((range.duration.seconds * fps).rounded())
        width = Int(size.width)
        height = Int(size.height)
        phase = try firstWholeFrame()
    }

    private func firstWholeFrame() throws -> Double {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: start, duration: CMTime(seconds: 4 / fps, preferredTimescale: timescale))
        // decoded output: compressed samples carry media times, not the edited ones
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        reader.add(out)
        reader.startReading()
        defer { reader.cancelReading() }
        var pts: [Double] = []
        while pts.count < 2, let sb = out.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sb) > 0 { pts.append(CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sb), start).seconds) }
        }
        pts.sort()
        if pts.count == 2, pts[0] <= 1e-6, (pts[1] - pts[0]) * fps < 0.75 { return pts[1] }
        return max(pts.first ?? 0, 0)
    }

    public func time(of i: Int) -> CMTime {
        CMTimeAdd(start, CMTime(value: CMTimeValue(((phase + Double(i) / fps) * Double(timescale)).rounded()), timescale: timescale))
    }

    /// Frame index at time `t`; nil for a frame that is off the frame grid
    /// (a reader that starts mid-film first returns the previous frame,
    /// cut off at the start of the range: FFmpeg would not show it).
    public func index(of t: CMTime) -> Int? {
        let x = (CMTimeSubtract(t, start).seconds - phase) * fps
        guard abs(x - x.rounded()) < 0.25, x > -0.5 else { return nil }
        return Int(x.rounded())
    }

    /// Sequential reader from frame `first` (decoding starts at the keyframe before it).
    public func reader(from first: Int, to last: Int? = nil) throws -> FrameReader {
        try FrameReader(source: self, first: first, last: last)
    }

    /// One frame, for scrubbing.
    public func frame(_ i: Int) throws -> CVPixelBuffer? {
        let r = try reader(from: i, to: i)
        defer { r.cancel() }
        return r.next()?.1
    }
}

public final class FrameReader {
    let reader: AVAssetReader
    let output: AVAssetReaderTrackOutput
    let source: FrameSource
    let first: Int
    let last: Int?

    init(source: FrameSource, first: Int, last: Int?) throws {
        self.source = source
        self.first = first
        self.last = last
        reader = try AVAssetReader(asset: source.asset)
        let half = CMTime(value: CMTimeValue(Double(source.timescale) / source.fps / 2), timescale: source.timescale)
        let from = CMTimeSubtract(source.time(of: first), half)
        let to = last.map { CMTimeAdd(source.time(of: $0), half) } ?? .positiveInfinity
        reader.timeRange = CMTimeRange(start: CMTimeMaximum(from, .zero), end: to)
        output = AVAssetReaderTrackOutput(track: source.track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            throw EngineError("can't decode \(source.url.lastPathComponent): \(reader.error?.localizedDescription ?? "unknown error")")
        }
    }

    /// Next decoded frame: (frame index, pixels), or nil at the end.
    public func next() -> (Int, CVPixelBuffer)? {
        while let sb = output.copyNextSampleBuffer() {
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { continue }
            guard let i = source.index(of: CMSampleBufferGetPresentationTimeStamp(sb)), i >= first else { continue }
            if let last, i > last { return nil }
            return (i, pb)
        }
        return nil
    }

    public var error: Error? { reader.status == .failed ? reader.error : nil }

    public func cancel() {
        if reader.status == .reading { reader.cancelReading() }
    }

    deinit { cancel() }
}
