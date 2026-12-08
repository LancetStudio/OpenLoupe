import AppKit
import Metal
import MetalKit
import OpenLoupeCore
import QuartzCore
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
            slideGeneration: controller.slideGeneration
        )
    }
}

/// On-demand (`isPaused = true`) Metal tile renderer with:
/// - 0% idle CPU/GPU usage
/// - Full native Retina `CAMetalLayer` / `drawableSize` synchronization
/// - Hardware GPU mipmaps + anisotropic trilinear minification (`bias(-0.25)`) + monotonic sharp magnification
/// - Unlimited-channel hardware-additive fluorescence rendering (`r8Unorm` / `r16Unorm` / packed `rgba8Unorm` / `rgba16Unorm`)
/// - Exact per-cell ancestor fallback (never doubles fluorescence intensity over overlapping pixels)
/// - Native macOS trackpad pinch, two-finger scroll pan, mouse-wheel zoom, drag pan, and double-click zoom
@MainActor
final class SlideMetalMTKView: MTKView, MTKViewDelegate {
    private struct TileVertexUniforms {
        var tileRect: SIMD4<Float>
        var uvRect: SIMD4<Float>
        var viewportSize: SIMD2<Float>
    }

    private struct BrightfieldUniforms {
        var uvBounds: SIMD4<Float>
        var texelScale: Float
        var _pad0: Float = 0
        var _pad1: Float = 0
        var _pad2: Float = 0
    }

    private struct FluorescenceUniforms {
        var uvBounds: SIMD4<Float>
        var colorRGB: SIMD4<Float>
        var minLevel: Float
        var invRange: Float
        var invGamma: Float
        var texelScale: Float
        var componentIndex: Int32
        var _pad0: Int32 = 0
        var _pad1: Int32 = 0
        var _pad2: Int32 = 0
    }

    private enum PackPixelFormat: Sendable {
        case rgba8
        case r8
        case r16
        case rgba16

        var mtlPixelFormat: MTLPixelFormat {
            switch self {
            case .rgba8: return .rgba8Unorm
            case .r8: return .r8Unorm
            case .r16: return .r16Unorm
            case .rgba16: return .rgba16Unorm
            }
        }
    }

    private struct PreparedPack: Sendable {
        let packIndex: Int
        let width: Int
        let height: Int
        let format: PackPixelFormat
        let bytesPerRow: Int
        let data: Data
    }

    private struct GPUTextureKey: Hashable {
        let tile: TileKey
        let packIndex: Int
    }

    private struct GPUTextureEntry {
        let texture: MTLTexture
        let byteCost: Int
        var stamp: UInt64
    }

    private enum TileLoadOutcome: Sendable {
        case hit([PreparedPack])
        case empty
        case failed
    }

    private let controller: SlideDocumentController
    private var commandQueue: MTLCommandQueue?
    private var brightfieldPipeline: MTLRenderPipelineState?
    private var fluorescencePipeline: MTLRenderPipelineState?
    private var linearSampler: MTLSamplerState?

    private var gpuTextures: [GPUTextureKey: GPUTextureEntry] = [:]
    private var gpuTextureBytes: Int = 0
    private let maxGPUTextureBytes: Int = 384 * 1024 * 1024
    private let maxConcurrentTileLoads: Int = 36
    private var textureTick: UInt64 = 0

    private var inFlightKeys = Set<TileKey>()
    private var emptyKeys = Set<TileKey>()
    private var activeTasks: [TileKey: (id: UUID, task: Task<Void, Never>)] = [:]
    private var hadThrottledTiles = false
    private var lastSyncedSlideGeneration: UInt64 = 0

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
        controller.attachCanvasRenderHook { [weak self] in
            self?.needsDisplay = true
        }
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

        // Anisotropic trilinear sampler paired with hardware GPU mipmaps
        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        sampDesc.mipFilter = .linear
        sampDesc.maxAnisotropy = 4
        sampDesc.sAddressMode = .clampToEdge
        sampDesc.tAddressMode = .clampToEdge
        self.linearSampler = device.makeSamplerState(descriptor: sampDesc)
    }

    func syncWithController(slideGeneration: UInt64) {
        controller.attachCanvasRenderHook { [weak self] in
            self?.needsDisplay = true
        }
        syncBackingScaleAndDrawableSize()
        if slideGeneration != lastSyncedSlideGeneration {
            lastSyncedSlideGeneration = slideGeneration
            clearGPUCache()
            needsDisplay = true
        }
    }

    private func syncBackingScaleAndDrawableSize() {
        let scale = max(1.0, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        if let metalLayer = layer as? CAMetalLayer, abs(metalLayer.contentsScale - scale) > 0.01 {
            metalLayer.contentsScale = scale
        }
        if bounds.width > 1 && bounds.height > 1 {
            let expectedW = max(1.0, (bounds.width * scale).rounded())
            let expectedH = max(1.0, (bounds.height * scale).rounded())
            if abs(drawableSize.width - expectedW) > 0.5 || abs(drawableSize.height - expectedH) > 0.5 {
                drawableSize = CGSize(width: expectedW, height: expectedH)
            }
        }
        controller.updateBackingScaleFactor(Double(scale))
    }

    private func clearGPUCache() {
        for entry in activeTasks.values { entry.task.cancel() }
        activeTasks.removeAll()
        inFlightKeys.removeAll()
        emptyKeys.removeAll()
        hadThrottledTiles = false
        gpuTextures.removeAll()
        gpuTextureBytes = 0
    }

    // MARK: - Layout & Mouse / Trackpad / Keyboard Gestures

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncBackingScaleAndDrawableSize()
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncBackingScaleAndDrawableSize()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        syncBackingScaleAndDrawableSize()
        let newSize = bounds.size
        if newSize.width > 10 && newSize.height > 10 {
            controller.updateCanvasSize(newSize)
            needsDisplay = true
        }
    }

    override func keyDown(with event: NSEvent) {
        let disallowedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
        if controller.metadata != nil,
           event.modifierFlags.intersection(disallowedModifiers).isEmpty,
           let chars = event.charactersIgnoringModifiers?.lowercased() {
            switch chars {
            case "m":
                controller.showMinimap.toggle()
                return
            case "h":
                controller.showHUD.toggle()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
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
        syncBackingScaleAndDrawableSize()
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

        // Build active channel list & visible plane groups for this frame
        let activeChannels: [(SlideChannel, ChannelDisplaySetting)]
        let neededGroups: Set<Int>
        if meta.colorMode == .brightfieldRGB {
            activeChannels = []
            neededGroups = [0]
        } else {
            activeChannels = meta.channels.compactMap { ch in
                guard let s = controller.channelSettings.first(where: { $0.id == ch.id }), s.isVisible else { return nil }
                return (ch, s)
            }
            neededGroups = Set(activeChannels.map(\.0.planeGroup))
        }

        // Compute exact set of needed TileKeys for this viewport and cancel stale off-screen tile tasks immediately
        var neededKeys = Set<TileKey>()
        for g in neededGroups {
            for row in minRow...maxRow {
                for col in minCol...maxCol {
                    neededKeys.insert(TileKey(level: level.index, col: col, row: row, planeGroup: g))
                }
            }
        }

        // Prefer a crisp intermediate overview (<= 4 tiles, <= 1024 px) for instant panning fallback
        // instead of an ultra-coarse 80 px thumbnail.
        let fallbackOverviewLevel: PyramidLevel?
        if let crisp = meta.levels.first(where: { $0.index > level.index && $0.tilesX * $0.tilesY <= 4 && max($0.width, $0.height) <= 1024 }) {
            fallbackOverviewLevel = crisp
        } else if let coarse = meta.levels.last, coarse.index != level.index, coarse.tilesX * coarse.tilesY <= 16 {
            fallbackOverviewLevel = coarse
        } else {
            fallbackOverviewLevel = nil
        }

        if let fallback = fallbackOverviewLevel {
            for g in neededGroups {
                for r in 0..<fallback.tilesY {
                    for c in 0..<fallback.tilesX {
                        neededKeys.insert(TileKey(level: fallback.index, col: c, row: r, planeGroup: g))
                    }
                }
            }
        }

        if !activeTasks.isEmpty {
            let staleKeys = activeTasks.keys.filter { !neededKeys.contains($0) }
            for staleKey in staleKeys {
                activeTasks.removeValue(forKey: staleKey)?.task.cancel()
                inFlightKeys.remove(staleKey)
            }
        }

        // Prefetch fallback overview level tiles once so panning fallback is crisp and instant
        if let fallback = fallbackOverviewLevel {
            for g in neededGroups {
                for r in 0..<fallback.tilesY {
                    for c in 0..<fallback.tilesX {
                        let k = TileKey(level: fallback.index, col: c, row: r, planeGroup: g)
                        if gpuTextures[GPUTextureKey(tile: k, packIndex: 0)] == nil && !inFlightKeys.contains(k) && !emptyKeys.contains(k) {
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
                    let tx = Double(col * level.tileWidth)
                    let ty = Double(row * level.tileHeight)
                    let validW = min(Double(level.tileWidth), Double(level.width) - tx)
                    let validH = min(Double(level.tileHeight), Double(level.height) - ty)
                    guard validW > 0, validH > 0 else { continue }

                    let key = TileKey(level: level.index, col: col, row: row, planeGroup: 0)
                    let resolved = resolveTextureOrAncestor(
                        targetKey: key,
                        packIndex: 0,
                        targetLevel: level,
                        validW: validW,
                        validH: validH,
                        pixelsPerLevel0: pixelsPerLevel0,
                        meta: meta,
                        reader: reader,
                        generation: generation
                    )
                    guard let (tex, uvRect, texelScale) = resolved else { continue }
                    let screenRect = tileScreenRect(
                        tx: tx, ty: ty, validW: validW, validH: validH,
                        lx0: lx0, ly0: ly0, scale: levelPixelsToViewport
                    )
                    var vu = TileVertexUniforms(tileRect: screenRect, uvRect: uvRect, viewportSize: viewportSizeVec)
                    let uvBounds = SIMD4<Float>(uvRect.x, uvRect.y, uvRect.x + uvRect.z, uvRect.y + uvRect.w)
                    var bu = BrightfieldUniforms(uvBounds: uvBounds, texelScale: texelScale)
                    encoder.setVertexBytes(&vu, length: MemoryLayout<TileVertexUniforms>.stride, index: 0)
                    encoder.setFragmentBytes(&bu, length: MemoryLayout<BrightfieldUniforms>.stride, index: 0)
                    encoder.setFragmentTexture(tex, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                }
            }
        } else {
            guard let pipeline = fluorescencePipeline else { return }
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentSamplerState(sampler, index: 0)

            for (ch, setting) in activeChannels {
                let packIndex = ch.componentIndex / 4
                let subComponent = ch.componentIndex % 4
                let baseColor = SIMD4<Float>(setting.color.x, setting.color.y, setting.color.z, 0)
                let minLevel = setting.minLevel
                let invRange = 1.0 / max(setting.maxLevel - setting.minLevel, 1e-5)
                let invGamma = 1.0 / max(setting.gamma, 0.05)

                for row in minRow...maxRow {
                    for col in minCol...maxCol {
                        let tx = Double(col * level.tileWidth)
                        let ty = Double(row * level.tileHeight)
                        let validW = min(Double(level.tileWidth), Double(level.width) - tx)
                        let validH = min(Double(level.tileHeight), Double(level.height) - ty)
                        guard validW > 0, validH > 0 else { continue }

                        let key = TileKey(level: level.index, col: col, row: row, planeGroup: ch.planeGroup)
                        let resolved = resolveTextureOrAncestor(
                            targetKey: key,
                            packIndex: packIndex,
                            targetLevel: level,
                            validW: validW,
                            validH: validH,
                            pixelsPerLevel0: pixelsPerLevel0,
                            meta: meta,
                            reader: reader,
                            generation: generation
                        )
                        guard let (tex, uvRect, texelScale) = resolved else { continue }

                        // Single-channel r8Unorm/r16Unorm textures always sample `.r` (component 0).
                        let compIdx: Int32 = (tex.pixelFormat == .r8Unorm || tex.pixelFormat == .r16Unorm)
                            ? 0
                            : Int32(subComponent)
                        let uvBounds = SIMD4<Float>(uvRect.x, uvRect.y, uvRect.x + uvRect.z, uvRect.y + uvRect.w)
                        var fu = FluorescenceUniforms(
                            uvBounds: uvBounds,
                            colorRGB: baseColor,
                            minLevel: minLevel,
                            invRange: invRange,
                            invGamma: invGamma,
                            texelScale: texelScale,
                            componentIndex: compIdx
                        )

                        let screenRect = tileScreenRect(
                            tx: tx, ty: ty, validW: validW, validH: validH,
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

    /// Returns either the exact target GPU texture (clipped to `validW × validH` so edge-tile padding
    /// is never drawn) or, while streaming asynchronously, the exact cropped UV sub-rect of the closest resident ancestor tile.
    private func resolveTextureOrAncestor(
        targetKey: TileKey,
        packIndex: Int,
        targetLevel: PyramidLevel,
        validW: Double,
        validH: Double,
        pixelsPerLevel0: Double,
        meta: SlideMetadata,
        reader: any SlideReader,
        generation: UInt64
    ) -> (MTLTexture, SIMD4<Float>, Float)? {
        let gpuKey = GPUTextureKey(tile: targetKey, packIndex: packIndex)
        if var entry = gpuTextures[gpuKey] {
            textureTick &+= 1
            entry.stamp = textureTick
            gpuTextures[gpuKey] = entry
            let uSpan = Float(min(1.0, validW / Double(max(1, entry.texture.width))))
            let vSpan = Float(min(1.0, validH / Double(max(1, entry.texture.height))))
            let texelScale = Float(targetLevel.downsample * pixelsPerLevel0)
            return (entry.texture, SIMD4<Float>(0, 0, uSpan, vSpan), texelScale)
        }

        if !emptyKeys.contains(targetKey) && !inFlightKeys.contains(targetKey) {
            scheduleTileLoad(reader: reader, key: targetKey, generation: generation)
        }

        // Look up closest resident coarser pyramid ancestor covering this cell
        let tileL0X0 = Double(targetKey.col * targetLevel.tileWidth) * targetLevel.downsample
        let tileL0Y0 = Double(targetKey.row * targetLevel.tileHeight) * targetLevel.downsample
        let tileL0W = validW * targetLevel.downsample
        let tileL0H = validH * targetLevel.downsample

        for ancIdx in (targetLevel.index + 1)..<meta.levels.count {
            let ancLevel = meta.levels[ancIdx]
            let ax0 = tileL0X0 / ancLevel.downsample
            let ay0 = tileL0Y0 / ancLevel.downsample
            let aw = tileL0W / ancLevel.downsample
            let ah = tileL0H / ancLevel.downsample

            let ancCol = Int(floor(ax0 / Double(ancLevel.tileWidth)))
            let ancRow = Int(floor(ay0 / Double(ancLevel.tileHeight)))
            let ancTileKey = TileKey(level: ancIdx, col: ancCol, row: ancRow, planeGroup: targetKey.planeGroup)
            let ancGPUKey = GPUTextureKey(tile: ancTileKey, packIndex: packIndex)

            if var entry = gpuTextures[ancGPUKey] {
                textureTick &+= 1
                entry.stamp = textureTick
                gpuTextures[ancGPUKey] = entry

                let texW = Double(max(1, entry.texture.width))
                let texH = Double(max(1, entry.texture.height))
                let u0 = Float((ax0 - Double(ancCol * ancLevel.tileWidth)) / texW)
                let v0 = Float((ay0 - Double(ancRow * ancLevel.tileHeight)) / texH)
                let uw = Float(aw / texW)
                let vh = Float(ah / texH)
                let clampedU0 = min(max(u0, 0), 1)
                let clampedV0 = min(max(v0, 0), 1)
                let clampedUW = min(max(uw, 0), 1 - clampedU0)
                let clampedVH = min(max(vh, 0), 1 - clampedV0)
                let texelScale = Float(ancLevel.downsample * pixelsPerLevel0)
                return (entry.texture, SIMD4<Float>(clampedU0, clampedV0, clampedUW, clampedVH), texelScale)
            }
        }
        return nil
    }

    private func tileScreenRect(
        tx: Double, ty: Double, validW: Double, validH: Double,
        lx0: Double, ly0: Double, scale: Double
    ) -> SIMD4<Float> {
        let x0 = Float((tx - lx0) * scale)
        let y0 = Float((ty - ly0) * scale)
        let x1 = Float((tx + validW - lx0) * scale)
        let y1 = Float((ty + validH - ly0) * scale)
        return SIMD4<Float>(x0, y0, x1, y1)
    }

    // MARK: - Async Tile Streaming & GPU Texture Upload

    private nonisolated static func preparePacks(from tile: DecodedTile) -> [PreparedPack] {
        let w = tile.width
        let h = tile.height
        guard w > 0, h > 0 else { return [] }

        switch tile {
        case .rgba8(_, _, let data):
            return [PreparedPack(packIndex: 0, width: w, height: h, format: .rgba8, bytesPerRow: w * 4, data: data)]
        case .gray8(_, _, let data):
            return [PreparedPack(packIndex: 0, width: w, height: h, format: .r8, bytesPerRow: w, data: data)]
        case .gray16(_, _, let data):
            return [PreparedPack(packIndex: 0, width: w, height: h, format: .r16, bytesPerRow: w * 2, data: data)]
        case .planar8(_, _, let planes):
            let packCount = max(1, (planes.count + 3) / 4)
            let count = w * h
            var results: [PreparedPack] = []
            results.reserveCapacity(packCount)
            for packIdx in 0..<packCount {
                var interleaved = Data(count: count * 4)
                let basePlane = packIdx * 4
                interleaved.withUnsafeMutableBytes { dstRaw in
                    guard let d = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for slot in 0..<4 {
                        let pIdx = basePlane + slot
                        if pIdx < planes.count {
                            let planeLen = min(count, planes[pIdx].count)
                            planes[pIdx].withUnsafeBytes { srcRaw in
                                guard let s = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                                for i in 0..<planeLen { d[i * 4 + slot] = s[i] }
                            }
                        } else if slot == 3 {
                            for i in 0..<count { d[i * 4 + 3] = 255 }
                        }
                    }
                }
                results.append(PreparedPack(packIndex: packIdx, width: w, height: h, format: .rgba8, bytesPerRow: w * 4, data: interleaved))
            }
            return results
        case .planar16(_, _, let planes):
            let packCount = max(1, (planes.count + 3) / 4)
            let count = w * h
            var results: [PreparedPack] = []
            results.reserveCapacity(packCount)
            for packIdx in 0..<packCount {
                var interleaved = Data(count: count * 8)
                let basePlane = packIdx * 4
                interleaved.withUnsafeMutableBytes { dstRaw in
                    guard let d = dstRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                    for slot in 0..<4 {
                        let pIdx = basePlane + slot
                        if pIdx < planes.count {
                            let planeCount = min(count, planes[pIdx].count / 2)
                            planes[pIdx].withUnsafeBytes { srcRaw in
                                guard let s = srcRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                                for i in 0..<planeCount { d[i * 4 + slot] = s[i] }
                            }
                        } else if slot == 3 {
                            for i in 0..<count { d[i * 4 + 3] = UInt16.max }
                        }
                    }
                }
                results.append(PreparedPack(packIndex: packIdx, width: w, height: h, format: .rgba16, bytesPerRow: w * 8, data: interleaved))
            }
            return results
        }
    }

    private func scheduleTileLoad(reader: any SlideReader, key: TileKey, generation: UInt64) {
        guard inFlightKeys.count < maxConcurrentTileLoads else {
            hadThrottledTiles = true
            return
        }
        inFlightKeys.insert(key)
        let cache = controller.tileCache
        let taskID = UUID()

        let task = Task {
            let outcome: TileLoadOutcome
            if let cached = await cache.tile(for: key) {
                let packs = await Task.detached(priority: .userInitiated) {
                    Self.preparePacks(from: cached)
                }.value
                outcome = packs.isEmpty ? .empty : .hit(packs)
            } else {
                do {
                    if Task.isCancelled {
                        outcome = .failed
                    } else {
                        let loaded = try await Task.detached(priority: .userInitiated) {
                            try await reader.readTile(
                                level: key.level,
                                col: key.col,
                                row: key.row,
                                planeGroup: key.planeGroup
                            )
                        }.value
                        if let loaded {
                            await cache.insert(loaded, for: key)
                            let packs = await Task.detached(priority: .userInitiated) {
                                Self.preparePacks(from: loaded)
                            }.value
                            outcome = packs.isEmpty ? .empty : .hit(packs)
                        } else {
                            outcome = .empty
                        }
                    }
                } catch {
                    outcome = .failed
                }
            }

            await MainActor.run {
                if self.activeTasks[key]?.id == taskID {
                    self.activeTasks.removeValue(forKey: key)
                    self.inFlightKeys.remove(key)
                }
                guard !Task.isCancelled, generation == self.controller.slideGeneration else { return }

                switch outcome {
                case .empty:
                    self.emptyKeys.insert(key)
                    if self.hadThrottledTiles && self.inFlightKeys.count < self.maxConcurrentTileLoads {
                        self.hadThrottledTiles = false
                        self.needsDisplay = true
                    }
                case .failed:
                    // Do not permanently blacklist transient I/O or cancellation failures.
                    if self.hadThrottledTiles && self.inFlightKeys.count < self.maxConcurrentTileLoads {
                        self.hadThrottledTiles = false
                        self.needsDisplay = true
                    }
                case .hit(let packs):
                    let uploaded = self.uploadPreparedPacksToGPU(packs)
                    if !uploaded.isEmpty {
                        for item in uploaded {
                            let gKey = GPUTextureKey(tile: key, packIndex: item.packIndex)
                            self.insertGPUTexture(item.texture, cost: item.byteCost, for: gKey)
                        }
                        self.hadThrottledTiles = false
                        self.needsDisplay = true
                    }
                }
            }
        }
        activeTasks[key] = (id: taskID, task: task)
    }

    private func uploadPreparedPacksToGPU(_ packs: [PreparedPack]) -> [(packIndex: Int, texture: MTLTexture, byteCost: Int)] {
        guard let device else { return [] }
        var results: [(Int, MTLTexture, Int)] = []
        results.reserveCapacity(packs.count)
        var texturesForMipmaps: [MTLTexture] = []

        for pack in packs {
            let w = pack.width
            let h = pack.height
            guard w > 0, h > 0 else { continue }
            let mipLevels = max(1, Int(floor(log2(Double(max(w, h))))) + 1)

            let desc = MTLTextureDescriptor()
            desc.textureType = .type2D
            desc.width = w
            desc.height = h
            desc.mipmapLevelCount = mipLevels
            desc.pixelFormat = pack.format.mtlPixelFormat
            desc.usage = [.shaderRead]
            desc.storageMode = .shared

            guard let tex = device.makeTexture(descriptor: desc) else { continue }
            let region = MTLRegionMake2D(0, 0, w, h)
            pack.data.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    tex.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: pack.bytesPerRow)
                }
            }
            if mipLevels > 1 {
                texturesForMipmaps.append(tex)
            }
            let mipCost = mipLevels > 1 ? Int(Double(pack.data.count) * 1.34) : pack.data.count
            results.append((pack.packIndex, tex, mipCost))
        }

        // Batch GPU mipmap generation into one command buffer on the same serial queue so mipmaps
        // are guaranteed complete before the subsequent render pass samples these textures.
        if !texturesForMipmaps.isEmpty,
           let cmdBuf = commandQueue?.makeCommandBuffer(),
           let blit = cmdBuf.makeBlitCommandEncoder() {
            for tex in texturesForMipmaps {
                blit.generateMipmaps(for: tex)
            }
            blit.endEncoding()
            cmdBuf.commit()
        }

        return results
    }

    private func insertGPUTexture(_ tex: MTLTexture, cost: Int, for key: GPUTextureKey) {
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
    struct BrightfieldUniforms { float4 uvBounds; float texelScale; float _pad0; float _pad1; float _pad2; };
    struct FluorescenceUniforms { float4 uvBounds; float4 colorRGB; float minLevel; float invRange; float invGamma; float texelScale; int componentIndex; int _pad0; int _pad1; int _pad2; };
    struct VertexOut { float4 position [[position]]; float2 uv; };
    vertex VertexOut slideQuadVertex(uint vertexID [[vertex_id]], constant TileVertexUniforms &u [[buffer(0)]]) {
        constexpr float2 corners[6] = { float2(0,0), float2(1,0), float2(0,1), float2(1,0), float2(1,1), float2(0,1) };
        float2 c = corners[vertexID];
        float2 px = mix(u.tileRect.xy, u.tileRect.zw, c);
        float2 ndc = float2((px.x / max(u.viewportSize.x, 1.0)) * 2.0 - 1.0, 1.0 - (px.y / max(u.viewportSize.y, 1.0)) * 2.0);
        VertexOut out; out.position = float4(ndc, 0.0, 1.0); out.uv = u.uvRect.xy + c * u.uvRect.zw; return out;
    }
    static inline float4 sampleSharpTile(texture2d<float> tileTex, sampler tileSampler, float2 uv, float4 uvBounds, float texelScale) {
        float2 texSize = float2(tileTex.get_width(), tileTex.get_height());
        float2 invTexSize = 1.0 / max(texSize, float2(1.0));
        float2 minUV = uvBounds.xy + 0.5 * invTexSize;
        float2 maxUV = max(minUV, uvBounds.zw - 0.5 * invTexSize);
        if (texelScale > 1.02) {
            float2 p = uv * texSize - 0.5;
            float2 i = floor(p);
            float2 f = p - i;
            float sharpness = clamp(texelScale, 1.0, 4.0);
            float2 fSharp = clamp((f - 0.5) * sharpness + 0.5, 0.0, 1.0);
            float2 uvSharp = clamp((i + fSharp + 0.5) * invTexSize, minUV, maxUV);
            return tileTex.sample(tileSampler, uvSharp, level(0.0));
        }
        return tileTex.sample(tileSampler, clamp(uv, minUV, maxUV), bias(-0.25));
    }
    fragment float4 brightfieldTileFragment(VertexOut in [[stage_in]], texture2d<float> tileTex [[texture(0)]], sampler tileSampler [[sampler(0)]], constant BrightfieldUniforms &u [[buffer(0)]]) {
        return float4(sampleSharpTile(tileTex, tileSampler, in.uv, u.uvBounds, u.texelScale).rgb, 1.0);
    }
    fragment float4 fluorescenceTileFragment(VertexOut in [[stage_in]], texture2d<float> tileTex [[texture(0)]], sampler tileSampler [[sampler(0)]], constant FluorescenceUniforms &u [[buffer(0)]]) {
        float4 s = sampleSharpTile(tileTex, tileSampler, in.uv, u.uvBounds, u.texelScale);
        float raw = s.r;
        if (u.componentIndex == 1) { raw = s.g; }
        else if (u.componentIndex == 2) { raw = s.b; }
        else if (u.componentIndex == 3) { raw = s.a; }
        float norm = clamp((raw - u.minLevel) * u.invRange, 0.0, 1.0);
        float val = (abs(u.invGamma - 1.0) < 0.001) ? norm : pow(norm, u.invGamma);
        return float4(val * u.colorRGB.xyz, 1.0);
    }
    """
}
