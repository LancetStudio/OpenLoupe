import AppKit
import Metal
import MetalKit
import OpenLoupeCore
import SwiftUI
import simd

struct SlideMetalCanvasView: NSViewRepresentable {
    var controller: SlideDocumentController

    func makeNSView(context: Context) -> SlideMetalMTKView {
        let device = MTLCreateSystemDefaultDevice()
        let view = SlideMetalMTKView(frame: .zero, device: device, controller: controller)
        return view
    }

    func updateNSView(_ nsView: SlideMetalMTKView, context: Context) {
        nsView.syncWithController(
            slideGeneration: controller.slideGeneration,
            renderTick: controller.renderTick
        )
    }
}

/// On-demand (`isPaused = true`) Metal tile renderer with:
/// - 0% idle CPU/GPU usage
/// - Unlimited-channel hardware-additive fluorescence rendering (`r8Unorm` / `r16Unorm` / packed `rgba8Unorm`)
/// - Exact per-cell ancestor fallback (never doubles fluorescence intensity over overlapping pixels)
/// - Native macOS trackpad pinch, two-finger scroll pan, mouse-wheel zoom, drag pan, and double-click zoom
@MainActor
final class SlideMetalMTKView: MTKView, MTKViewDelegate {
    private struct TileVertexUniforms {
        var tileRect: SIMD4<Float>
        var uvRect: SIMD4<Float>
        var viewportSize: SIMD2<Float>
    }

    private struct FluorescenceUniforms {
        var colorRGB: SIMD3<Float>
        var minLevel: Float
        var invRange: Float
        var invGamma: Float
        var componentIndex: Int32
        var _pad: Int32 = 0
    }

    private struct GPUTextureEntry {
        let texture: MTLTexture
        let byteCost: Int
        var stamp: UInt64
    }

    private let controller: SlideDocumentController
    private var commandQueue: MTLCommandQueue?
    private var brightfieldPipeline: MTLRenderPipelineState?
    private var fluorescencePipeline: MTLRenderPipelineState?
    private var linearSampler: MTLSamplerState?

    private var gpuTextures: [TileKey: GPUTextureEntry] = [:]
    private var gpuTextureBytes: Int = 0
    private let maxGPUTextureBytes: Int = 256 * 1024 * 1024
    private var textureTick: UInt64 = 0

    private var inFlightKeys = Set<TileKey>()
    private var emptyKeys = Set<TileKey>()
    private var activeTasks: [TileKey: Task<Void, Never>] = [:]
    private var hadThrottledTiles = false
    private var lastSyncedSlideGeneration: UInt64 = 0
    private var lastSyncedRenderTick: UInt64 = 0

    private var lastDragLocation: NSPoint?
    private var isDragging = false

    init(frame frameRect: CGRect, device: MTLDevice?, controller: SlideDocumentController) {
        self.controller = controller
        super.init(frame: frameRect, device: device)

        self.colorPixelFormat = .bgra8Unorm
        self.framebufferOnly = true
        self.isPaused = true
        self.enableSetNeedsDisplay = true
        self.autoResizeDrawable = true
        self.delegate = self

        setupMetalPipelines()
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupMetalPipelines() {
        guard let device else { return }
        self.commandQueue = device.makeCommandQueue()

        let library: MTLLibrary?
        if let defaultLib = device.makeDefaultLibrary() {
            library = defaultLib
        } else if let shaderURL = Bundle.main.url(forResource: "SlideShaders", withExtension: "metal"),
                  let source = try? String(contentsOf: shaderURL, encoding: .utf8),
                  let compiled = try? device.makeLibrary(source: source, options: nil) {
            library = compiled
        } else {
            library = try? device.makeLibrary(source: Self.embeddedShaderFallback, options: nil)
        }
        guard let library,
              let vert = library.makeFunction(name: "slideQuadVertex"),
              let bfFrag = library.makeFunction(name: "brightfieldTileFragment"),
              let flFrag = library.makeFunction(name: "fluorescenceTileFragment") else {
            return
        }

        // Brightfield pipeline (opaque replace)
        let bfDesc = MTLRenderPipelineDescriptor()
        bfDesc.vertexFunction = vert
        bfDesc.fragmentFunction = bfFrag
        bfDesc.colorAttachments[0].pixelFormat = colorPixelFormat
        bfDesc.colorAttachments[0].isBlendingEnabled = false
        self.brightfieldPipeline = try? device.makeRenderPipelineState(descriptor: bfDesc)

        // Fluorescence pipeline (hardware additive RGB blending — supports unlimited channels)
        let flDesc = MTLRenderPipelineDescriptor()
        flDesc.vertexFunction = vert
        flDesc.fragmentFunction = flFrag
        flDesc.colorAttachments[0].pixelFormat = colorPixelFormat
        flDesc.colorAttachments[0].isBlendingEnabled = true
        flDesc.colorAttachments[0].rgbBlendOperation = .add
        flDesc.colorAttachments[0].sourceRGBBlendFactor = .one
        flDesc.colorAttachments[0].destinationRGBBlendFactor = .one
        flDesc.colorAttachments[0].alphaBlendOperation = .max
        flDesc.colorAttachments[0].sourceAlphaBlendFactor = .one
        flDesc.colorAttachments[0].destinationAlphaBlendFactor = .one
        self.fluorescencePipeline = try? device.makeRenderPipelineState(descriptor: flDesc)

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        sampDesc.sAddressMode = .clampToEdge
        sampDesc.tAddressMode = .clampToEdge
        self.linearSampler = device.makeSamplerState(descriptor: sampDesc)
    }

    func syncWithController(slideGeneration: UInt64, renderTick: UInt64) {
        var shouldRedraw = false
        if slideGeneration != lastSyncedSlideGeneration {
            lastSyncedSlideGeneration = slideGeneration
            clearGPUCache()
            shouldRedraw = true
        }
        if renderTick != lastSyncedRenderTick {
            lastSyncedRenderTick = renderTick
            shouldRedraw = true
        }
        if shouldRedraw {
            needsDisplay = true
        }
    }

    private func clearGPUCache() {
        for task in activeTasks.values { task.cancel() }
        activeTasks.removeAll()
        inFlightKeys.removeAll()
        emptyKeys.removeAll()
        hadThrottledTiles = false
        gpuTextures.removeAll()
        gpuTextureBytes = 0
    }

    // MARK: - Layout & Mouse / Trackpad Gestures

    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        let newSize = bounds.size
        if newSize.width > 10 && newSize.height > 10 && newSize != controller.canvasPointSize {
            let hadZero = controller.canvasPointSize.width <= 10
            controller.canvasPointSize = newSize
            if hadZero && controller.metadata != nil {
                controller.fitToWindow()
            }
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 {
            let pt = convert(event.locationInWindow, from: nil)
            let topLeftPt = CGPoint(x: pt.x, y: bounds.height - pt.y)
            let factor = event.modifierFlags.contains(.shift) ? 0.5 : 2.0
            controller.zoom(by: factor, anchorInView: topLeftPt)
            needsDisplay = true
            return
        }
        lastDragLocation = convert(event.locationInWindow, from: nil)
        isDragging = true
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging, let prev = lastDragLocation else { return }
        let cur = convert(event.locationInWindow, from: nil)
        let dx = cur.x - prev.x
        let dy = -(cur.y - prev.y) // NSView y grows upward; slide y grows downward
        lastDragLocation = cur
        controller.pan(deltaViewPoints: CGSize(width: dx, height: dy))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if isDragging {
            isDragging = false
            lastDragLocation = nil
            NSCursor.pop()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let topLeftPt = CGPoint(x: pt.x, y: bounds.height - pt.y)

        // Trackpad two-finger scroll pans smoothly; Option/Cmd+scroll or discrete mouse wheel zooms.
        let forceZoom = event.modifierFlags.contains(.option) || event.modifierFlags.contains(.command)
        if event.hasPreciseScrollingDeltas && !forceZoom {
            controller.pan(deltaViewPoints: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
        } else {
            let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.01 : event.scrollingDeltaY * 0.08
            let factor = exp(Double(delta))
            controller.zoom(by: factor, anchorInView: topLeftPt)
        }
        needsDisplay = true
    }

    override func magnify(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let topLeftPt = CGPoint(x: pt.x, y: bounds.height - pt.y)
        let factor = max(0.2, 1.0 + Double(event.magnification))
        controller.zoom(by: factor, anchorInView: topLeftPt)
        needsDisplay = true
    }

    // MARK: - MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        needsDisplay = true
    }

    func draw(in view: MTKView) {
        guard let commandQueue,
              let descriptor = currentRenderPassDescriptor,
              let drawable = currentDrawable else { return }

        let bg = controller.metadata?.backgroundColor ?? SIMD3<Float>(0.11, 0.11, 0.12)
        descriptor.colorAttachments[0].clearColor = MTLClearColor(
            red: Double(bg.x), green: Double(bg.y), blue: Double(bg.z), alpha: 1.0
        )
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].storeAction = .store

        guard let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: descriptor) else { return }

        if let reader = controller.reader,
           let meta = controller.metadata,
           let linearSampler,
           drawableSize.width > 1, drawableSize.height > 1 {
            renderSlide(
                reader: reader,
                meta: meta,
                encoder: encoder,
                sampler: linearSampler
            )
        }

        encoder.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    private func renderSlide(
        reader: any SlideReader,
        meta: SlideMetadata,
        encoder: MTLRenderCommandEncoder,
        sampler: MTLSamplerState
    ) {
        let backingScale = Double(drawableSize.width) / max(1.0, Double(bounds.width))
        let viewW = Double(drawableSize.width)
        let viewH = Double(drawableSize.height)
        let pixelsPerLevel0 = controller.viewport.scale * backingScale
        let targetDownsample = 1.0 / max(pixelsPerLevel0, 1e-6)
        let level = reader.bestLevel(forDownsample: targetDownsample)

        // Visible rectangle in `level` coordinates
        let visL0 = controller.viewport.visibleLevel0Rect(viewSize: bounds.size)
        let lx0 = visL0.minX / level.downsample
        let ly0 = visL0.minY / level.downsample
        let lx1 = visL0.maxX / level.downsample
        let ly1 = visL0.maxY / level.downsample

        let minCol = max(0, Int(floor(lx0 / Double(level.tileWidth))))
        let maxCol = min(level.tilesX - 1, Int(floor((lx1 - 1e-6) / Double(level.tileWidth))))
        let minRow = max(0, Int(floor(ly0 / Double(level.tileHeight))))
        let maxRow = min(level.tilesY - 1, Int(floor((ly1 - 1e-6) / Double(level.tileHeight))))
        guard minCol <= maxCol, minRow <= maxRow else { return }

        let levelPixelsToViewport = level.downsample * pixelsPerLevel0
        let viewportSizeVec = SIMD2<Float>(Float(viewW), Float(viewH))
        let generation = controller.slideGeneration

        // Also prefetch coarsest overview level tiles once so fallback is always instant
        if let coarse = meta.levels.last, coarse.index != level.index, coarse.tilesX * coarse.tilesY <= 16 {
            let neededGroups: Set<Int> = meta.colorMode == .brightfieldRGB
                ? [0]
                : Set(meta.channels.compactMap { ch in
                    controller.channelSettings.first(where: { $0.id == ch.id })?.isVisible == true ? ch.planeGroup : nil
                })
            for g in neededGroups {
                for r in 0..<coarse.tilesY {
                    for c in 0..<coarse.tilesX {
                        let k = TileKey(level: coarse.index, col: c, row: r, planeGroup: g)
                        if gpuTextures[k] == nil && !inFlightKeys.contains(k) && !emptyKeys.contains(k) {
                            scheduleTileLoad(reader: reader, key: k, generation: generation)
                        }
                    }
                }
            }
        }

        if meta.colorMode == .brightfieldRGB {
            guard let pipeline = brightfieldPipeline else { return }
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentSamplerState(sampler, index: 0)

            for row in minRow...maxRow {
                for col in minCol...maxCol {
                    let key = TileKey(level: level.index, col: col, row: row, planeGroup: 0)
                    let resolved = resolveTextureOrAncestor(
                        targetKey: key,
                        targetLevel: level,
                        meta: meta,
                        reader: reader,
                        generation: generation
                    )
                    guard let (tex, uvRect) = resolved else { continue }
                    let screenRect = tileScreenRect(
                        col: col, row: row, level: level,
                        lx0: lx0, ly0: ly0, scale: levelPixelsToViewport
                    )
                    var vu = TileVertexUniforms(tileRect: screenRect, uvRect: uvRect, viewportSize: viewportSizeVec)
                    encoder.setVertexBytes(&vu, length: MemoryLayout<TileVertexUniforms>.stride, index: 0)
                    encoder.setFragmentTexture(tex, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                }
            }
        } else {
            guard let pipeline = fluorescencePipeline else { return }
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentSamplerState(sampler, index: 0)

            let activeChannels: [(SlideChannel, ChannelDisplaySetting)] = meta.channels.compactMap { ch in
                guard let s = controller.channelSettings.first(where: { $0.id == ch.id }), s.isVisible else { return nil }
                return (ch, s)
            }

            for (ch, setting) in activeChannels {
                let isSinglePlaneTex = false
                var fu = FluorescenceUniforms(
                    colorRGB: setting.color,
                    minLevel: setting.minLevel,
                    invRange: 1.0 / max(setting.maxLevel - setting.minLevel, 1e-5),
                    invGamma: 1.0 / max(setting.gamma, 0.05),
                    componentIndex: Int32(isSinglePlaneTex ? 0 : ch.componentIndex)
                )

                for row in minRow...maxRow {
                    for col in minCol...maxCol {
                        let key = TileKey(level: level.index, col: col, row: row, planeGroup: ch.planeGroup)
                        let resolved = resolveTextureOrAncestor(
                            targetKey: key,
                            targetLevel: level,
                            meta: meta,
                            reader: reader,
                            generation: generation
                        )
                        guard let (tex, uvRect) = resolved else { continue }

                        // Single-channel r8Unorm/r16Unorm textures always sample `.r` (component 0).
                        if tex.pixelFormat == .r8Unorm || tex.pixelFormat == .r16Unorm {
                            fu.componentIndex = 0
                        } else {
                            fu.componentIndex = Int32(ch.componentIndex)
                        }

                        let screenRect = tileScreenRect(
                            col: col, row: row, level: level,
                            lx0: lx0, ly0: ly0, scale: levelPixelsToViewport
                        )
                        var vu = TileVertexUniforms(tileRect: screenRect, uvRect: uvRect, viewportSize: viewportSizeVec)
                        encoder.setVertexBytes(&vu, length: MemoryLayout<TileVertexUniforms>.stride, index: 0)
                        encoder.setFragmentBytes(&fu, length: MemoryLayout<FluorescenceUniforms>.stride, index: 0)
                        encoder.setFragmentTexture(tex, index: 0)
                        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                    }
                }
            }
        }
    }

    /// Returns either the exact target GPU texture (with `uvRect = [0,0,1,1]`) or, while the target
    /// is still streaming asynchronously, the exact cropped UV sub-rect of the closest resident ancestor tile.
    private func resolveTextureOrAncestor(
        targetKey: TileKey,
        targetLevel: PyramidLevel,
        meta: SlideMetadata,
        reader: any SlideReader,
        generation: UInt64
    ) -> (MTLTexture, SIMD4<Float>)? {
        if var entry = gpuTextures[targetKey] {
            textureTick &+= 1
            entry.stamp = textureTick
            gpuTextures[targetKey] = entry
            return (entry.texture, SIMD4<Float>(0, 0, 1, 1))
        }

        if !emptyKeys.contains(targetKey) && !inFlightKeys.contains(targetKey) {
            scheduleTileLoad(reader: reader, key: targetKey, generation: generation)
        }

        // Look up closest resident coarser pyramid ancestor covering this cell
        let tileL0X0 = Double(targetKey.col * targetLevel.tileWidth) * targetLevel.downsample
        let tileL0Y0 = Double(targetKey.row * targetLevel.tileHeight) * targetLevel.downsample
        let tileL0W = Double(targetLevel.tileWidth) * targetLevel.downsample
        let tileL0H = Double(targetLevel.tileHeight) * targetLevel.downsample

        for ancIdx in (targetLevel.index + 1)..<meta.levels.count {
            let ancLevel = meta.levels[ancIdx]
            let ax0 = tileL0X0 / ancLevel.downsample
            let ay0 = tileL0Y0 / ancLevel.downsample
            let aw = tileL0W / ancLevel.downsample
            let ah = tileL0H / ancLevel.downsample

            let ancCol = Int(floor(ax0 / Double(ancLevel.tileWidth)))
            let ancRow = Int(floor(ay0 / Double(ancLevel.tileHeight)))
            let ancKey = TileKey(level: ancIdx, col: ancCol, row: ancRow, planeGroup: targetKey.planeGroup)

            if var entry = gpuTextures[ancKey] {
                textureTick &+= 1
                entry.stamp = textureTick
                gpuTextures[ancKey] = entry

                let u0 = Float((ax0 - Double(ancCol * ancLevel.tileWidth)) / Double(ancLevel.tileWidth))
                let v0 = Float((ay0 - Double(ancRow * ancLevel.tileHeight)) / Double(ancLevel.tileHeight))
                let uw = Float(aw / Double(ancLevel.tileWidth))
                let vh = Float(ah / Double(ancLevel.tileHeight))
                let clampedU0 = min(max(u0, 0), 1)
                let clampedV0 = min(max(v0, 0), 1)
                let clampedUW = min(max(uw, 0), 1 - clampedU0)
                let clampedVH = min(max(vh, 0), 1 - clampedV0)
                return (entry.texture, SIMD4<Float>(clampedU0, clampedV0, clampedUW, clampedVH))
            }
        }
        return nil
    }

    private func tileScreenRect(
        col: Int, row: Int, level: PyramidLevel,
        lx0: Double, ly0: Double, scale: Double
    ) -> SIMD4<Float> {
        let tx = Double(col * level.tileWidth)
        let ty = Double(row * level.tileHeight)
        let tw = Double(level.tileWidth)
        let th = Double(level.tileHeight)
        let sx = Float((tx - lx0) * scale)
        let sy = Float((ty - ly0) * scale)
        let sw = Float(tw * scale)
        let sh = Float(th * scale)
        return SIMD4<Float>(sx, sy, sw, sh)
    }

    // MARK: - Async Tile Streaming & GPU Texture Upload

    private func scheduleTileLoad(reader: any SlideReader, key: TileKey, generation: UInt64) {
        guard inFlightKeys.count < 24 else {
            hadThrottledTiles = true
            return
        }
        inFlightKeys.insert(key)
        let cache = controller.tileCache

        let task = Task {
            let decoded: DecodedTile?
            if let cached = await cache.tile(for: key) {
                decoded = cached
            } else {
                let loaded = try? await Task.detached(priority: .userInitiated) {
                    try await reader.readTile(
                        level: key.level,
                        col: key.col,
                        row: key.row,
                        planeGroup: key.planeGroup
                    )
                }.value
                if let loaded {
                    await cache.insert(loaded, for: key)
                }
                decoded = loaded
            }

            await MainActor.run {
                self.inFlightKeys.remove(key)
                self.activeTasks.removeValue(forKey: key)
                guard !Task.isCancelled, generation == self.controller.slideGeneration else { return }

                guard let decoded else {
                    self.emptyKeys.insert(key)
                    if self.hadThrottledTiles && self.inFlightKeys.count < 16 {
                        self.hadThrottledTiles = false
                        self.needsDisplay = true
                    }
                    return
                }
                if let (tex, cost) = self.uploadToGPU(decoded) {
                    self.insertGPUTexture(tex, cost: cost, for: key)
                    self.hadThrottledTiles = false
                    self.needsDisplay = true
                }
            }
        }
        activeTasks[key] = task
    }

    private func uploadToGPU(_ tile: DecodedTile) -> (MTLTexture, Int)? {
        guard let device else { return nil }
        let w = tile.width
        let h = tile.height
        guard w > 0, h > 0 else { return nil }

        let desc = MTLTextureDescriptor()
        desc.textureType = .type2D
        desc.width = w
        desc.height = h
        desc.usage = [.shaderRead]
        desc.storageMode = .shared

        let region = MTLRegionMake2D(0, 0, w, h)

        switch tile {
        case .rgba8(_, _, let data):
            desc.pixelFormat = .rgba8Unorm
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            data.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    tex.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: w * 4)
                }
            }
            return (tex, w * h * 4)

        case .gray8(_, _, let data):
            desc.pixelFormat = .r8Unorm
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            data.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    tex.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: w)
                }
            }
            return (tex, w * h)

        case .gray16(_, _, let data):
            desc.pixelFormat = .r16Unorm
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            data.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    tex.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: w * 2)
                }
            }
            return (tex, w * h * 2)

        case .planar8(_, _, let planes):
            // Pack up to 3 fluorescence planes back into one rgba8Unorm texture so one GPU texture
            // serves all 3 channels in the FilterLevel with zero extra VRAM duplication!
            desc.pixelFormat = .rgba8Unorm
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            var interleaved = Data(count: w * h * 4)
            let count = w * h
            interleaved.withUnsafeMutableBytes { dstRaw in
                guard let d = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                let p0 = planes.count > 0 ? planes[0] : nil
                let p1 = planes.count > 1 ? planes[1] : nil
                let p2 = planes.count > 2 ? planes[2] : nil
                p0?.withUnsafeBytes { rRaw in
                    guard let r = rRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for i in 0..<count { d[i * 4] = r[i] }
                }
                p1?.withUnsafeBytes { gRaw in
                    guard let g = gRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for i in 0..<count { d[i * 4 + 1] = g[i] }
                }
                p2?.withUnsafeBytes { bRaw in
                    guard let b = bRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for i in 0..<count { d[i * 4 + 2] = b[i] }
                }
                for i in 0..<count { d[i * 4 + 3] = 255 }
            }
            interleaved.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    tex.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: w * 4)
                }
            }
            return (tex, w * h * 4)

        case .planar16(_, _, let planes):
            desc.pixelFormat = .rgba16Unorm
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            var interleaved = Data(count: w * h * 8)
            let count = w * h
            interleaved.withUnsafeMutableBytes { dstRaw in
                guard let d = dstRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                for c in 0..<min(3, planes.count) {
                    planes[c].withUnsafeBytes { sRaw in
                        guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                        for i in 0..<count { d[i * 4 + c] = s[i] }
                    }
                }
                for i in 0..<count { d[i * 4 + 3] = UInt16.max }
            }
            interleaved.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    tex.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: w * 8)
                }
            }
            return (tex, w * h * 8)
        }
    }

    private func insertGPUTexture(_ tex: MTLTexture, cost: Int, for key: TileKey) {
        if let old = gpuTextures.removeValue(forKey: key) {
            gpuTextureBytes -= old.byteCost
        }
        textureTick &+= 1
        gpuTextures[key] = GPUTextureEntry(texture: tex, byteCost: cost, stamp: textureTick)
        gpuTextureBytes += cost

        if gpuTextureBytes > maxGPUTextureBytes {
            let sorted = gpuTextures.sorted { $0.value.stamp < $1.value.stamp }.map(\.key)
            let target = Int(Double(maxGPUTextureBytes) * 0.75)
            for oldKey in sorted {
                if gpuTextureBytes <= target { break }
                if let removed = gpuTextures.removeValue(forKey: oldKey) {
                    gpuTextureBytes -= removed.byteCost
                }
            }
        }
    }

    private static let embeddedShaderFallback = """
    #include <metal_stdlib>
    using namespace metal;
    struct TileVertexUniforms { float4 tileRect; float4 uvRect; float2 viewportSize; };
    struct FluorescenceUniforms { float3 colorRGB; float minLevel; float invRange; float invGamma; int componentIndex; int _pad; };
    struct VertexOut { float4 position [[position]]; float2 uv; };
    vertex VertexOut slideQuadVertex(uint vertexID [[vertex_id]], constant TileVertexUniforms &u [[buffer(0)]]) {
        constexpr float2 corners[6] = { float2(0,0), float2(1,0), float2(0,1), float2(1,0), float2(1,1), float2(0,1) };
        float2 c = corners[vertexID];
        float2 px = u.tileRect.xy + c * u.tileRect.zw;
        float2 ndc = float2((px.x / max(u.viewportSize.x, 1.0)) * 2.0 - 1.0, 1.0 - (px.y / max(u.viewportSize.y, 1.0)) * 2.0);
        VertexOut out; out.position = float4(ndc, 0.0, 1.0); out.uv = u.uvRect.xy + c * u.uvRect.zw; return out;
    }
    fragment float4 brightfieldTileFragment(VertexOut in [[stage_in]], texture2d<float> tileTex [[texture(0)]], sampler tileSampler [[sampler(0)]]) {
        return float4(tileTex.sample(tileSampler, in.uv).rgb, 1.0);
    }
    fragment float4 fluorescenceTileFragment(VertexOut in [[stage_in]], texture2d<float> tileTex [[texture(0)]], sampler tileSampler [[sampler(0)]], constant FluorescenceUniforms &u [[buffer(0)]]) {
        float4 s = tileTex.sample(tileSampler, in.uv);
        float raw = (u.componentIndex == 1) ? s.g : ((u.componentIndex == 2) ? s.b : s.r);
        float norm = clamp((raw - u.minLevel) * u.invRange, 0.0, 1.0);
        float val = (abs(u.invGamma - 1.0) < 0.001) ? norm : pow(norm, u.invGamma);
        return float4(val * u.colorRGB, 1.0);
    }
    """
}
