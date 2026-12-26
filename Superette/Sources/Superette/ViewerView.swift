import MetalKit
import SuperetteEngine
import SwiftUI

/// The picture: renders the current frame with all corrections on the GPU,
/// fitted to the view (or at 100%), and redraws only when something changes.
struct ViewerView: NSViewRepresentable {
    let model: FilmModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> MTKView {
        let v = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        v.colorPixelFormat = .bgra8Unorm
        v.clearColor = MTLClearColor(red: Color.surroundGrey, green: Color.surroundGrey, blue: Color.surroundGrey, alpha: 1)
        v.enableSetNeedsDisplay = true
        v.isPaused = true
        v.framebufferOnly = true
        v.layerContentsPlacement = .scaleProportionallyToFit  // never stretched, even while resizing
        v.layer?.backgroundColor = CGColor(gray: Color.surroundGrey, alpha: 1)
        // exports are tagged Rec.709: show the picture the same way
        (v.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
        v.delegate = context.coordinator
        model.redrawHandler = { [weak v] in v?.needsDisplay = true }
        return v
    }

    func updateNSView(_ v: MTKView, context: Context) {
        v.needsDisplay = true
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        let model: FilmModel
        var texture: MTLTexture?

        init(model: FilmModel) { self.model = model }

        /// Draw again at the new size (until then the old picture is stretched to it).
        nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            DispatchQueue.main.async { view.needsDisplay = true }
        }

        nonisolated func draw(in view: MTKView) {
            MainActor.assumeIsolated { render(view) }
        }

        func render(_ view: MTKView) {
            guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable else { return }
            guard let film = model.film, let shown = model.shown, let cmd = film.renderer.queue.makeCommandBuffer() else {
                // nothing to show yet: just clear
                if let q = view.device?.makeCommandQueue(), let cmd = q.makeCommandBuffer(),
                   let enc = cmd.makeRenderCommandEncoder(descriptor: pass) {
                    enc.endEncoding()
                    cmd.present(drawable)
                    cmd.commit()
                }
                return
            }
            let r = film.renderer
            let pb = shown.pixels
            let (w, h) = r.outputSize(model.mode, scan: (CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb)))
            do {
                if texture?.width != w || texture?.height != h {
                    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: true)
                    d.usage = [.shaderRead, .shaderWrite]
                    d.storageMode = .private
                    texture = r.device.makeTexture(descriptor: d)
                }
                guard let tex = texture else { return }
                try r.encodeRGB(cmd, source: pb, frame: shown.index, mode: model.mode, into: tex)
                // mipmaps: clean downscaling when the picture is shown smaller than 100%
                if let blit = cmd.makeBlitCommandEncoder() {
                    blit.generateMipmaps(for: tex)
                    blit.endEncoding()
                }
                guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
                enc.setRenderPipelineState(try r.displayPipeline(for: view.colorPixelFormat))
                let ds = view.drawableSize
                var sx = Float(w) / Float(ds.width), sy = Float(h) / Float(ds.height)
                if !model.zoom100 {
                    let s = 1 / max(sx, sy)  // fit
                    sx *= s
                    sy *= s
                }
                var rect = SIMD4<Float>(0, 0, sx, sy)
                enc.setVertexBytes(&rect, length: 16, index: 0)
                enc.setFragmentTexture(tex, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                if model.mode == .original {
                    // what the finished picture keeps of the scan
                    try r.drawCropMarks(enc, frame: shown.index, scan: (w, h), half: SIMD2(sx, sy),
                                        drawable: (Int(ds.width), Int(ds.height)),
                                        line: Float(view.window?.backingScaleFactor ?? 2), format: view.colorPixelFormat)
                }
                enc.endEncoding()
                cmd.present(drawable)
                cmd.commit()
            } catch {
                model.error = error.localizedDescription
            }
        }
    }
}
