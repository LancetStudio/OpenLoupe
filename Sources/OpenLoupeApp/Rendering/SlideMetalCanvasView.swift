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
/// - Native macOS scroll-wheel zoom (standard, smooth-scroll & Magic Mouse), trackpad pinch zoom, drag pan, and double-click zoom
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
    private var overviewFallbackTexture: MTLTexture?
    private var overviewFallbackSourceID: ObjectIdentifier?
    private var overviewFallbackByteCost: Int = 0
    private let maxGPUTextureBytes: Int
    private let maxConcurrentTileLoads: Int = 36
    private var textureTick: UInt64 = 0

    private var inFlightKeys = Set<TileKey>()
    private var emptyKeys = Set<TileKey>()
    private var protectedTileKeys = Set<TileKey>()
    private var activeTasks: [TileKey: (id: UUID, task: Task<Void, Never>)] = [:]
    /// Counts every tile load task actually running off-main until completion (never decremented early on cancel).
    private var activeBackgroundLoadCount: Int = 0
    private var hadThrottledTiles = false
    private var lastSyncedSlideGeneration: UInt64 = 0

    private enum DragInteraction {
        case panSlide(lastViewPoint: NSPoint)
        case drawFreeRegion(startLevel0: CGPoint)
        case moveCaptureBox(lastTopLeftPoint: CGPoint)
        case resizeFreeRegion(handle: CaptureHandle, initialLevel0Rect: CGRect)
    }

    private var dragInteraction: DragInteraction?
    private var pointerTrackingArea: NSTrackingArea?
    private var accessibilityNotifyTask: Task<Void, Never>?
    private var lastAnnouncedAccessibilityValue: String?

    init(frame frameRect: CGRect, device: MTLDevice?, controller: SlideDocumentController) {
        self.controller = controller
        let recommendedBytes = Int(device?.recommendedMaxWorkingSetSize ?? 0)
        let dynamicBudget = recommendedBytes > 0 ? (recommendedBytes / 5) : (512 * 1024 * 1024)
        self.maxGPUTextureBytes = min(1024 * 1024 * 1024, max(512 * 1024 * 1024, dynamicBudget))
        super.init(frame: frameRect, device: device)

        self.colorPixelFormat = .bgra8Unorm
        self.colorspace = SlideCompositor.outputColorSpace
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
        let windowScale = window?.backingScaleFactor
        let scale = max(1.0, windowScale ?? NSScreen.main?.backingScaleFactor ?? 2.0)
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
        // Only sync display backing scale to controller when attached to an actual NSWindow;
        // avoids clobbering a secondary monitor's scale with NSScreen.main while detached.
        if let windowScale {
            controller.updateBackingScaleFactor(Double(max(1.0, windowScale)))
        }
    }

    private func clearGPUCache() {
        dragInteraction = nil
        accessibilityNotifyTask?.cancel()
        accessibilityNotifyTask = nil
        lastAnnouncedAccessibilityValue = nil
        for entry in activeTasks.values { entry.task.cancel() }
        activeTasks.removeAll()
        inFlightKeys.removeAll()
        emptyKeys.removeAll()
        protectedTileKeys.removeAll()
        hadThrottledTiles = false
        gpuTextures.removeAll()
        gpuTextureBytes = 0
        overviewFallbackTexture = nil
        overviewFallbackSourceID = nil
        overviewFallbackByteCost = 0
    }

    // MARK: - Layout, Accessibility & Mouse / Trackpad / Keyboard Gestures

    override var acceptsFirstResponder: Bool { true }

    override func isAccessibilityElement() -> Bool {
        controller.metadata != nil
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .image
    }

    override func accessibilityLabel() -> String? {
        guard let meta = controller.metadata else { return nil }
        return AppLanguageStore.shared.format("%@ slide canvas", meta.title)
    }

    override func accessibilityValue() -> Any? {
        currentAccessibilityValueString()
    }

    private func currentAccessibilityValueString() -> String? {
        guard let meta = controller.metadata else { return nil }
        let mag = SlideMagnification.formatMagnification(controller.currentDisplayMagnification)
        let cx = min(max(Int((controller.viewport.centerX / Double(max(1, meta.baseWidth)) * 100.0).rounded()), 0), 100)
        let cy = min(max(Int((controller.viewport.centerY / Double(max(1, meta.baseHeight)) * 100.0).rounded()), 0), 100)
        return "\(mag), \(cx)%, \(cy)%"
    }

    private func scheduleAccessibilityValueChanged() {
        accessibilityNotifyTask?.cancel()
        accessibilityNotifyTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(260))
            guard let self, !Task.isCancelled, self.window != nil,
                  let nextValue = self.currentAccessibilityValueString(),
                  nextValue != self.lastAnnouncedAccessibilityValue else {
                return
            }
            self.lastAnnouncedAccessibilityValue = nextValue
            NSAccessibility.post(element: self, notification: .valueChanged)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard controller.metadata != nil,
              window?.firstResponder === self else {
            return super.performKeyEquivalent(with: event)
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasCommand = flags.contains(.command)
        let hasDisallowed = !flags.intersection([.option, .control]).isEmpty
        if hasCommand && !hasDisallowed && event.charactersIgnoringModifiers == "+" {
            controller.zoomIn()
            needsDisplay = true
            scheduleAccessibilityValueChanged()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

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

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = pointerTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        pointerTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        updateHoverCursor(for: event)
    }

    override func mouseExited(with event: NSEvent) {
        if dragInteraction == nil {
            NSCursor.arrow.set()
        }
    }

    private func updateHoverCursor(for event: NSEvent) {
        guard dragInteraction == nil else { return }
        guard window?.contentView?.hitTest(event.locationInWindow) === self else {
            return
        }
        guard controller.metadata != nil,
              controller.capture.isOverlayActive,
              controller.capture.mode != .viewport else {
            NSCursor.arrow.set()
            return
        }

        let pt = convert(event.locationInWindow, from: nil)
        let topLeftPt = CGPoint(x: pt.x, y: bounds.height - pt.y)

        if let boxRect = controller.capture.activeSelectionViewRect {
            let resizable = (controller.capture.mode == .freeRegion)
            if let handle = SlideCaptureGeometry.hitTestHandle(pointInView: topLeftPt, boxInView: boxRect, resizable: resizable) {
                switch handle {
                case .inside:
                    NSCursor.openHand.set()
                case .left, .right:
                    NSCursor.resizeLeftRight.set()
                case .top, .bottom:
                    NSCursor.resizeUpDown.set()
                case .topLeft, .topRight, .bottomLeft, .bottomRight:
                    NSCursor.crosshair.set()
                }
            } else if controller.capture.mode == .freeRegion && event.modifierFlags.contains(.option) {
                NSCursor.crosshair.set()
            } else {
                NSCursor.arrow.set()
            }
        } else if controller.capture.mode == .freeRegion {
            NSCursor.crosshair.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func keyDown(with event: NSEvent) {
        let disallowedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
        guard event.modifierFlags.intersection(disallowedModifiers).isEmpty else {
            super.keyDown(with: event)
            return
        }

        if controller.metadata != nil && controller.capture.isOverlayActive {
            switch event.keyCode {
            case 53: // Escape
                controller.capture.closeOverlay()
                NSCursor.arrow.set()
                return
            case 36, 76: // Return / Enter
                if controller.capture.canCaptureCurrentSelection {
                    controller.capture.captureNow()
                    return
                }
            case 51, 117: // Delete / Forward Delete — clear freehand region for redraw
                if controller.capture.mode == .freeRegion, controller.capture.freeRegionRectL0 != nil {
                    controller.capture.clearFreeRegion()
                    NSCursor.crosshair.set()
                    return
                }
            case 123, 124, 125, 126: // Left, Right, Down, Up arrows
                if controller.capture.hasActiveBoxOnCanvas {
                    let baseStep = event.modifierFlags.contains(.shift) ? 10.0 : 1.0
                    let stepPoints = (controller.capture.mode == .fixedSize && controller.capture.effectiveFixedUnit == .pixels)
                        ? (baseStep / max(1.0, controller.backingScaleFactor))
                        : baseStep
                    switch event.keyCode {
                    case 123: controller.capture.moveActiveBoxByViewDelta(dxPoints: -stepPoints, dyPoints: 0)
                    case 124: controller.capture.moveActiveBoxByViewDelta(dxPoints: stepPoints, dyPoints: 0)
                    case 125: controller.capture.moveActiveBoxByViewDelta(dxPoints: 0, dyPoints: stepPoints)
                    case 126: controller.capture.moveActiveBoxByViewDelta(dxPoints: 0, dyPoints: -stepPoints)
                    default: break
                    }
                    return
                }
            default:
                break
            }
        }

        if controller.metadata != nil && !controller.capture.hasActiveBoxOnCanvas {
            let step: CGFloat = event.modifierFlags.contains(.shift) ? 160.0 : 48.0
            switch event.keyCode {
            case 123: // Left arrow: pan view left (content moves right)
                controller.pan(deltaViewPoints: CGSize(width: step, height: 0))
                needsDisplay = true
                scheduleAccessibilityValueChanged()
                return
            case 124: // Right arrow: pan view right (content moves left)
                controller.pan(deltaViewPoints: CGSize(width: -step, height: 0))
                needsDisplay = true
                scheduleAccessibilityValueChanged()
                return
            case 125: // Down arrow: pan view down (content moves up)
                controller.pan(deltaViewPoints: CGSize(width: 0, height: -step))
                needsDisplay = true
                scheduleAccessibilityValueChanged()
                return
            case 126: // Up arrow: pan view up (content moves down)
                controller.pan(deltaViewPoints: CGSize(width: 0, height: step))
                needsDisplay = true
                scheduleAccessibilityValueChanged()
                return
            default:
                break
            }
        }

        if controller.metadata != nil,
           let chars = event.charactersIgnoringModifiers?.lowercased() {
            switch chars {
            case "m":
                controller.toggleMinimap()
                return
            case "h":
                controller.showHUD.toggle()
                return
            case "c":
                controller.capture.toggleOverlay()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        let topLeftPt = CGPoint(x: pt.x, y: bounds.height - pt.y)

        if controller.metadata != nil,
           controller.capture.isOverlayActive,
           controller.capture.mode != .viewport {
            let visL0 = controller.viewport.visibleLevel0Rect(viewSize: bounds.size)

            if let boxRect = controller.capture.activeSelectionViewRect {
                let resizable = (controller.capture.mode == .freeRegion)
                if let handle = SlideCaptureGeometry.hitTestHandle(pointInView: topLeftPt, boxInView: boxRect, resizable: resizable) {
                    controller.cancelAutoFit()
                    if handle == .inside {
                        dragInteraction = .moveCaptureBox(lastTopLeftPoint: topLeftPt)
                        controller.capture.isDraggingSelection = true
                        NSCursor.closedHand.set()
                        return
                    } else if resizable, let initialL0 = controller.capture.freeRegionRectL0 {
                        dragInteraction = .resizeFreeRegion(handle: handle, initialLevel0Rect: initialL0)
                        controller.capture.isDraggingSelection = true
                        return
                    }
                } else if controller.capture.mode == .freeRegion && event.modifierFlags.contains(.option) {
                    controller.cancelAutoFit()
                    let startL0 = SlideCaptureGeometry.viewPointToLevel0(
                        topLeftPt,
                        visibleLevel0Rect: visL0,
                        viewportScale: controller.viewport.scale
                    )
                    controller.capture.freeRegionRectL0 = CGRect(origin: startL0, size: .zero)
                    controller.capture.isDraggingSelection = true
                    dragInteraction = .drawFreeRegion(startLevel0: startL0)
                    NSCursor.crosshair.set()
                    return
                }
            } else if controller.capture.mode == .freeRegion {
                controller.cancelAutoFit()
                let startL0 = SlideCaptureGeometry.viewPointToLevel0(
                    topLeftPt,
                    visibleLevel0Rect: visL0,
                    viewportScale: controller.viewport.scale
                )
                controller.capture.freeRegionRectL0 = CGRect(origin: startL0, size: .zero)
                controller.capture.isDraggingSelection = true
                dragInteraction = .drawFreeRegion(startLevel0: startL0)
                NSCursor.crosshair.set()
                return
            }
        }

        if event.clickCount == 2 {
            let factor = event.modifierFlags.contains(.shift) ? 0.5 : 2.0
            controller.zoom(by: factor, anchorInView: topLeftPt)
            needsDisplay = true
            scheduleAccessibilityValueChanged()
            return
        }
        dragInteraction = .panSlide(lastViewPoint: pt)
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let interaction = dragInteraction else { return }
        let cur = convert(event.locationInWindow, from: nil)
        let topLeftPt = CGPoint(x: cur.x, y: bounds.height - cur.y)

        switch interaction {
        case .panSlide(let prev):
            let dx = cur.x - prev.x
            let dy = -(cur.y - prev.y) // NSView y grows upward; slide y grows downward
            dragInteraction = .panSlide(lastViewPoint: cur)
            controller.pan(deltaViewPoints: CGSize(width: dx, height: dy))
            needsDisplay = true

        case .drawFreeRegion(let startL0):
            let visL0 = controller.viewport.visibleLevel0Rect(viewSize: bounds.size)
            let curL0 = SlideCaptureGeometry.viewPointToLevel0(
                topLeftPt,
                visibleLevel0Rect: visL0,
                viewportScale: controller.viewport.scale
            )
            var dx = curL0.x - startL0.x
            var dy = curL0.y - startL0.y
            if event.modifierFlags.contains(.shift) {
                let side = max(abs(dx), abs(dy))
                dx = dx >= 0 ? side : -side
                dy = dy >= 0 ? side : -side
            }
            controller.capture.freeRegionRectL0 = CGRect(
                x: min(startL0.x, startL0.x + dx),
                y: min(startL0.y, startL0.y + dy),
                width: abs(dx),
                height: abs(dy)
            )

        case .moveCaptureBox(let prevTopLeft):
            let dx = Double(topLeftPt.x - prevTopLeft.x)
            let dy = Double(topLeftPt.y - prevTopLeft.y)
            dragInteraction = .moveCaptureBox(lastTopLeftPoint: topLeftPt)
            controller.capture.moveActiveBoxByViewDelta(dxPoints: dx, dyPoints: dy)

        case .resizeFreeRegion(let handle, let initialL0):
            let visL0 = controller.viewport.visibleLevel0Rect(viewSize: bounds.size)
            let curL0 = SlideCaptureGeometry.viewPointToLevel0(
                topLeftPt,
                visibleLevel0Rect: visL0,
                viewportScale: controller.viewport.scale
            )
            let minEdgeL0 = 12.0 / max(controller.viewport.scale, 1e-6)
            let lockAspect = event.modifierFlags.contains(.shift)
            controller.capture.freeRegionRectL0 = SlideCaptureGeometry.resizedRect(
                initialRect: initialL0,
                handle: handle,
                currentPoint: curL0,
                lockAspect: lockAspect,
                minEdge: minEdgeL0
            )
        }
    }

    override func mouseUp(with event: NSEvent) {
        let wasPanning = if case .panSlide = dragInteraction { true } else { false }
        if case .drawFreeRegion = dragInteraction {
            let viewTooSmall: Bool
            if let viewRect = controller.capture.activeSelectionViewRect {
                viewTooSmall = (viewRect.width < 6 || viewRect.height < 6)
            } else {
                viewTooSmall = true
            }
            if viewTooSmall || !SlideCaptureGeometry.isValidFreeRegion(controller.capture.freeRegionRectL0) {
                controller.capture.clearFreeRegion()
            }
        }
        dragInteraction = nil
        controller.capture.isDraggingSelection = false
        updateHoverCursor(for: event)
        if wasPanning {
            scheduleAccessibilityValueChanged()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        guard controller.metadata != nil else { return }
        guard let factor = SlideMagnification.scrollWheelZoomFactor(
            deltaY: Double(event.scrollingDeltaY),
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            isMomentum: !event.momentumPhase.isEmpty
        ) else {
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        let topLeftPt = CGPoint(x: pt.x, y: bounds.height - pt.y)
        controller.zoom(by: factor, anchorInView: topLeftPt)
        needsDisplay = true
        scheduleAccessibilityValueChanged()
    }

    override func magnify(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let topLeftPt = CGPoint(x: pt.x, y: bounds.height - pt.y)
        let factor = max(0.2, 1.0 + Double(event.magnification))
        controller.zoom(by: factor, anchorInView: topLeftPt)
        needsDisplay = true
        scheduleAccessibilityValueChanged()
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
        let visL0 = controller.viewport.visibleLevel0Rect(viewSize: bounds.size)
        let generation = controller.slideGeneration

        // Build active channel list & visible plane groups once per frame (O(N), preserving metadata channel order).
        let activeChannels: [(SlideChannel, ChannelDisplaySetting)]
        let neededGroups: Set<Int>
        if meta.colorMode == .brightfieldRGB {
            activeChannels = []
            neededGroups = [0]
        } else {
            let settingsByID = Dictionary(
                controller.channelSettings.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            activeChannels = meta.channels.compactMap { ch in
                guard let s = settingsByID[ch.id], s.isVisible else { return nil }
                return (ch, s)
            }
            neededGroups = Set(activeChannels.map(\.0.planeGroup))
        }

        // Select sharpest pyramid level whose visible working set (including all packs of every needed plane group)
        // fits comfortably in GPU memory, preventing eviction-reload thrashing on 5K/6K displays.
        var level = reader.bestLevel(forDownsample: targetDownsample)
        let gpuFrameBudget = Int(Double(maxGPUTextureBytes) * 0.85)

        var lx0 = visL0.minX / level.downsample
        var ly0 = visL0.minY / level.downsample
        var lx1 = visL0.maxX / level.downsample
        var ly1 = visL0.maxY / level.downsample
        var minCol = max(0, Int(floor(lx0 / Double(level.tileWidth))))
        var maxCol = min(level.tilesX - 1, Int(floor((lx1 - 1e-6) / Double(level.tileWidth))))
        var minRow = max(0, Int(floor(ly0 / Double(level.tileHeight))))
        var maxRow = min(level.tilesY - 1, Int(floor((ly1 - 1e-6) / Double(level.tileHeight))))

        while minCol <= maxCol && minRow <= maxRow && (level.index + 1) < meta.levels.count {
            let tileCount = (maxCol - minCol + 1) * (maxRow - minRow + 1)
            let estBytes = SlideGPUTileBudget.estimatedViewportBytes(
                level: level,
                tileCount: tileCount,
                neededGroups: neededGroups,
                metadata: meta
            )
            if estBytes <= gpuFrameBudget { break }
            level = meta.levels[level.index + 1]
            lx0 = visL0.minX / level.downsample
            ly0 = visL0.minY / level.downsample
            lx1 = visL0.maxX / level.downsample
            ly1 = visL0.maxY / level.downsample
            minCol = max(0, Int(floor(lx0 / Double(level.tileWidth))))
            maxCol = min(level.tilesX - 1, Int(floor((lx1 - 1e-6) / Double(level.tileWidth))))
            minRow = max(0, Int(floor(ly0 / Double(level.tileHeight))))
            maxRow = min(level.tilesY - 1, Int(floor((ly1 - 1e-6) / Double(level.tileHeight))))
        }
        guard minCol <= maxCol, minRow <= maxRow else {
            publishGPUViewportBudgetConstrained(false, generation: generation)
            return
        }

        let levelPixelsToViewport = level.downsample * pixelsPerLevel0
        // At exact 1:1 physical pixel parity, snap the shared slide origin to integer pixels across
        // all tiles so single-pixel structures never suffer half-texel linear softening without jumping during micro-zoom.
        let isExact1To1 = abs(levelPixelsToViewport - 1.0) < 1e-5
        let renderScale = isExact1To1 ? 1.0 : levelPixelsToViewport
        let renderLX0 = isExact1To1 ? lx0.rounded() : lx0
        let renderLY0 = isExact1To1 ? ly0.rounded() : ly0
        let viewportSizeVec = SIMD2<Float>(Float(viewW), Float(viewH))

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

        // For single-level giant brightfield slides (no coarser pyramid levels), keep a bounded GPU overview
        // fallback texture (never used in fluorescence additive blending, which would double-add brightness).
        let brightfieldOverviewTex: MTLTexture?
        if meta.colorMode == .brightfieldRGB && fallbackOverviewLevel == nil {
            brightfieldOverviewTex = ensureBrightfieldOverviewTexture()
        } else {
            brightfieldOverviewTex = nil
        }

        // Admit spatial cells atomically across all needed plane groups within GPU memory budget.
        let admissionBudget = max(0, gpuFrameBudget - overviewFallbackByteCost)
        let admissionPlan = SlideGPUTileBudget.planAdmission(
            primaryLevel: level,
            primaryColRange: minCol...maxCol,
            primaryRowRange: minRow...maxRow,
            fallbackLevel: fallbackOverviewLevel,
            neededGroups: neededGroups,
            metadata: meta,
            frameBudgetBytes: admissionBudget
        )
        protectedTileKeys = admissionPlan.admittedKeys

        let isFluorescenceBudgetConstrained = (meta.colorMode == .fluorescenceMultiChannel) && admissionPlan.isPrimaryViewportConstrained
        publishGPUViewportBudgetConstrained(isFluorescenceBudgetConstrained, generation: generation)

        // Cancel any in-flight tasks outside the admitted budget set immediately.
        if !activeTasks.isEmpty {
            let staleKeys = activeTasks.keys.filter { !protectedTileKeys.contains($0) }
            for staleKey in staleKeys {
                activeTasks.removeValue(forKey: staleKey)?.task.cancel()
                inFlightKeys.remove(staleKey)
            }
        }

        // Prefetch admitted fallback overview level tiles once so panning fallback is crisp and instant.
        if let fallback = fallbackOverviewLevel {
            for g in neededGroups {
                for r in 0..<fallback.tilesY {
                    for c in 0..<fallback.tilesX {
                        let k = TileKey(level: fallback.index, col: c, row: r, planeGroup: g)
                        guard protectedTileKeys.contains(k) else { continue }
                        if gpuTextures[GPUTextureKey(tile: k, packIndex: 0)] == nil && !inFlightKeys.contains(k) && !emptyKeys.contains(k) {
                            let fbValidW = min(fallback.tileWidth, max(1, fallback.width - c * fallback.tileWidth))
                            let fbValidH = min(fallback.tileHeight, max(1, fallback.height - r * fallback.tileHeight))
                            scheduleTileLoad(reader: reader, key: k, validW: fbValidW, validH: fbValidH, generation: generation)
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

                    let drawTex: MTLTexture
                    let uvRect: SIMD4<Float>
                    let texelScale: Float
                    if let hit = resolved {
                        drawTex = hit.0
                        uvRect = hit.1
                        texelScale = hit.2
                    } else if !emptyKeys.contains(key), let ovTex = brightfieldOverviewTex {
                        // Single-level giant brightfield fallback: only covers unconfirmed/unloaded/out-of-budget cells,
                        // never bleeding through confirmed empty tiles.
                        let u0 = Float(min(max(tx / Double(max(1, level.width)), 0.0), 1.0))
                        let v0 = Float(min(max(ty / Double(max(1, level.height)), 0.0), 1.0))
                        let uw = Float(min(max(validW / Double(max(1, level.width)), 0.0), 1.0 - Double(u0)))
                        let vh = Float(min(max(validH / Double(max(1, level.height)), 0.0), 1.0 - Double(v0)))
                        drawTex = ovTex
                        uvRect = SIMD4<Float>(u0, v0, uw, vh)
                        texelScale = Float((Double(level.width) / Double(max(1, ovTex.width))) * renderScale)
                    } else {
                        continue
                    }

                    let screenRect = tileScreenRect(
                        tx: tx, ty: ty, validW: validW, validH: validH,
                        lx0: renderLX0, ly0: renderLY0, scale: renderScale
                    )
                    var vu = TileVertexUniforms(tileRect: screenRect, uvRect: uvRect, viewportSize: viewportSizeVec)
                    let uvBounds = SIMD4<Float>(uvRect.x, uvRect.y, uvRect.x + uvRect.z, uvRect.y + uvRect.w)
                    var bu = BrightfieldUniforms(uvBounds: uvBounds, texelScale: texelScale)
                    encoder.setVertexBytes(&vu, length: MemoryLayout<TileVertexUniforms>.stride, index: 0)
                    encoder.setFragmentBytes(&bu, length: MemoryLayout<BrightfieldUniforms>.stride, index: 0)
                    encoder.setFragmentTexture(drawTex, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                }
            }
        } else {
            guard !activeChannels.isEmpty, let pipeline = fluorescencePipeline else { return }
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentSamplerState(sampler, index: 0)

            // Draw fluorescence cells atomically across all active channels at a consistent pyramid level so
            // partially arrived channel subsets never cause transient false colors, and out-of-budget single-level
            // edge cells cleanly stay dark rather than double-adding a composite overview.
            for row in minRow...maxRow {
                for col in minCol...maxCol {
                    let tx = Double(col * level.tileWidth)
                    let ty = Double(row * level.tileHeight)
                    let validW = min(Double(level.tileWidth), Double(level.width) - tx)
                    let validH = min(Double(level.tileHeight), Double(level.height) - ty)
                    guard validW > 0, validH > 0 else { continue }

                    let screenRect = tileScreenRect(
                        tx: tx, ty: ty, validW: validW, validH: validH,
                        lx0: renderLX0, ly0: renderLY0, scale: renderScale
                    )

                    let targetDraws = resolveAtomicFluorescenceCellAtTarget(
                        col: col,
                        row: row,
                        targetLevel: level,
                        validW: validW,
                        validH: validH,
                        pixelsPerLevel0: pixelsPerLevel0,
                        activeChannels: activeChannels
                    )

                    let drawsToIssue: [(ChannelDisplaySetting, Int, MTLTexture, SIMD4<Float>, Float)]
                    if let completeTarget = targetDraws {
                        drawsToIssue = completeTarget
                    } else {
                        // Schedule missing admitted target plane groups for this cell.
                        for g in neededGroups {
                            let targetKey = TileKey(level: level.index, col: col, row: row, planeGroup: g)
                            guard protectedTileKeys.contains(targetKey),
                                  !emptyKeys.contains(targetKey),
                                  !inFlightKeys.contains(targetKey),
                                  !isPlaneGroupResidentForActiveChannels(tileKey: targetKey, activeChannels: activeChannels) else {
                                continue
                            }
                            scheduleTileLoad(
                                reader: reader,
                                key: targetKey,
                                validW: max(1, Int(validW.rounded())),
                                validH: max(1, Int(validH.rounded())),
                                generation: generation
                            )
                        }
                        if let completeAncestor = resolveAtomicFluorescenceCellFromAncestor(
                            col: col,
                            row: row,
                            targetLevel: level,
                            validW: validW,
                            validH: validH,
                            pixelsPerLevel0: pixelsPerLevel0,
                            meta: meta,
                            activeChannels: activeChannels
                        ) {
                            drawsToIssue = completeAncestor
                        } else {
                            continue
                        }
                    }

                    for (setting, subComponent, tex, uvRect, texelScale) in drawsToIssue {
                        let baseColor = SIMD4<Float>(setting.color.x, setting.color.y, setting.color.z, 0)
                        let minLevel = setting.minLevel
                        let invRange = 1.0 / max(setting.maxLevel - setting.minLevel, 1e-5)
                        let invGamma = 1.0 / max(setting.gamma, 0.05)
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

    private func publishGPUViewportBudgetConstrained(_ constrained: Bool, generation: UInt64) {
        guard controller.isGPUViewportBudgetConstrained != constrained else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.controller.slideGeneration == generation else { return }
            self.controller.isGPUViewportBudgetConstrained = constrained
        }
    }

    private func isPlaneGroupResidentForActiveChannels(
        tileKey: TileKey,
        activeChannels: [(SlideChannel, ChannelDisplaySetting)]
    ) -> Bool {
        for (ch, _) in activeChannels where ch.planeGroup == tileKey.planeGroup {
            let gKey = GPUTextureKey(tile: tileKey, packIndex: ch.componentIndex / 4)
            if gpuTextures[gKey] == nil {
                return false
            }
        }
        return true
    }

    /// Returns all non-empty channel draws if every active channel at `(col, row)` in `targetLevel` is
    /// either resident in GPU memory or confirmed empty; returns `nil` if any active channel is still missing.
    private func resolveAtomicFluorescenceCellAtTarget(
        col: Int,
        row: Int,
        targetLevel: PyramidLevel,
        validW: Double,
        validH: Double,
        pixelsPerLevel0: Double,
        activeChannels: [(SlideChannel, ChannelDisplaySetting)]
    ) -> [(ChannelDisplaySetting, Int, MTLTexture, SIMD4<Float>, Float)]? {
        var resolved: [(ChannelDisplaySetting, Int, MTLTexture, SIMD4<Float>, Float)] = []
        resolved.reserveCapacity(activeChannels.count)
        let texelScale = Float(targetLevel.downsample * pixelsPerLevel0)

        for (ch, setting) in activeChannels {
            let key = TileKey(level: targetLevel.index, col: col, row: row, planeGroup: ch.planeGroup)
            if emptyKeys.contains(key) {
                continue
            }
            let packIndex = ch.componentIndex / 4
            let gpuKey = GPUTextureKey(tile: key, packIndex: packIndex)
            guard var entry = gpuTextures[gpuKey] else {
                return nil
            }
            textureTick &+= 1
            entry.stamp = textureTick
            gpuTextures[gpuKey] = entry
            let uSpan = Float(min(1.0, validW / Double(max(1, entry.texture.width))))
            let vSpan = Float(min(1.0, validH / Double(max(1, entry.texture.height))))
            resolved.append((setting, ch.componentIndex % 4, entry.texture, SIMD4<Float>(0, 0, uSpan, vSpan), texelScale))
        }
        return resolved
    }

    /// Finds the closest coarser pyramid level where every active channel covering `(col, row)` is
    /// either resident in GPU memory or confirmed empty, returning consistent same-level draws.
    private func resolveAtomicFluorescenceCellFromAncestor(
        col: Int,
        row: Int,
        targetLevel: PyramidLevel,
        validW: Double,
        validH: Double,
        pixelsPerLevel0: Double,
        meta: SlideMetadata,
        activeChannels: [(SlideChannel, ChannelDisplaySetting)]
    ) -> [(ChannelDisplaySetting, Int, MTLTexture, SIMD4<Float>, Float)]? {
        guard (targetLevel.index + 1) < meta.levels.count else { return nil }
        let tileL0X0 = Double(col * targetLevel.tileWidth) * targetLevel.downsample
        let tileL0Y0 = Double(row * targetLevel.tileHeight) * targetLevel.downsample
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
            let texelScale = Float(ancLevel.downsample * pixelsPerLevel0)

            var complete = true
            var draws: [(ChannelDisplaySetting, Int, MTLTexture, SIMD4<Float>, Float)] = []
            draws.reserveCapacity(activeChannels.count)

            for (ch, setting) in activeChannels {
                let ancKey = TileKey(level: ancIdx, col: ancCol, row: ancRow, planeGroup: ch.planeGroup)
                if emptyKeys.contains(ancKey) {
                    continue
                }
                let packIndex = ch.componentIndex / 4
                let ancGPUKey = GPUTextureKey(tile: ancKey, packIndex: packIndex)
                guard var entry = gpuTextures[ancGPUKey] else {
                    complete = false
                    break
                }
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
                draws.append((setting, ch.componentIndex % 4, entry.texture, SIMD4<Float>(clampedU0, clampedV0, clampedUW, clampedVH), texelScale))
            }

            if complete {
                return draws
            }
        }
        return nil
    }

    private func ensureBrightfieldOverviewTexture() -> MTLTexture? {
        guard let overview = controller.overviewImage, let device else { return nil }
        let sourceID = ObjectIdentifier(overview)
        if overviewFallbackSourceID == sourceID, let existing = overviewFallbackTexture {
            return existing
        }

        let w = overview.width
        let h = overview.height
        guard w > 0, h > 0 else { return nil }
        let bytesPerRow = w * 4
        var rgba = Data(count: bytesPerRow * h)
        let colorSpace = SlideCompositor.outputColorSpace
        let drew: Bool = rgba.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.draw(overview, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew else { return nil }

        let mipLevels = max(1, Int(floor(log2(Double(max(w, h))))) + 1)
        let desc = MTLTextureDescriptor()
        desc.textureType = .type2D
        desc.width = w
        desc.height = h
        desc.mipmapLevelCount = mipLevels
        desc.pixelFormat = .rgba8Unorm
        desc.usage = [.shaderRead]
        if device.supportsFamily(.apple1) {
            desc.storageMode = .shared
        }

        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        let region = MTLRegionMake2D(0, 0, w, h)
        rgba.withUnsafeBytes { ptr in
            if let base = ptr.baseAddress {
                tex.replace(region: region, mipmapLevel: 0, withBytes: base, bytesPerRow: bytesPerRow)
            }
        }
        if mipLevels > 1 {
            guard let cmdBuf = commandQueue?.makeCommandBuffer(),
                  let blit = cmdBuf.makeBlitCommandEncoder() else {
                return nil
            }
            blit.generateMipmaps(for: tex)
            blit.endEncoding()
            cmdBuf.commit()
        }

        overviewFallbackTexture = tex
        overviewFallbackSourceID = sourceID
        overviewFallbackByteCost = mipLevels > 1 ? Int(Double(rgba.count) * 1.34) : rgba.count
        return tex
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
        if emptyKeys.contains(targetKey) {
            // Confirmed unscanned/empty tile renders clean slide background (matching snapshot export)
            // rather than retaining coarse ancestor bleed.
            return nil
        }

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

        if protectedTileKeys.contains(targetKey) && !inFlightKeys.contains(targetKey) {
            scheduleTileLoad(
                reader: reader,
                key: targetKey,
                validW: max(1, Int(validW.rounded())),
                validH: max(1, Int(validH.rounded())),
                generation: generation
            )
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

    private nonisolated static func preparePacks(from tile: DecodedTile, validW: Int, validH: Int) -> [PreparedPack] {
        let srcW = tile.width
        let srcH = tile.height
        let dstW = min(srcW, max(1, validW))
        let dstH = min(srcH, max(1, validH))
        guard srcW > 0, srcH > 0, dstW > 0, dstH > 0 else { return [] }
        let needsCrop = (dstW != srcW || dstH != srcH)

        func cropInterleaved(_ src: Data, bytesPerPixel: Int) -> Data {
            if !needsCrop { return src }
            let srcRowBytes = srcW * bytesPerPixel
            let dstRowBytes = dstW * bytesPerPixel
            var out = Data(count: dstRowBytes * dstH)
            src.withUnsafeBytes { sRaw in
                out.withUnsafeMutableBytes { dRaw in
                    guard let s = sRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let d = dRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for y in 0..<dstH {
                        let sOff = y * srcRowBytes
                        guard sOff + dstRowBytes <= src.count else { break }
                        memcpy(d.advanced(by: y * dstRowBytes), s.advanced(by: sOff), dstRowBytes)
                    }
                }
            }
            return out
        }

        switch tile {
        case .rgba8(_, _, let data):
            let cropped = cropInterleaved(data, bytesPerPixel: 4)
            return [PreparedPack(packIndex: 0, width: dstW, height: dstH, format: .rgba8, bytesPerRow: dstW * 4, data: cropped)]
        case .gray8(_, _, let data):
            let cropped = cropInterleaved(data, bytesPerPixel: 1)
            return [PreparedPack(packIndex: 0, width: dstW, height: dstH, format: .r8, bytesPerRow: dstW, data: cropped)]
        case .gray16(_, _, let data):
            let cropped = cropInterleaved(data, bytesPerPixel: 2)
            return [PreparedPack(packIndex: 0, width: dstW, height: dstH, format: .r16, bytesPerRow: dstW * 2, data: cropped)]
        case .planar8(_, _, let planes):
            let packCount = max(1, (planes.count + 3) / 4)
            let dstCount = dstW * dstH
            var results: [PreparedPack] = []
            results.reserveCapacity(packCount)
            for packIdx in 0..<packCount {
                var interleaved = Data(count: dstCount * 4)
                let basePlane = packIdx * 4
                interleaved.withUnsafeMutableBytes { dstRaw in
                    guard let d = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for slot in 0..<4 {
                        let pIdx = basePlane + slot
                        if pIdx < planes.count {
                            let pData = planes[pIdx]
                            pData.withUnsafeBytes { srcRaw in
                                guard let s = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                                if !needsCrop {
                                    let len = min(dstCount, pData.count)
                                    for i in 0..<len { d[i * 4 + slot] = s[i] }
                                } else {
                                    for y in 0..<dstH {
                                        let sRow = y * srcW
                                        let dRow = y * dstW
                                        guard sRow + dstW <= pData.count else { break }
                                        for x in 0..<dstW {
                                            d[(dRow + x) * 4 + slot] = s[sRow + x]
                                        }
                                    }
                                }
                            }
                        } else if slot == 3 {
                            for i in 0..<dstCount { d[i * 4 + 3] = 255 }
                        }
                    }
                }
                results.append(PreparedPack(packIndex: packIdx, width: dstW, height: dstH, format: .rgba8, bytesPerRow: dstW * 4, data: interleaved))
            }
            return results
        case .planar16(_, _, let planes):
            let packCount = max(1, (planes.count + 3) / 4)
            let dstCount = dstW * dstH
            var results: [PreparedPack] = []
            results.reserveCapacity(packCount)
            for packIdx in 0..<packCount {
                var interleaved = Data(count: dstCount * 8)
                let basePlane = packIdx * 4
                interleaved.withUnsafeMutableBytes { dstRaw in
                    guard let d = dstRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                    for slot in 0..<4 {
                        let pIdx = basePlane + slot
                        if pIdx < planes.count {
                            let pData = planes[pIdx]
                            let srcElems = pData.count / 2
                            pData.withUnsafeBytes { srcRaw in
                                guard let s = srcRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                                if !needsCrop {
                                    let len = min(dstCount, srcElems)
                                    for i in 0..<len { d[i * 4 + slot] = s[i] }
                                } else {
                                    for y in 0..<dstH {
                                        let sRow = y * srcW
                                        let dRow = y * dstW
                                        guard sRow + dstW <= srcElems else { break }
                                        for x in 0..<dstW {
                                            d[(dRow + x) * 4 + slot] = s[sRow + x]
                                        }
                                    }
                                }
                            }
                        } else if slot == 3 {
                            for i in 0..<dstCount { d[i * 4 + 3] = UInt16.max }
                        }
                    }
                }
                results.append(PreparedPack(packIndex: packIdx, width: dstW, height: dstH, format: .rgba16, bytesPerRow: dstW * 8, data: interleaved))
            }
            return results
        }
    }

    private nonisolated static func loadAndPrepareTile(
        reader: any SlideReader,
        cache: TileCache,
        key: TileKey,
        validW: Int,
        validH: Int
    ) async -> TileLoadOutcome {
        if Task.isCancelled { return .failed }
        if let cached = await cache.tile(for: key) {
            if Task.isCancelled { return .failed }
            let packs = preparePacks(from: cached, validW: validW, validH: validH)
            return packs.isEmpty ? .empty : .hit(packs)
        }
        do {
            if Task.isCancelled { return .failed }
            let loaded = try await reader.readTile(
                level: key.level,
                col: key.col,
                row: key.row,
                planeGroup: key.planeGroup
            )
            if Task.isCancelled { return .failed }
            if let loaded {
                await cache.insert(loaded, for: key)
                if Task.isCancelled { return .failed }
                let packs = preparePacks(from: loaded, validW: validW, validH: validH)
                return packs.isEmpty ? .empty : .hit(packs)
            } else {
                return .empty
            }
        } catch {
            return .failed
        }
    }

    private func scheduleTileLoad(reader: any SlideReader, key: TileKey, validW: Int, validH: Int, generation: UInt64) {
        guard protectedTileKeys.contains(key) else { return }
        guard activeBackgroundLoadCount < maxConcurrentTileLoads else {
            hadThrottledTiles = true
            return
        }
        inFlightKeys.insert(key)
        activeBackgroundLoadCount += 1
        let cache = controller.tileCache
        let taskID = UUID()

        let task = Task {
            let outcome = await Self.loadAndPrepareTile(
                reader: reader,
                cache: cache,
                key: key,
                validW: validW,
                validH: validH
            )

            await MainActor.run {
                self.activeBackgroundLoadCount = max(0, self.activeBackgroundLoadCount - 1)
                if self.activeTasks[key]?.id == taskID {
                    self.activeTasks.removeValue(forKey: key)
                    self.inFlightKeys.remove(key)
                }
                let shouldWakeThrottled = self.hadThrottledTiles && self.activeBackgroundLoadCount < self.maxConcurrentTileLoads
                guard !Task.isCancelled, generation == self.controller.slideGeneration else {
                    // Even if an old-generation or cancelled tile exits, wake any throttled loads on the active slide.
                    if shouldWakeThrottled {
                        self.hadThrottledTiles = false
                        self.needsDisplay = true
                    }
                    return
                }

                switch outcome {
                case .empty:
                    self.emptyKeys.insert(key)
                    // Always redraw so any temporary coarse ancestor preview covering this empty cell clears.
                    self.hadThrottledTiles = false
                    self.needsDisplay = true
                case .failed:
                    // Do not permanently blacklist transient I/O or cancellation failures.
                    if shouldWakeThrottled {
                        self.hadThrottledTiles = false
                        self.needsDisplay = true
                    }
                case .hit(let packs):
                    // Enforce GPU budget admission on async completion too so evicted/stale tiles cannot thrash the cache.
                    guard self.protectedTileKeys.contains(key) else {
                        if shouldWakeThrottled {
                            self.hadThrottledTiles = false
                            self.needsDisplay = true
                        }
                        return
                    }
                    let uploaded = self.uploadPreparedPacksToGPU(packs)
                    if !uploaded.isEmpty {
                        for item in uploaded {
                            let gKey = GPUTextureKey(tile: key, packIndex: item.packIndex)
                            self.insertGPUTexture(item.texture, cost: item.byteCost, for: gKey)
                        }
                        self.hadThrottledTiles = false
                        self.needsDisplay = true
                    } else if shouldWakeThrottled {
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
            // Apple Silicon supports shared 2D textures; Intel/AMD discrete & integrated Macs use the platform default
            // storage mode (avoiding both Intel .shared rejection and deprecated .managed symbol usage on macOS 27).
            if device.supportsFamily(.apple1) {
                desc.storageMode = .shared
            }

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
        // If blit encoding fails, do not cache un-mipmapped textures that would sample uninitialized mip levels.
        if !texturesForMipmaps.isEmpty {
            guard let cmdBuf = commandQueue?.makeCommandBuffer(),
                  let blit = cmdBuf.makeBlitCommandEncoder() else {
                return []
            }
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

        let effectiveMaxBytes = max(0, maxGPUTextureBytes - overviewFallbackByteCost)
        if gpuTextureBytes > effectiveMaxBytes {
            let target = Int(Double(effectiveMaxBytes) * 0.75)
            // Evict off-screen textures first, strictly preserving currently visible frame tiles.
            let offscreenSorted = gpuTextures
                .filter { !protectedTileKeys.contains($0.key.tile) }
                .sorted { $0.value.stamp < $1.value.stamp }
                .map(\.key)
            for oldKey in offscreenSorted {
                if gpuTextureBytes <= target { break }
                if let removed = gpuTextures.removeValue(forKey: oldKey) {
                    gpuTextureBytes -= removed.byteCost
                }
            }
            // Hard budget fallback for extreme single-level slides where even visible tiles exceed effectiveMaxBytes.
            if gpuTextureBytes > effectiveMaxBytes {
                let oldestRemaining = gpuTextures
                    .filter { $0.key != key }
                    .sorted { $0.value.stamp < $1.value.stamp }
                    .map(\.key)
                for oldKey in oldestRemaining {
                    if gpuTextureBytes <= effectiveMaxBytes { break }
                    if let removed = gpuTextures.removeValue(forKey: oldKey) {
                        gpuTextureBytes -= removed.byteCost
                    }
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
