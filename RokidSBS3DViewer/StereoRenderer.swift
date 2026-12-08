import CoreVideo
import Metal
import MetalKit

/// Baut aus Farbbild und Tiefenkarte ein Side-by-Side-Bild (links | rechts).
final class StereoRenderer: NSObject, MTKViewDelegate {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let sampler: MTLSamplerState
    private var textureCache: CVMetalTextureCache?
    private var depthTexture: MTLTexture?
    private var depthVersion = -1

    private let frames: FrameStore
    private let depth: DepthEstimator
    private let settings: Locked<StereoSettings>
    private let counters: Locked<Counters>

    struct Uniforms {
        var strength: Float
        var convergence: Float
        var srcAspect: Float
        var eyeAspect: Float
        var swapEyes: Float
        var showDepth: Float
        var hasDepth: Float
        var zoom: Float
        var offsetX: Float
        var offsetY: Float
        var sourceLayout: Float
    }

    init?(view: MTKView, frames: FrameStore, depth: DepthEstimator,
          settings: Locked<StereoSettings>, counters: Locked<Counters>) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        self.frames = frames
        self.depth = depth
        self.settings = settings
        self.counters = counters

        view.device = device
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true

        do {
            let library = try device.makeLibrary(source: Shaders.source, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: "vmain")
            desc.fragmentFunction = library.makeFunction(name: "fmain")
            desc.colorAttachments[0].pixelFormat = view.colorPixelFormat
            pipeline = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            NSLog("RokidSBS3DViewer: Shader-Fehler: %@", error.localizedDescription)
            return nil
        }

        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: sd) else { return nil }
        self.sampler = sampler

        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        super.init()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard
            let pb = frames.latest(),
            let cache = textureCache,
            let drawable = view.currentDrawable,
            let pass = view.currentRenderPassDescriptor,
            let cmd = queue.makeCommandBuffer()
        else { return }

        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        var cvTex: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cvTex)
        guard let cvTex, let colorTex = CVMetalTextureGetTexture(cvTex) else { return }

        uploadDepthIfNeeded()

        let s = settings.get()
        let size = view.drawableSize
        // Seitenverhältnis des Bilds für ein Auge. Bei Full-SBS ist es eine Hälfte der Breite,
        // bei Half-SBS steht die gestauchte Hälfte für das ganze Bild.
        var srcAspect = Float(w) / Float(max(h, 1))
        if s.sourceLayout == .fullSBS { srcAspect /= 2 }
        let screenAspect = Float(size.width / max(size.height, 1))
        var u = Uniforms(
            strength: s.strength,
            convergence: s.convergence,
            srcAspect: srcAspect,
            eyeAspect: s.stretchedEyes ? screenAspect : screenAspect / 2,
            swapEyes: s.swapEyes ? 1 : 0,
            showDepth: s.showDepth ? 1 : 0,
            hasDepth: depthTexture == nil ? 0 : 1,
            zoom: max(s.zoom, 0.05),
            offsetX: s.offsetX,
            offsetY: s.offsetY,
            sourceLayout: Float(s.sourceLayout.rawValue)
        )

        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].loadAction = .clear
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(colorTex, index: 0)
        enc.setFragmentTexture(depthTexture ?? colorTex, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.setFragmentSamplerState(sampler, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()

        cmd.present(drawable)
        // CVMetalTexture und Pixelbuffer leben, bis die GPU fertig ist.
        cmd.addCompletedHandler { _ in _ = cvTex; _ = pb }
        cmd.commit()
        counters.update { $0.rendered += 1 }
    }

    private func uploadDepthIfNeeded() {
        guard let map = depth.output.get(), map.version != depthVersion else { return }
        if depthTexture == nil || depthTexture!.width != map.width || depthTexture!.height != map.height {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r32Float, width: map.width, height: map.height, mipmapped: false)
            desc.usage = .shaderRead
            desc.storageMode = .shared
            depthTexture = device.makeTexture(descriptor: desc)
        }
        map.values.withUnsafeBytes { raw in
            depthTexture?.replace(
                region: MTLRegionMake2D(0, 0, map.width, map.height),
                mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: map.width * 4)
        }
        depthVersion = map.version
    }
}

enum Shaders {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct VOut { float4 pos [[position]]; float2 uv; };

    // Ein bildschirmfüllendes Dreieck.
    vertex VOut vmain(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        VOut o;
        o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
        o.uv = float2(p.x, 1.0 - p.y);
        return o;
    }

    struct U {
        float strength; float convergence; float srcAspect; float eyeAspect;
        float swapEyes; float showDepth; float hasDepth;
        float zoom; float offsetX; float offsetY;
        float sourceLayout;
    };

    // 1 = nah, 0 = fern. Ohne Modell: unten im Bild = nah.
    static float depthAt(texture2d<float> d, sampler s, float2 uv, constant U& u) {
        if (u.hasDepth > 0.5) return d.sample(s, uv).r;
        return uv.y * 0.8;
    }

    fragment float4 fmain(VOut in [[stage_in]],
                          texture2d<float> color [[texture(0)]],
                          texture2d<float> depth [[texture(1)]],
                          constant U& u [[buffer(0)]],
                          sampler s [[sampler(0)]]) {
        bool right = in.uv.x >= 0.5;
        float2 e = float2(right ? (in.uv.x - 0.5) * 2.0 : in.uv.x * 2.0, in.uv.y);

        // Quellbild mit Seitenverhältnis in die Augenhälfte einpassen (Letterbox).
        float2 scale = float2(1.0);
        if (u.srcAspect > u.eyeAspect) scale.y = u.srcAspect / u.eyeAspect;
        else scale.x = u.eyeAspect / u.srcAspect;
        // Größe und Lage: in beiden Augen gleich, damit die Tiefe erhalten bleibt.
        float2 centered = (e - 0.5 - float2(u.offsetX, -u.offsetY)) / u.zoom;
        float2 suv = centered * scale + 0.5;
        if (any(suv < 0.0) || any(suv > 1.0)) return float4(0.0, 0.0, 0.0, 1.0);

        // Quelle ist schon SBS: passende Hälfte für jedes Auge nehmen.
        if (u.sourceLayout > 0.5) {
            bool rightHalf = (u.swapEyes > 0.5) ? !right : right;
            float2 h = float2(suv.x * 0.5 + (rightHalf ? 0.5 : 0.0), suv.y);
            return float4(color.sample(s, h).rgb, 1.0);
        }

        if (u.showDepth > 0.5) {
            float d = depthAt(depth, s, suv, u);
            return float4(d, d, d, 1.0);
        }

        // Linkes Auge: Nahes nach rechts, rechtes Auge: nach links.
        float sgn = right ? -1.0 : 1.0;
        if (u.swapEyes > 0.5) sgn = -sgn;

        // Rückwärts-Warping per Fixpunkt-Iteration.
        float2 src = suv;
        for (int i = 0; i < 4; i++) {
            float d = depthAt(depth, s, src, u);
            src.x = suv.x - (d - u.convergence) * u.strength * sgn;
        }
        src = clamp(src, 0.0, 1.0);
        return float4(color.sample(s, src).rgb, 1.0);
    }
    """
}
