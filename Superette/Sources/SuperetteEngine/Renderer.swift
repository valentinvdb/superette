import CoreVideo
import Metal
import simd

public enum ViewMode: String, CaseIterable, Sendable {
    /// The result.
    case restored
    /// Same framing, stabilization and timing; colour corrections off.
    case before
    /// The untouched scan.
    case original
}

struct ShaderParams {
    var m0: SIMD4<Float>
    var m1: SIMD4<Float>
    var bounds: SIMD4<Float>
    var offset: SIMD2<Float>
    var gain: Float
    var saturation: Float
    var useColor: UInt32
    var pad: (UInt32, UInt32, UInt32) = (0, 0, 0)
}

/// Renders finished frames of one film on the GPU. Colour per scene is set
/// with `setColor`; everything else comes from the plan.
public final class Renderer: @unchecked Sendable {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    public let plan: FilmPlan
    let library: MTLLibrary
    let rgbPipeline: MTLComputePipelineState
    let yuvPipeline: MTLComputePipelineState
    let textureCache: CVMetalTextureCache
    let lock = NSLock()
    var luts: [MTLTexture]
    var saturations: [Float]
    let identityLUT: MTLTexture

    public init(plan: FilmPlan, device: MTLDevice? = nil) throws {
        guard let device = device ?? MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw EngineError("no Metal device")
        }
        self.device = device
        self.queue = queue
        self.plan = plan
        library = try device.makeLibrary(source: shaderSource, options: nil)
        rgbPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "renderRGB")!)
        yuvPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "renderYUV")!)
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache else { throw EngineError("can't create a Metal texture cache") }
        textureCache = cache
        identityLUT = try Self.makeLUT(device, SceneColor.identity)
        luts = []
        saturations = []
        for _ in plan.scenes {
            luts.append(identityLUT)
            saturations.append(1)
        }
        for k in plan.scenes.indices { try setColor(scene: k, overrides: Overrides()) }
    }

    private init(plan: FilmPlan, sharing r: Renderer) throws {
        device = r.device
        queue = r.queue
        library = r.library
        rgbPipeline = r.rgbPipeline
        yuvPipeline = r.yuvPipeline
        textureCache = r.textureCache
        identityLUT = r.identityLUT
        self.plan = plan
        luts = plan.scenes.map { _ in r.identityLUT }
        saturations = plan.scenes.map { _ in 1 }
    }

    /// A renderer for another plan of the same film, sharing the GPU set-up (colour still to be set).
    public func with(plan: FilmPlan) throws -> Renderer { try Renderer(plan: plan, sharing: self) }

    static func makeLUT(_ device: MTLDevice, _ lut: [[Double]]) throws -> MTLTexture {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: 256, height: 1, mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { throw EngineError("can't create LUT texture") }
        let data = SceneColor.texels(lut)
        data.withUnsafeBytes { t.replace(region: MTLRegionMake2D(0, 0, 256, 1), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: 256 * 16) }
        return t
    }

    /// Effective overrides (film look + scene) for scene `k`.
    public func setColor(scene k: Int, overrides o: Overrides) throws {
        let lut = try Self.makeLUT(device, SceneColor.adjust(plan.scenes[k].autoLUT, o))
        let sat = Float(plan.saturation * (1 + (o.saturation ?? 0)))
        lock.withLock {
            luts[k] = lut
            saturations[k] = sat
        }
    }

    public func outputSize(_ mode: ViewMode, scan: (Int, Int)) -> (Int, Int) {
        mode == .original ? scan : (plan.outputWidth, plan.outputHeight)
    }

    func params(frame i: Int, mode: ViewMode, scan: (Int, Int)) -> (ShaderParams, MTLTexture) {
        let i = min(max(i, 0), plan.frames - 1)
        let k = plan.scene(of: i)
        let (lut, sat) = lock.withLock { (luts[k], saturations[k]) }
        if mode == .original {
            let p = ShaderParams(m0: [1, 0, 0, 0], m1: [0, 1, 0, 0],
                                 bounds: [0, 0, Float(scan.0 - 1), Float(scan.1 - 1)],
                                 offset: [0, 0], gain: 1, saturation: 1, useColor: 0)
            return (p, identityLUT)
        }
        // forward [A | b] maps scan -> picture; the shader needs picture -> scan
        let m = plan.matrices[i]
        let a = m[0], b = m[1], c = m[3], d = m[4], tx = m[2], ty = m[5]
        let det = a * d - b * c
        let ia = d / det, ib = -b / det, ic = -c / det, id = a / det
        let itx = -(ia * tx + ib * ty), ity = -(ic * tx + id * ty)
        // Python samples only the picture's sub-rectangle with replicated borders
        let o = plan.origins[i], w = Double(plan.pictureSize[0]), h = Double(plan.pictureSize[1])
        let x0 = max(floor(o[0]), 0), y0 = max(floor(o[1]), 0)
        let sides = plan.framing == Framing.wide.rawValue  // the real film beyond the sides, not repeated pixels
        let x1 = min(ceil(o[0] + w), Double(scan.0)), y1 = min(ceil(o[1] + h), Double(scan.1))
        let p = ShaderParams(
            m0: [Float(ia), Float(ib), Float(itx), 0], m1: [Float(ic), Float(id), Float(ity), 0],
            bounds: [sides ? 0 : Float(x0), Float(y0), Float((sides ? Double(scan.0) : x1) - 1), Float(y1 - 1)],
            offset: [Float(plan.trim.left), Float(plan.trim.top)],
            gain: Float(plan.gains[i]), saturation: sat, useColor: mode == .restored ? 1 : 0)
        return (p, lut)
    }

    func planeTexture(_ pb: CVPixelBuffer, plane: Int, format: MTLPixelFormat) throws -> CVMetalTexture {
        var t: CVMetalTexture?
        let w = CVPixelBufferGetWidthOfPlane(pb, plane), h = CVPixelBufferGetHeightOfPlane(pb, plane)
        let r = CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pb, nil, format, w, h, plane, &t)
        guard r == kCVReturnSuccess, let t else { throw EngineError("can't map frame to Metal (\(r))") }
        return t
    }

    func sourceTextures(_ pb: CVPixelBuffer) throws -> (CVMetalTexture, CVMetalTexture) {
        (try planeTexture(pb, plane: 0, format: .r8Unorm), try planeTexture(pb, plane: 1, format: .rg8Unorm))
    }

    /// Frame `i` from the decoded scan `pb` into `target` (any float-writable texture of `outputSize`).
    public func encodeRGB(_ cmd: MTLCommandBuffer, source pb: CVPixelBuffer, frame i: Int, mode: ViewMode, into target: MTLTexture) throws {
        let (y, c) = try sourceTextures(pb)
        var (p, lut) = params(frame: i, mode: mode, scan: (CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb)))
        guard let enc = cmd.makeComputeCommandEncoder() else { throw EngineError("Metal encoder failed") }
        enc.setComputePipelineState(rgbPipeline)
        enc.setTexture(CVMetalTextureGetTexture(y), index: 0)
        enc.setTexture(CVMetalTextureGetTexture(c), index: 1)
        enc.setTexture(lut, index: 2)
        enc.setTexture(target, index: 3)
        enc.setBytes(&p, length: MemoryLayout<ShaderParams>.stride, index: 0)
        enc.dispatchThreads(MTLSize(width: target.width, height: target.height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc.endEncoding()
        cmd.addCompletedHandler { _ in withExtendedLifetime((y, c)) {} }
    }

    /// Frame `i` into a 4:2:0 output pixel buffer (8-bit '420v' or 10-bit 'x420'), Rec.709 limited range.
    public func encodeYUV(_ cmd: MTLCommandBuffer, source pb: CVPixelBuffer, frame i: Int, into out: CVPixelBuffer) throws {
        let (y, c) = try sourceTextures(pb)
        let tenBit = CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let oy = try planeTexture(out, plane: 0, format: tenBit ? .r16Unorm : .r8Unorm)
        let oc = try planeTexture(out, plane: 1, format: tenBit ? .rg16Unorm : .rg8Unorm)
        var (p, lut) = params(frame: i, mode: .restored, scan: (CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb)))
        let W = CVPixelBufferGetWidth(out), H = CVPixelBufferGetHeight(out)
        if W != plan.outputWidth || H != plan.outputHeight {
            // a scene from a scan of another size: fill the frame, centred (crops a few pixels)
            let s = min(Float(plan.outputWidth) / Float(W), Float(plan.outputHeight) / Float(H))
            let cx = (Float(plan.outputWidth) - s * Float(W)) / 2 + p.offset.x
            let cy = (Float(plan.outputHeight) - s * Float(H)) / 2 + p.offset.y
            p.m0 = [p.m0.x * s, p.m0.y * s, p.m0.x * cx + p.m0.y * cy + p.m0.z, 0]
            p.m1 = [p.m1.x * s, p.m1.y * s, p.m1.x * cx + p.m1.y * cy + p.m1.z, 0]
            p.offset = [0, 0]
        }
        var scale: Float = tenBit ? 256 / 65535 : 1 / 255
        guard let enc = cmd.makeComputeCommandEncoder(), let tc = CVMetalTextureGetTexture(oc) else {
            throw EngineError("Metal encoder failed")
        }
        enc.setComputePipelineState(yuvPipeline)
        enc.setTexture(CVMetalTextureGetTexture(y), index: 0)
        enc.setTexture(CVMetalTextureGetTexture(c), index: 1)
        enc.setTexture(lut, index: 2)
        enc.setTexture(CVMetalTextureGetTexture(oy), index: 3)
        enc.setTexture(tc, index: 4)
        enc.setBytes(&p, length: MemoryLayout<ShaderParams>.stride, index: 0)
        enc.setBytes(&scale, length: 4, index: 1)
        enc.dispatchThreads(MTLSize(width: tc.width, height: tc.height, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc.endEncoding()
        cmd.addCompletedHandler { _ in withExtendedLifetime((y, c, oy, oc)) {} }
    }

    // MARK: display (viewer)

    var displayPipelines: [MTLPixelFormat: MTLRenderPipelineState] = [:]
    var cropPipelines: [MTLPixelFormat: MTLRenderPipelineState] = [:]

    public func displayPipeline(for format: MTLPixelFormat) throws -> MTLRenderPipelineState {
        if let p = displayPipelines[format] { return p }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "displayVertex")
        d.fragmentFunction = library.makeFunction(name: "displayFragment")
        d.colorAttachments[0].pixelFormat = format
        let p = try device.makeRenderPipelineState(descriptor: d)
        displayPipelines[format] = p
        return p
    }

    /// The corners of the finished picture of frame `i` on the scan (top left, top right, bottom left,
    /// bottom right), in scan pixels measured from the scan's top left edge.
    public func cropCorners(frame i: Int) -> [SIMD2<Double>] {
        let (p, _) = params(frame: i, mode: .before, scan: (plan.scanSize[0], plan.scanSize[1]))
        let w = Float(plan.outputWidth), h = Float(plan.outputHeight)
        return [(0, 0), (w, 0), (0, h), (w, h)].map { (x: Float, y: Float) in
            // pixel centres are whole numbers in the matrices, edges half a pixel off
            let u = SIMD3<Float>(x - 0.5 + p.offset.x, y - 0.5 + p.offset.y, 1)
            let sx = p.m0.x * u.x + p.m0.y * u.y + p.m0.z, sy = p.m1.x * u.x + p.m1.y * u.y + p.m1.z
            return SIMD2(Double(sx) + 0.5, Double(sy) + 0.5)
        }
    }

    /// Draws the crop of frame `i` as thin lines over the scan. `half`: the scan's half size on the
    /// drawable in normalized device coordinates; `line`: line width in drawable pixels.
    public func drawCropMarks(_ enc: MTLRenderCommandEncoder, frame i: Int, scan: (Int, Int), half: SIMD2<Float>,
                              drawable: (Int, Int), line: Float, format: MTLPixelFormat) throws {
        if cropPipelines[format] == nil {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: "cropVertex")
            d.fragmentFunction = library.makeFunction(name: "cropFragment")
            let c = d.colorAttachments[0]!
            c.pixelFormat = format
            c.isBlendingEnabled = true
            c.sourceRGBBlendFactor = .one
            c.sourceAlphaBlendFactor = .one
            c.destinationRGBBlendFactor = .oneMinusSourceAlpha
            c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            cropPipelines[format] = try device.makeRenderPipelineState(descriptor: d)
        }
        let corners = cropCorners(frame: i)
        var p = corners.map { c in
            SIMD4<Float>((Float(c.x) / Float(scan.0) * 2 - 1) * half.x, (1 - Float(c.y) / Float(scan.1) * 2) * half.y, 0, 1)
        }
        let perScan = half.x * Float(drawable.0) / Float(scan.0)
        let perPixel = perScan * Float(simd_distance(corners[0], corners[1])) / Float(plan.outputWidth)
        p.append(SIMD4(Float(plan.outputWidth), Float(plan.outputHeight), perPixel, line))
        enc.setRenderPipelineState(cropPipelines[format]!)
        enc.setVertexBytes(&p, length: 80, index: 0)
        enc.setFragmentBytes(&p, length: 80, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }
}

import CoreGraphics

extension Renderer {
    /// Small picture of frame `i` with all corrections (scene strip, contact sheet).
    public func thumbnail(source pb: CVPixelBuffer, frame i: Int, width: Int = 240) throws -> CGImage {
        let (w, h) = outputSize(.restored, scan: (CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb)))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: true)
        d.usage = [.shaderWrite, .shaderRead]
        d.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: d), let cmd = queue.makeCommandBuffer() else {
            throw EngineError("can't render thumbnail")
        }
        try encodeRGB(cmd, source: pb, frame: i, mode: .restored, into: tex)
        if let blit = cmd.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
        }
        cmd.commit()
        cmd.waitUntilCompleted()
        // the largest mip level no wider than ~1.5x the wanted width (box-filtered, so no aliasing)
        var level = 0
        while level + 1 < tex.mipmapLevelCount, max(w >> (level + 1), 1) >= width { level += 1 }
        let lw = max(w >> level, 1), lh = max(h >> level, 1)
        var bytes = [UInt8](repeating: 0, count: lw * lh * 4)
        tex.getBytes(&bytes, bytesPerRow: lw * 4, from: MTLRegionMake2D(0, 0, lw, lh), mipmapLevel: level)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let img = CGImage(width: lw, height: lh, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: lw * 4,
                                space: CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { throw EngineError("can't make thumbnail image") }
        return img
    }
}
