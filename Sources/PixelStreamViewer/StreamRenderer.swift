#if os(iOS)
import MetalKit
import PixelStream

/// Draws the stream with Metal. Exact tiles live in one texture that takes small uploads. Video cells come straight from
/// the decoder's buffer, converted in the shader. A mask with one texel per cell selects between the two.
/// It redraws only when an update arrived or the view changed.
///
/// Create it before the client connects. Use `StreamView` for input or `StreamCanvas` for the picture alone.
public final class StreamRenderer: NSObject, MTKViewDelegate {
    let device = MTLCreateSystemDefaultDevice()!
    private lazy var commands = device.makeCommandQueue()!
    private var pipeline: MTLRenderPipelineState?
    private var exact: MTLTexture?
    private var mask: MTLTexture?
    private var luma: CVMetalTexture?
    private var chroma: CVMetalTexture?
    private var cache: CVMetalTextureCache?
    private var smooth: MTLSamplerState?
    private var crisp: MTLSamplerState?
    private let lock = NSLock()
    private var arrived = [UInt32]()
    private var maskScale = SIMD2<Float>(1, 1)
    weak var view: MTKView?
    public let client: LiveClient
    /// The stream's size in pixels, once the host announced it.
    private var configuredSize = CGSize(width: 1, height: 1)
    public var streamSize: CGSize { lock.withLock { configuredSize } }
    /// Where the stream sits in the view. The input surface owns it and sets it on the main thread.
    var viewport: Viewport?
    var imageRect: CGRect?
    var onFirstFrame: (() -> Void)?
    /// Called on the main thread when the host announced the stream's size.
    var onConfigured: (() -> Void)?

    /// Takes the client's `onConfig` and `onUpdate` and makes it keep decoded video on the GPU.
    public init(client: LiveClient) {
        self.client = client
        super.init()
        client.gpuVideo = true
        client.onConfig = { [weak self] decoder in self?.configure(decoder) }
        client.onUpdate = { [weak self] decoder, sequence in self?.updated(decoder, sequence) }
    }

    /// Create a noninteractive picture for a UIKit container. Each renderer owns one canvas.
    /// The callback runs on the main thread after the first frame appears.
    @MainActor
    public func makeCanvasView(imageRect: CGRect? = nil, onFirstFrame: (() -> Void)? = nil) -> MTKView {
        makeCanvasView(imageRect: imageRect, drawsAtStreamResolution: false, onFirstFrame: onFirstFrame)
    }

    /// Keep one Metal drawable pixel per decoded screen pixel on scaled external displays.
    @MainActor
    public func makeCanvasView(imageRect: CGRect? = nil, drawsAtStreamResolution: Bool, onFirstFrame: (() -> Void)? = nil) -> MTKView {
        self.imageRect = imageRect
        self.onFirstFrame = onFirstFrame
        let view = makeView()
        if drawsAtStreamResolution {
            view.autoResizeDrawable = false
            let resize = { [weak self, weak view] in
                guard let self, let view else { return }
                let size = streamSize
                guard size.width > 1, view.drawableSize != size else { return }
                view.drawableSize = size
                view.setNeedsDisplay()
            }
            onConfigured = resize
            resize()
        }
        return view
    }

    @MainActor
    func makeView() -> MTKView {
        let view = MTKView(frame: .zero, device: device)
        view.colorPixelFormat = .bgra8Unorm
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = self
        view.isUserInteractionEnabled = false
        self.view = view
        return view
    }

    /// Called on the client queue when the host announced the stream.
    private func configure(_ decoder: StreamDecoder) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: decoder.frame.width, height: decoder.frame.height, mipmapped: false)
        descriptor.usage = [.shaderRead]
        let exactTexture = device.makeTexture(descriptor: descriptor)
        let rows = decoder.isVideo.count / decoder.cellColumns
        let maskDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: decoder.cellColumns, height: rows, mipmapped: false)
        maskDescriptor.usage = [.shaderRead]
        let maskTexture = device.makeTexture(descriptor: maskDescriptor)
        var created: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &created)
        let library: MTLLibrary
        do { library = try device.makeLibrary(source: streamShader, options: nil) } catch { print("shader: \(error)"); return }
        let state = MTLRenderPipelineDescriptor()
        state.vertexFunction = library.makeFunction(name: "vertexMain")
        state.fragmentFunction = library.makeFunction(name: "fragmentMain")
        state.colorAttachments[0].pixelFormat = .bgra8Unorm
        let sampler = MTLSamplerDescriptor()
        sampler.minFilter = .linear
        sampler.magFilter = .linear
        let smoothState = device.makeSamplerState(descriptor: sampler)
        sampler.minFilter = .nearest
        sampler.magFilter = .nearest
        let crispState = device.makeSamplerState(descriptor: sampler)
        lock.lock()
        exact = exactTexture
        mask = maskTexture
        cache = created
        luma = nil
        chroma = nil
        pipeline = try? device.makeRenderPipelineState(descriptor: state)
        smooth = smoothState
        crisp = crispState
        configuredSize = CGSize(width: decoder.frame.width, height: decoder.frame.height)
        maskScale = SIMD2<Float>(Float(decoder.frame.width) / Float(decoder.cellColumns * decoder.cell), Float(decoder.frame.height) / Float(rows * decoder.cell))
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.onConfigured?() }
    }

    /// Called on the client queue after each update: uploads what changed and asks for one redraw.
    private func updated(_ decoder: StreamDecoder, _ sequence: UInt32) {
        guard let exact, let mask else { return }
        let frame = decoder.frame
        for tile in decoder.touched {
            let rect = decoder.grid.rect(tile)
            exact.replace(region: MTLRegionMake2D(rect.x, rect.y, rect.width, rect.height), mipmapLevel: 0,
                          withBytes: frame.pixels + rect.y * frame.width + rect.x, bytesPerRow: frame.width * 4)
        }
        if decoder.videoCellsChanged {
            let bytes = decoder.isVideo.map { $0 ? UInt8(255) : 0 }
            mask.replace(region: MTLRegionMake2D(0, 0, mask.width, mask.height), mipmapLevel: 0, withBytes: bytes, bytesPerRow: mask.width)
        }
        var newLuma: CVMetalTexture?, newChroma: CVMetalTexture?
        if decoder.videoApplied, let buffer = client.videoBuffer, let cache {
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .r8Unorm, CVPixelBufferGetWidthOfPlane(buffer, 0), CVPixelBufferGetHeightOfPlane(buffer, 0), 0, &newLuma)
            CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, .rg8Unorm, CVPixelBufferGetWidthOfPlane(buffer, 1), CVPixelBufferGetHeightOfPlane(buffer, 1), 1, &newChroma)
        }
        lock.lock()
        if let newLuma, let newChroma { luma = newLuma; chroma = newChroma }
        arrived.append(sequence)
        lock.unlock()
        DispatchQueue.main.async { [weak self] in self?.view?.setNeedsDisplay() }
    }

    private func pictureRect(in size: CGSize, stream: CGSize) -> CGRect {
        if let imageRect { return imageRect }
        if let viewport {
            let origin = viewport.view(fromStream: 0, 0)
            return CGRect(x: origin.x, y: origin.y, width: viewport.scale * viewport.streamWidth,
                          height: viewport.scale * viewport.streamHeight)
        }
        let scale = min(size.width / stream.width, size.height / stream.height)
        let width = stream.width * scale, height = stream.height * scale
        return CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height)
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func draw(in view: MTKView) {
        let size = view.bounds.size
        guard view === self.view, size.width > 0, size.height > 0,
              let drawable = view.currentDrawable, let pass = view.currentRenderPassDescriptor,
              let buffer = commands.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        lock.lock()
        let exact = exact, mask = mask, pipeline = pipeline, luma = luma, chroma = chroma, maskScale = maskScale
        let stream = configuredSize
        let sequences = pipeline != nil && exact != nil && mask != nil ? arrived : []
        if !sequences.isEmpty { arrived.removeAll(keepingCapacity: true) }
        lock.unlock()
        if let exact, let mask, let pipeline {
            struct Uniforms { var rect: SIMD4<Float>; var maskScale: SIMD2<Float>; var hasVideo: Float; var linearSampling: Float }
            let rect = pictureRect(in: size, stream: stream)
            let lumaTexture = luma.flatMap(CVMetalTextureGetTexture), chromaTexture = chroma.flatMap(CVMetalTextureGetTexture)
            // Past one stream pixel per screen pixel, exact pixels stay hard-edged.
            let scale = min(rect.width / size.width * CGFloat(drawable.texture.width) / stream.width,
                            rect.height / size.height * CGFloat(drawable.texture.height) / stream.height)
            let linearSampling = scale < 1.5
            var uniforms = Uniforms(rect: SIMD4<Float>(Float(rect.minX / size.width * 2 - 1),
                                    Float(1 - rect.maxY / size.height * 2), Float(rect.width / size.width * 2),
                                    Float(rect.height / size.height * 2)), maskScale: maskScale,
                                    hasVideo: lumaTexture != nil && chromaTexture != nil ? 1 : 0,
                                    linearSampling: linearSampling ? 1 : 0)
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setFragmentTexture(exact, index: 0)
            encoder.setFragmentTexture(mask, index: 1)
            encoder.setFragmentTexture(lumaTexture ?? exact, index: 2)
            encoder.setFragmentTexture(chromaTexture ?? exact, index: 3)
            encoder.setFragmentSamplerState(linearSampling ? smooth : crisp, index: 0)
            encoder.setFragmentSamplerState(crisp, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
        if !sequences.isEmpty, let onFirstFrame {
            self.onFirstFrame = nil
            let report = { [weak self, weak view] in
                DispatchQueue.main.async {
                    guard let view, view.window != nil, self?.view === view else { return }
                    onFirstFrame()
                }
            }
#if targetEnvironment(simulator)
            // The Simulator has no drawable presentation callback.
            buffer.addCompletedHandler { if $0.status == .completed { report() } }
#else
            drawable.addPresentedHandler { _ in report() }
#endif
        }
        buffer.present(drawable)
        buffer.commit()
        for sequence in sequences { client.presented(sequence) }
    }
}
#endif
