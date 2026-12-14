import CoreVideo
import Metal

/// A decoded scan frame as 8-bit RGBA on the CPU, for analysis. Converted on
/// the GPU with the same BT.601 reading as the renderer (and as OpenCV).
public struct ScanImage {
    public let width: Int
    public let height: Int
    /// RGBA, row-major, 4 bytes per pixel
    public var pixels: [UInt8]

    @inline(__always) func offset(_ x: Int, _ y: Int) -> Int { (y * width + x) * 4 }

    /// Brightest channel at (x, y), as `frame.max(axis=2)` in the former Python tool.
    @inline(__always) public func maxChannel(_ x: Int, _ y: Int) -> UInt8 {
        let o = offset(x, y)
        return max(pixels[o], pixels[o + 1], pixels[o + 2])
    }

    /// OpenCV's BGR2GRAY for 8-bit images (fixed point, rounded).
    @inline(__always) public func gray(_ x: Int, _ y: Int) -> Int {
        let o = offset(x, y)
        return (Int(pixels[o]) * 4899 + Int(pixels[o + 1]) * 9617 + Int(pixels[o + 2]) * 1868 + 8192) >> 14
    }
}

/// YCbCr scan frames -> `ScanImage`.
public final class ScanConverter: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLComputePipelineState
    let lut: MTLTexture
    let textureCache: CVMetalTextureCache
    var target: MTLTexture?

    public init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw EngineError("no Metal device")
        }
        self.device = device
        self.queue = queue
        let library = try device.makeLibrary(source: shaderSource, options: nil)
        pipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "renderRGB")!)
        lut = try Renderer.makeLUT(device, SceneColor.identity)
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache else { throw EngineError("can't create a Metal texture cache") }
        textureCache = cache
    }

    func plane(_ pb: CVPixelBuffer, _ i: Int, _ f: MTLPixelFormat) throws -> CVMetalTexture {
        var t: CVMetalTexture?
        let r = CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pb, nil, f,
                                                          CVPixelBufferGetWidthOfPlane(pb, i), CVPixelBufferGetHeightOfPlane(pb, i), i, &t)
        guard r == kCVReturnSuccess, let t else { throw EngineError("can't map frame to Metal (\(r))") }
        return t
    }

    public func convert(_ pb: CVPixelBuffer) throws -> ScanImage {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if target?.width != w || target?.height != h {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
            d.usage = [.shaderWrite]
            d.storageMode = .shared
            target = device.makeTexture(descriptor: d)
        }
        guard let target, let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else {
            throw EngineError("Metal setup failed")
        }
        let y = try plane(pb, 0, .r8Unorm), c = try plane(pb, 1, .rg8Unorm)
        var p = ShaderParams(m0: [1, 0, 0, 0], m1: [0, 1, 0, 0], bounds: [0, 0, Float(w - 1), Float(h - 1)],
                             offset: [0, 0], gain: 1, saturation: 1, useColor: 0)
        enc.setComputePipelineState(pipeline)
        enc.setTexture(CVMetalTextureGetTexture(y), index: 0)
        enc.setTexture(CVMetalTextureGetTexture(c), index: 1)
        enc.setTexture(lut, index: 2)
        enc.setTexture(target, index: 3)
        enc.setBytes(&p, length: MemoryLayout<ShaderParams>.stride, index: 0)
        enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        var img = ScanImage(width: w, height: h, pixels: [UInt8](repeating: 0, count: w * h * 4))
        img.pixels.withUnsafeMutableBytes {
            target.getBytes($0.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        withExtendedLifetime((y, c)) {}
        return img
    }
}
