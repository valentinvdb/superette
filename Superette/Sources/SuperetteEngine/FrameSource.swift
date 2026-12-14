import AVFoundation
import CoreVideo

/// Decodes a scan by frame index. Frames are numbered from 0 in presentation
/// order, as in the former Python tool (OpenCV): normally frame i is shown at
/// start + i / fps; a file whose timestamps are off that grid (a damaged
/// conversion) is read by each frame's own time from the file's sample table. Pixels come out as 8-bit 4:2:0 YCbCr, untouched; the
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
    /// Each shown frame's time after `start`, from the sample table, when the
    /// frames are not on the regular grid (nil: they are).
    var times: [CMTime]?
    var lookup: [Int64: Int] = [:]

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
        let (rate, range, size, segments) = try await t.load(.nominalFrameRate, .timeRange, .naturalSize, .segments)
        guard rate > 0 else { throw EngineError("\(url.lastPathComponent): unknown frame rate") }
        start = range.start
        timescale = max(range.duration.timescale, 600)
        width = Int(size.width)
        height = Int(size.height)
        let shown = Self.shownTimes(t, segments: segments, start: range.start)
        guard shown.count >= 2 else {  // no sample table: the grid alone
            fps = Double(rate)
            frameCount = Int((range.duration.seconds * fps).rounded())
            phase = try firstWholeFrame()
            return
        }
        frameCount = shown.count
        phase = shown[0].seconds
        let gaps = zip(shown, shown.dropFirst()).map { $1.seconds - $0.seconds }.sorted()
        let step = gaps[gaps.count / 2]
        // the nominal rate is an average: a file with squashed frames reports a wrong one
        let nominal = Double(rate)
        fps = abs(1 / step - nominal) / nominal < 0.001 ? nominal : 1 / step
        let regular = shown.indices.allSatisfy { abs(shown[$0].seconds - phase - Double($0) / fps) * fps < 0.25 }
        if !regular {
            times = shown
            for (i, x) in shown.enumerated() { lookup[Self.key(x)] = i }
        }
    }

    /// Presentation times (after `start`) of the frames the edit list shows, in
    /// order: frames that start before the edit (a cut-off first frame) are left out.
    static func shownTimes(_ track: AVAssetTrack, segments: [AVAssetTrackSegment], start: CMTime) -> [CMTime] {
        guard let c = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { return [] }
        var out: [CMTime] = []
        repeat {
            let m = c.presentationTimeStamp
            for s in segments where !s.isEmpty {
                let src = s.timeMapping.source
                if CMTimeCompare(m, src.start) >= 0, CMTimeCompare(m, CMTimeRangeGetEnd(src)) < 0 {
                    out.append(CMTimeSubtract(CMTimeMapTimeFromRangeToRange(m, fromRange: src, toRange: s.timeMapping.target), start))
                }
            }
        } while c.stepInDecodeOrder(byCount: 1) == 1
        return out.sorted { CMTimeCompare($0, $1) < 0 }
    }

    static func key(_ t: CMTime) -> Int64 { t.convertScale(1_000_000, method: .roundHalfAwayFromZero).value }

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
        if let times {
            let k = min(max(i, 0), times.count - 1)
            return CMTimeAdd(CMTimeAdd(start, times[k]), CMTime(seconds: Double(i - k) / fps, preferredTimescale: timescale))
        }
        return CMTimeAdd(start, CMTime(value: CMTimeValue(((phase + Double(i) / fps) * Double(timescale)).rounded()), timescale: timescale))
    }

    /// Frame index at time `t`; nil for a frame that is off the frame grid
    /// (a reader that starts mid-film first returns the previous frame,
    /// cut off at the start of the range: FFmpeg would not show it).
    public func index(of t: CMTime) -> Int? {
        if times != nil { return lookup[Self.key(CMTimeSubtract(t, start))] }
        let since = CMTimeSubtract(t, start).seconds
        guard since >= phase - 1e-4 else { return nil }  // the cut-off frame before frame 0
        let x = (since - phase) * fps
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
