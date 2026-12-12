import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Observation
import OpenLoupeCore
import UniformTypeIdentifiers

public struct CaptureTargetSpec: Sendable {
    public let level0Rect: CGRect
    public let outputWidth: Int
    public let outputHeight: Int
    public let descriptor: String
    public let physicalMicrons: (width: Double, height: Double)?
    public let displayFitRatio: Double
    public let viewRectForFlash: CGRect?

    public var supersampleFactor: Double {
        1.0 / max(displayFitRatio, 1e-6)
    }
}

public struct CaptureToast: Equatable, Identifiable {
    public let id = UUID()
    public let title: String
    public let subtitle: String
    public let savedFileURL: URL?
    public let previewImage: CGImage?
    public let isError: Bool

    public static func == (lhs: CaptureToast, rhs: CaptureToast) -> Bool {
        lhs.id == rhs.id
    }
}

private struct PersistedCapturePreferences: Codable {
    var mode: SlideCaptureMode = .freeRegion
    var fixedUnit: FixedCaptureUnit = .pixels
    var fixedWidthPx: Int = 1024
    var fixedHeightPx: Int = 1024
    var fixedWidthMicrons: Double = 500.0
    var fixedHeightMicrons: Double = 500.0
    var format: CaptureFileFormat = .png
    var includeScaleBar: Bool = true
    var viewportScaleMultiplier: Double = 2.0
    var regionResolution: RegionResolutionPreset = .screen2x
    var micronsResolution: MicronsResolutionPreset = .native1to1
    var saveFolderBookmarkData: Data?
    var saveFolderName: String?
    var alwaysAskSaveLocation: Bool = false
}

@MainActor
@Observable
final class SharedCapturePreferences {
    static let shared = SharedCapturePreferences()

    @ObservationIgnored private static let preferencesDefaultsKey = "OpenLoupe.CapturePreferences.v1"
    @ObservationIgnored private var isLoading = false

    var mode: SlideCaptureMode = .freeRegion { didSet { persistIfNeeded() } }
    var fixedUnit: FixedCaptureUnit = .pixels { didSet { persistIfNeeded() } }
    var fixedWidthPx: Int = 1024 { didSet { persistIfNeeded() } }
    var fixedHeightPx: Int = 1024 { didSet { persistIfNeeded() } }
    var fixedWidthMicrons: Double = 500.0 { didSet { persistIfNeeded() } }
    var fixedHeightMicrons: Double = 500.0 { didSet { persistIfNeeded() } }
    var format: CaptureFileFormat = .png { didSet { persistIfNeeded() } }
    var includeScaleBar: Bool = true { didSet { persistIfNeeded() } }
    var viewportScaleMultiplier: Double = 2.0 { didSet { persistIfNeeded() } }
    var regionResolution: RegionResolutionPreset = .screen2x { didSet { persistIfNeeded() } }
    var micronsResolution: MicronsResolutionPreset = .native1to1 { didSet { persistIfNeeded() } }
    var alwaysAskSaveLocation: Bool = false { didSet { persistIfNeeded() } }
    var saveFolderName: String? { didSet { persistIfNeeded() } }
    @ObservationIgnored var saveFolderBookmarkData: Data?

    private init() {
        load()
    }

    func updateBookmark(data: Data?, folderName: String?, alwaysAsk: Bool? = nil) {
        isLoading = true
        saveFolderBookmarkData = data
        saveFolderName = folderName
        if let alwaysAsk {
            alwaysAskSaveLocation = alwaysAsk
        }
        isLoading = false
        persist()
    }

    func load() {
        isLoading = true
        defer { isLoading = false }
        guard let data = UserDefaults.standard.data(forKey: Self.preferencesDefaultsKey),
              let prefs = try? JSONDecoder().decode(PersistedCapturePreferences.self, from: data) else {
            return
        }
        mode = prefs.mode
        fixedUnit = prefs.fixedUnit
        fixedWidthPx = SlideCaptureGeometry.clampedPixelDimension(prefs.fixedWidthPx)
        fixedHeightPx = SlideCaptureGeometry.clampedPixelDimension(prefs.fixedHeightPx)
        fixedWidthMicrons = SlideCaptureGeometry.clampedMicronDimension(prefs.fixedWidthMicrons)
        fixedHeightMicrons = SlideCaptureGeometry.clampedMicronDimension(prefs.fixedHeightMicrons)
        format = prefs.format
        includeScaleBar = prefs.includeScaleBar
        viewportScaleMultiplier = prefs.viewportScaleMultiplier
        regionResolution = prefs.regionResolution
        micronsResolution = prefs.micronsResolution
        saveFolderBookmarkData = prefs.saveFolderBookmarkData
        saveFolderName = prefs.saveFolderName
        alwaysAskSaveLocation = prefs.alwaysAskSaveLocation
    }

    private func persistIfNeeded() {
        guard !isLoading else { return }
        persist()
    }

    func persist() {
        let prefs = PersistedCapturePreferences(
            mode: mode,
            fixedUnit: fixedUnit,
            fixedWidthPx: fixedWidthPx,
            fixedHeightPx: fixedHeightPx,
            fixedWidthMicrons: fixedWidthMicrons,
            fixedHeightMicrons: fixedHeightMicrons,
            format: format,
            includeScaleBar: includeScaleBar,
            viewportScaleMultiplier: viewportScaleMultiplier,
            regionResolution: regionResolution,
            micronsResolution: micronsResolution,
            saveFolderBookmarkData: saveFolderBookmarkData,
            saveFolderName: saveFolderName,
            alwaysAskSaveLocation: alwaysAskSaveLocation
        )
        if let encoded = try? JSONEncoder().encode(prefs) {
            UserDefaults.standard.set(encoded, forKey: Self.preferencesDefaultsKey)
        }
    }
}

@MainActor
@Observable
public final class SlideCaptureController {
    @ObservationIgnored private weak var document: SlideDocumentController?
    @ObservationIgnored private let sharedPrefs = SharedCapturePreferences.shared
    @ObservationIgnored private var toastDismissTask: Task<Void, Never>?
    @ObservationIgnored private var isToastHovered: Bool = false
    @ObservationIgnored private var activeCaptureTask: Task<Void, Never>?
    @ObservationIgnored private var activeClipboardFileTask: Task<Void, Never>?

    /// Whether the interactive Capture Control Bar & canvas selection overlay are open.
    public var isOverlayActive = false
    public var mode: SlideCaptureMode {
        get { sharedPrefs.mode }
        set {
            let oldValue = sharedPrefs.mode
            sharedPrefs.mode = newValue
            handleModeChanged(from: oldValue)
        }
    }
    public var fixedUnit: FixedCaptureUnit {
        get { sharedPrefs.fixedUnit }
        set {
            sharedPrefs.fixedUnit = newValue
            handleFixedUnitChanged()
        }
    }
    public var fixedWidthPx: Int {
        get { sharedPrefs.fixedWidthPx }
        set { sharedPrefs.fixedWidthPx = SlideCaptureGeometry.clampedPixelDimension(newValue) }
    }
    public var fixedHeightPx: Int {
        get { sharedPrefs.fixedHeightPx }
        set { sharedPrefs.fixedHeightPx = SlideCaptureGeometry.clampedPixelDimension(newValue) }
    }
    public var fixedWidthMicrons: Double {
        get { sharedPrefs.fixedWidthMicrons }
        set { sharedPrefs.fixedWidthMicrons = SlideCaptureGeometry.clampedMicronDimension(newValue) }
    }
    public var fixedHeightMicrons: Double {
        get { sharedPrefs.fixedHeightMicrons }
        set { sharedPrefs.fixedHeightMicrons = SlideCaptureGeometry.clampedMicronDimension(newValue) }
    }
    public var format: CaptureFileFormat {
        get { sharedPrefs.format }
        set { sharedPrefs.format = newValue }
    }
    public var includeScaleBar: Bool {
        get { sharedPrefs.includeScaleBar }
        set { sharedPrefs.includeScaleBar = newValue }
    }
    public var viewportScaleMultiplier: Double {
        get { sharedPrefs.viewportScaleMultiplier }
        set { sharedPrefs.viewportScaleMultiplier = newValue }
    }
    public var regionResolution: RegionResolutionPreset {
        get { sharedPrefs.regionResolution }
        set { sharedPrefs.regionResolution = newValue }
    }
    public var micronsResolution: MicronsResolutionPreset {
        get { sharedPrefs.micronsResolution }
        set { sharedPrefs.micronsResolution = newValue }
    }
    public var alwaysAskSaveLocation: Bool {
        get { sharedPrefs.alwaysAskSaveLocation }
        set { sharedPrefs.alwaysAskSaveLocation = newValue }
    }

    public var saveFolderName: String? { sharedPrefs.saveFolderName }
    public private(set) var savedCountThisSession: Int = 0
    public private(set) var isCapturing: Bool = false
    public private(set) var shutterFlashTick: UInt64 = 0
    public private(set) var lastFlashViewRect: CGRect?
    public private(set) var toast: CaptureToast?

    /// Level-0 slide rect for `.freeRegion` mode (nil until the user draws a region).
    public var freeRegionRectL0: CGRect?
    /// Offset from canvas center in view points for `.fixedSize` + `.pixels` viewfinder mode.
    public var fixedPixelCenterOffset: CGSize = .zero
    /// Center in Level-0 slide pixels for `.fixedSize` + `.microns` tissue-locked mode.
    public var fixedMicronsCenterL0: CGPoint?
    /// True while the user is actively dragging/resizing a capture box (renders alignment guides).
    public var isDraggingSelection: Bool = false

    public init() {}

    public func attach(to document: SlideDocumentController) {
        self.document = document
    }

    // MARK: - Slide Lifecycle Hooks

    public func handleSlideOpened() {
        // Only clear per-slide selection state here; fixed µm center is initialized once the new slide's
        // viewport has been auto-fitted to its own bounds (see `handleSlideViewportAutoFitted()`).
        freeRegionRectL0 = nil
        fixedMicronsCenterL0 = nil
        isDraggingSelection = false
    }

    public func handleSlideViewportAutoFitted() {
        if mode == .fixedSize && effectiveFixedUnit == .microns && fixedMicronsCenterL0 == nil {
            ensureMicronsCenterInitialized()
        }
    }

    public func handleSlideClosed() {
        activeCaptureTask?.cancel()
        activeCaptureTask = nil
        activeClipboardFileTask?.cancel()
        activeClipboardFileTask = nil
        isCapturing = false
        freeRegionRectL0 = nil
        fixedMicronsCenterL0 = nil
        isDraggingSelection = false
        isOverlayActive = false
        dismissToast()
    }

    // MARK: - Overlay Visibility & Mode Management

    public func toggleOverlay(preferredMode: SlideCaptureMode? = nil) {
        guard document?.metadata != nil else { return }
        if isOverlayActive {
            if let preferredMode, preferredMode != mode {
                mode = preferredMode
            } else {
                isOverlayActive = false
                isDraggingSelection = false
            }
        } else {
            if let preferredMode {
                mode = preferredMode
            }
            if mode == .fixedSize && effectiveFixedUnit == .microns {
                ensureMicronsCenterInitialized()
            }
            isOverlayActive = true
        }
    }

    public func closeOverlay() {
        isOverlayActive = false
        isDraggingSelection = false
    }

    private func handleModeChanged(from oldValue: SlideCaptureMode) {
        if mode == .fixedSize && effectiveFixedUnit == .microns {
            ensureMicronsCenterInitialized()
        }
        if oldValue != mode {
            isDraggingSelection = false
        }
    }

    private func handleFixedUnitChanged() {
        if fixedUnit == .microns {
            ensureMicronsCenterInitialized()
        }
    }

    // MARK: - Calibration & Geometry Calculations

    public var canUseMicrons: Bool {
        guard let mpp = document?.metadata?.micronsPerPixelX else { return false }
        return mpp.isFinite && mpp > 0
    }

    public var effectiveFixedUnit: FixedCaptureUnit {
        (fixedUnit == .microns && canUseMicrons) ? .microns : .pixels
    }

    public var hasActiveBoxOnCanvas: Bool {
        guard isOverlayActive, document?.metadata != nil else { return false }
        switch mode {
        case .viewport:
            return false
        case .freeRegion:
            return freeRegionRectL0 != nil
        case .fixedSize:
            return true
        }
    }

    public var canCaptureCurrentSelection: Bool {
        guard document?.metadata != nil, !isCapturing else { return false }
        if !isOverlayActive || mode == .viewport { return true }
        if mode == .freeRegion { return freeRegionRectL0 != nil }
        return true
    }

    private var effectiveCanvasSize: CGSize {
        guard let size = document?.canvasPointSize, size.width > 10, size.height > 10 else {
            return CGSize(width: 1200, height: 800)
        }
        return size
    }

    public func ensureMicronsCenterInitialized() {
        guard let doc = document, doc.metadata != nil else { return }
        if fixedMicronsCenterL0 == nil {
            fixedMicronsCenterL0 = CGPoint(x: doc.viewport.centerX, y: doc.viewport.centerY)
        }
    }

    public func fixedPixelLayout() -> FixedPixelViewfinderLayout? {
        guard let doc = document, doc.metadata != nil else { return nil }
        let canvas = effectiveCanvasSize
        let visL0 = doc.viewport.visibleLevel0Rect(viewSize: canvas)
        return SlideCaptureGeometry.fixedPixelViewfinderLayout(
            widthPx: fixedWidthPx,
            heightPx: fixedHeightPx,
            centerOffsetPoints: fixedPixelCenterOffset,
            canvasPointSize: canvas,
            backingScaleFactor: doc.backingScaleFactor,
            visibleLevel0Rect: visL0,
            viewportScale: doc.viewport.scale
        )
    }

    public func fixedMicronsLevel0Rect() -> CGRect? {
        guard let doc = document,
              let meta = doc.metadata,
              let mppX = meta.micronsPerPixelX, mppX > 0 else { return nil }
        let center = fixedMicronsCenterL0 ?? CGPoint(x: doc.viewport.centerX, y: doc.viewport.centerY)
        return SlideCaptureGeometry.fixedMicronsLevel0Rect(
            widthMicrons: fixedWidthMicrons,
            heightMicrons: fixedHeightMicrons,
            centerL0: center,
            micronsPerPixelX: mppX,
            micronsPerPixelY: meta.micronsPerPixelY
        )
    }

    /// Active selection rectangle in top-left canvas point coordinates (nil when in `.viewport` mode or before drawing).
    public var activeSelectionViewRect: CGRect? {
        guard isOverlayActive, let doc = document, doc.metadata != nil else { return nil }
        let canvas = effectiveCanvasSize
        let visL0 = doc.viewport.visibleLevel0Rect(viewSize: canvas)

        switch mode {
        case .viewport:
            return nil
        case .freeRegion:
            guard let rectL0 = freeRegionRectL0 else { return nil }
            return SlideCaptureGeometry.level0RectToView(rectL0, visibleLevel0Rect: visL0, viewportScale: doc.viewport.scale)
        case .fixedSize:
            switch effectiveFixedUnit {
            case .pixels:
                return fixedPixelLayout()?.viewRect
            case .microns:
                guard let rectL0 = fixedMicronsLevel0Rect() else { return nil }
                return SlideCaptureGeometry.level0RectToView(rectL0, visibleLevel0Rect: visL0, viewportScale: doc.viewport.scale)
            }
        }
    }

    public var isActiveBoxOffscreen: Bool {
        guard let rect = activeSelectionViewRect else { return false }
        let canvasRect = CGRect(origin: .zero, size: effectiveCanvasSize)
        return !rect.intersects(canvasRect)
    }

    public func resolvedTargetSpec(forceViewport: Bool = false) -> CaptureTargetSpec? {
        guard let doc = document, let meta = doc.metadata else { return nil }
        let canvas = effectiveCanvasSize
        let visL0 = doc.viewport.visibleLevel0Rect(viewSize: canvas)

        let effectiveMode: SlideCaptureMode = (forceViewport || !isOverlayActive) ? .viewport : mode

        switch effectiveMode {
        case .viewport:
            let dims = SlideCaptureGeometry.viewportOutputDimensions(
                canvasPointSize: canvas,
                backingScaleFactor: doc.backingScaleFactor,
                scaleMultiplier: viewportScaleMultiplier
            )
            let mag = doc.currentDisplayMagnification
            let magStr = SlideMagnification.formatEditableDraft(mag)
            let descriptor = magStr.isEmpty ? "View" : "\(magStr)x"
            let phys = physicalMicrons(for: visL0, meta: meta)
            return CaptureTargetSpec(
                level0Rect: visL0,
                outputWidth: dims.width,
                outputHeight: dims.height,
                descriptor: descriptor,
                physicalMicrons: phys,
                displayFitRatio: 1.0,
                viewRectForFlash: nil
            )

        case .freeRegion:
            guard let rectL0 = freeRegionRectL0, rectL0.width > 0.5, rectL0.height > 0.5 else {
                return nil
            }
            let dims = SlideCaptureGeometry.freeRegionOutputDimensions(
                rectInLevel0: rectL0,
                viewportScale: doc.viewport.scale,
                backingScaleFactor: doc.backingScaleFactor,
                preset: regionResolution
            )
            let viewRect = SlideCaptureGeometry.level0RectToView(rectL0, visibleLevel0Rect: visL0, viewportScale: doc.viewport.scale)
            let phys = physicalMicrons(for: rectL0, meta: meta)
            return CaptureTargetSpec(
                level0Rect: rectL0,
                outputWidth: dims.width,
                outputHeight: dims.height,
                descriptor: "ROI",
                physicalMicrons: phys,
                displayFitRatio: 1.0,
                viewRectForFlash: viewRect
            )

        case .fixedSize:
            switch effectiveFixedUnit {
            case .pixels:
                guard let layout = fixedPixelLayout() else { return nil }
                let phys = physicalMicrons(for: layout.level0Rect, meta: meta)
                return CaptureTargetSpec(
                    level0Rect: layout.level0Rect,
                    outputWidth: layout.outputWidth,
                    outputHeight: layout.outputHeight,
                    descriptor: "\(layout.outputWidth)x\(layout.outputHeight)px",
                    physicalMicrons: phys,
                    displayFitRatio: layout.displayFitRatio,
                    viewRectForFlash: layout.viewRect
                )
            case .microns:
                guard let rectL0 = fixedMicronsLevel0Rect(),
                      let mppX = meta.micronsPerPixelX, mppX > 0 else { return nil }
                let dims = SlideCaptureGeometry.micronsOutputDimensions(
                    widthMicrons: fixedWidthMicrons,
                    heightMicrons: fixedHeightMicrons,
                    micronsPerPixelX: mppX,
                    micronsPerPixelY: meta.micronsPerPixelY,
                    preset: micronsResolution
                )
                let viewRect = SlideCaptureGeometry.level0RectToView(rectL0, visibleLevel0Rect: visL0, viewportScale: doc.viewport.scale)
                let wLabel = SlideCaptureGeometry.formatMicrons(fixedWidthMicrons)
                let hLabel = SlideCaptureGeometry.formatMicrons(fixedHeightMicrons)
                return CaptureTargetSpec(
                    level0Rect: rectL0,
                    outputWidth: dims.width,
                    outputHeight: dims.height,
                    descriptor: "\(wLabel)x\(hLabel)um",
                    physicalMicrons: (fixedWidthMicrons, fixedHeightMicrons),
                    displayFitRatio: 1.0,
                    viewRectForFlash: viewRect
                )
            }
        }
    }

    private func physicalMicrons(for rectL0: CGRect, meta: SlideMetadata) -> (width: Double, height: Double)? {
        guard let mppX = meta.micronsPerPixelX, mppX > 0 else { return nil }
        let mppY = meta.micronsPerPixelY ?? mppX
        return (Double(rectL0.width) * mppX, Double(rectL0.height) * mppY)
    }

    // MARK: - Dimension Editing, Presets & Canvas Box Helpers

    /// Applies a single live-typed width or height only if already within valid bounds (prevents jarring clamping mid-typing).
    public func applyLiveTypedDimension(_ rawText: String, isWidth: Bool) {
        let unit = effectiveFixedUnit
        guard let parsed = SlideCaptureGeometry.parseDimensionInput(rawText, unit: unit, clamp: false) else {
            return
        }

        switch unit {
        case .pixels:
            let intVal = SlideCaptureGeometry.clampedPixelDimension(Int(parsed.rounded()))
            if isWidth {
                if fixedWidthPx != intVal { fixedWidthPx = intVal }
            } else {
                if fixedHeightPx != intVal { fixedHeightPx = intVal }
            }
            if let layout = fixedPixelLayout() {
                fixedPixelCenterOffset = layout.clampedCenterOffset
            }
        case .microns:
            if isWidth {
                if abs(fixedWidthMicrons - parsed) > 1e-4 { fixedWidthMicrons = parsed }
            } else {
                if abs(fixedHeightMicrons - parsed) > 1e-4 { fixedHeightMicrons = parsed }
            }
        }
    }

    @discardableResult
    public func applyFixedDimensions(widthText: String, heightText: String) -> Bool {
        let unit = effectiveFixedUnit
        var updated = false
        if let parsedW = SlideCaptureGeometry.parseDimensionInput(widthText, unit: unit, clamp: true) {
            switch unit {
            case .pixels:
                fixedWidthPx = SlideCaptureGeometry.clampedPixelDimension(Int(parsedW.rounded()))
            case .microns:
                fixedWidthMicrons = SlideCaptureGeometry.clampedMicronDimension(parsedW)
            }
            updated = true
        }
        if let parsedH = SlideCaptureGeometry.parseDimensionInput(heightText, unit: unit, clamp: true) {
            switch unit {
            case .pixels:
                fixedHeightPx = SlideCaptureGeometry.clampedPixelDimension(Int(parsedH.rounded()))
            case .microns:
                fixedHeightMicrons = SlideCaptureGeometry.clampedMicronDimension(parsedH)
            }
            updated = true
        }
        if updated && unit == .pixels, let layout = fixedPixelLayout() {
            fixedPixelCenterOffset = layout.clampedCenterOffset
        }
        return updated
    }

    public func applyPixelPreset(width: Int, height: Int) {
        fixedUnit = .pixels
        fixedWidthPx = SlideCaptureGeometry.clampedPixelDimension(width)
        fixedHeightPx = SlideCaptureGeometry.clampedPixelDimension(height)
        if let layout = fixedPixelLayout() {
            fixedPixelCenterOffset = layout.clampedCenterOffset
        }
    }

    public func applyMicronPreset(width: Double, height: Double) {
        guard canUseMicrons else { return }
        fixedUnit = .microns
        fixedWidthMicrons = SlideCaptureGeometry.clampedMicronDimension(width)
        fixedHeightMicrons = SlideCaptureGeometry.clampedMicronDimension(height)
        ensureMicronsCenterInitialized()
    }

    public func swapFixedDimensions() {
        switch effectiveFixedUnit {
        case .pixels:
            let oldW = fixedWidthPx
            fixedWidthPx = fixedHeightPx
            fixedHeightPx = oldW
            if let layout = fixedPixelLayout() {
                fixedPixelCenterOffset = layout.clampedCenterOffset
            }
        case .microns:
            let oldW = fixedWidthMicrons
            fixedWidthMicrons = fixedHeightMicrons
            fixedHeightMicrons = oldW
        }
    }

    public func clearFreeRegion() {
        freeRegionRectL0 = nil
        isDraggingSelection = false
    }

    /// Locks the currently drawn freehand region's dimensions into `.fixedSize` mode in-place for consistent capture.
    /// When locking an oversized selection in `.pixels` mode, synchronizes the viewport zoom around the selection
    /// center so the fitted viewfinder frame still encloses the exact original tissue area (WYSIWYG).
    public func lockFreeRegionAsFixedSize() {
        guard let doc = document, let meta = doc.metadata, let rectL0 = freeRegionRectL0 else { return }
        let canvas = effectiveCanvasSize
        let visL0 = doc.viewport.visibleLevel0Rect(viewSize: canvas)
        let viewRect = SlideCaptureGeometry.level0RectToView(rectL0, visibleLevel0Rect: visL0, viewportScale: doc.viewport.scale)

        if fixedUnit == .microns, let mppX = meta.micronsPerPixelX, mppX > 0 {
            let mppY = meta.micronsPerPixelY ?? mppX
            let wUm = (Double(rectL0.width) * mppX * 10.0).rounded() / 10.0
            let hUm = (Double(rectL0.height) * mppY * 10.0).rounded() / 10.0
            fixedWidthMicrons = SlideCaptureGeometry.clampedMicronDimension(wUm)
            fixedHeightMicrons = SlideCaptureGeometry.clampedMicronDimension(hUm)
            fixedMicronsCenterL0 = CGPoint(x: rectL0.midX, y: rectL0.midY)
            mode = .fixedSize
            return
        }

        let backing = max(1.0, doc.backingScaleFactor)
        let rawWPx = min(Double(SlideCaptureGeometry.maxExportEdge), max(Double(SlideCaptureGeometry.minPixelDimension), (Double(viewRect.width) * backing).rounded()))
        let rawHPx = min(Double(SlideCaptureGeometry.maxExportEdge), max(Double(SlideCaptureGeometry.minPixelDimension), (Double(viewRect.height) * backing).rounded()))
        let wPx = SlideCaptureGeometry.clampedPixelDimension(Int(rawWPx))
        let hPx = SlideCaptureGeometry.clampedPixelDimension(Int(rawHPx))
        let proposedOffset = CGSize(
            width: viewRect.midX - canvas.width * 0.5,
            height: viewRect.midY - canvas.height * 0.5
        )
        let previewLayout = SlideCaptureGeometry.fixedPixelViewfinderLayout(
            widthPx: wPx,
            heightPx: hPx,
            centerOffsetPoints: proposedOffset,
            canvasPointSize: canvas,
            backingScaleFactor: backing,
            visibleLevel0Rect: visL0,
            viewportScale: doc.viewport.scale
        )

        let widthDrift = abs(previewLayout.level0Rect.width - rectL0.width) / max(Double(rectL0.width), 1e-6)
        let heightDrift = abs(previewLayout.level0Rect.height - rectL0.height) / max(Double(rectL0.height), 1e-6)
        let centerDriftPt = hypot(
            (previewLayout.level0Rect.midX - rectL0.midX) * doc.viewport.scale,
            (previewLayout.level0Rect.midY - rectL0.midY) * doc.viewport.scale
        )

        if previewLayout.displayFitRatio < 0.995 || widthDrift > 0.015 || heightDrift > 0.015 || centerDriftPt > 1.5 {
            let desiredScale = Double(previewLayout.viewRect.width) / max(Double(rectL0.width), 1e-6)
            let savedViewport = doc.viewport
            let aligned = doc.centerAndSetScale(desiredScale, centerL0: CGPoint(x: rectL0.midX, y: rectL0.midY))
            guard aligned else {
                doc.viewport = savedViewport
                doc.requestRender()
                showToast(
                    title: OpenLoupeLocalization.string("Selection Exceeds Zoom Limit"),
                    subtitle: OpenLoupeLocalization.string("Could not fit the entire selection inside the fixed pixel viewfinder; kept your freehand region."),
                    savedFileURL: nil,
                    previewImage: nil,
                    isError: true
                )
                return
            }
            fixedUnit = .pixels
            fixedWidthPx = wPx
            fixedHeightPx = hPx
            fixedPixelCenterOffset = .zero
            mode = .fixedSize
        } else {
            fixedUnit = .pixels
            fixedWidthPx = wPx
            fixedHeightPx = hPx
            fixedPixelCenterOffset = previewLayout.clampedCenterOffset
            mode = .fixedSize
        }
    }

    public func recenterActiveBox() {
        guard let doc = document, doc.metadata != nil else { return }
        switch mode {
        case .viewport:
            break
        case .freeRegion:
            if let rect = freeRegionRectL0 {
                freeRegionRectL0 = CGRect(
                    x: doc.viewport.centerX - rect.width * 0.5,
                    y: doc.viewport.centerY - rect.height * 0.5,
                    width: rect.width,
                    height: rect.height
                )
            }
        case .fixedSize:
            switch effectiveFixedUnit {
            case .pixels:
                fixedPixelCenterOffset = .zero
            case .microns:
                fixedMicronsCenterL0 = CGPoint(x: doc.viewport.centerX, y: doc.viewport.centerY)
            }
        }
    }

    public func moveActiveBoxByViewDelta(dxPoints: Double, dyPoints: Double) {
        guard let doc = document, doc.metadata != nil else { return }
        let safeScale = max(doc.viewport.scale, 1e-6)
        switch mode {
        case .viewport:
            break
        case .freeRegion:
            if let rect = freeRegionRectL0 {
                freeRegionRectL0 = rect.offsetBy(dx: dxPoints / safeScale, dy: dyPoints / safeScale)
            }
        case .fixedSize:
            switch effectiveFixedUnit {
            case .pixels:
                let baseOffset = fixedPixelLayout()?.clampedCenterOffset ?? fixedPixelCenterOffset
                let proposed = CGSize(
                    width: Double(baseOffset.width) + dxPoints,
                    height: Double(baseOffset.height) + dyPoints
                )
                fixedPixelCenterOffset = proposed
                if let layout = fixedPixelLayout() {
                    fixedPixelCenterOffset = layout.clampedCenterOffset
                }
            case .microns:
                let cur = fixedMicronsCenterL0 ?? CGPoint(x: doc.viewport.centerX, y: doc.viewport.centerY)
                fixedMicronsCenterL0 = CGPoint(
                    x: Double(cur.x) + dxPoints / safeScale,
                    y: Double(cur.y) + dyPoints / safeScale
                )
            }
        }
    }

    // MARK: - Save Folder Bookmark Management (macOS App Sandbox Safe)

    @discardableResult
    static func chooseDefaultSaveFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.title = OpenLoupeLocalization.string("Choose Screenshot Folder")
        panel.message = OpenLoupeLocalization.string("Select a folder where OpenLoupe will automatically save consecutive screenshots with sequential filenames.")
        panel.prompt = OpenLoupeLocalization.string("Use Folder")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false

        if let bm = SharedCapturePreferences.shared.saveFolderBookmarkData {
            var stale = false
            if let existing = try? URL(
                resolvingBookmarkData: bm,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                panel.directoryURL = existing
            }
        }

        guard panel.runModal() == .OK, let folderURL = panel.url else {
            return nil
        }

        guard FileManager.default.isWritableFile(atPath: folderURL.path),
              let bookmark = try? folderURL.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
              ) else {
            return nil
        }
        SharedCapturePreferences.shared.updateBookmark(
            data: bookmark,
            folderName: folderURL.lastPathComponent,
            alwaysAsk: false
        )
        return folderURL
    }

    @discardableResult
    public func chooseSaveFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.title = OpenLoupeLocalization.string("Choose Screenshot Folder")
        panel.message = OpenLoupeLocalization.string("Select a folder where OpenLoupe will automatically save consecutive screenshots with sequential filenames.")
        panel.prompt = OpenLoupeLocalization.string("Use Folder")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false

        if let existing = resolveSaveFolderURL()?.url {
            panel.directoryURL = existing
        }

        guard panel.runModal() == .OK, let folderURL = panel.url else {
            return nil
        }

        guard FileManager.default.isWritableFile(atPath: folderURL.path) else {
            showToast(
                title: OpenLoupeLocalization.string("Folder is Not Writable"),
                subtitle: folderURL.lastPathComponent,
                savedFileURL: nil,
                previewImage: nil,
                isError: true
            )
            return nil
        }

        do {
            let bookmark = try folderURL.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            sharedPrefs.updateBookmark(data: bookmark, folderName: folderURL.lastPathComponent, alwaysAsk: false)
            savedCountThisSession = 0
            return folderURL
        } catch {
            showToast(
                title: OpenLoupeLocalization.string("Unable to Save Folder Permission"),
                subtitle: error.localizedDescription,
                savedFileURL: nil,
                previewImage: nil,
                isError: true
            )
            return nil
        }
    }

    public func revealSaveFolderInFinder() {
        guard let resolved = resolveSaveFolderURL() else {
            _ = chooseSaveFolder()
            return
        }
        let token = SecurityScopedToken(url: resolved.url)
        defer { token.release() }
        NSWorkspace.shared.open(resolved.url)
    }

    public func revealFileInFinder(_ url: URL) {
        if let resolved = resolveSaveFolderURL() {
            let token = SecurityScopedToken(url: resolved.url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
            token.release()
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func resolveSaveFolderURL() -> (url: URL, isStale: Bool)? {
        guard let bm = sharedPrefs.saveFolderBookmarkData else { return nil }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bm,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }
        if isStale {
            let token = SecurityScopedToken(url: url)
            if let refreshed = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
                sharedPrefs.updateBookmark(data: refreshed, folderName: url.lastPathComponent)
            }
            token.release()
        }
        return (url, isStale)
    }

    // MARK: - Capture Actions (Auto-Save, Save As, Clipboard)

    public func captureNow(forceViewport: Bool = false) {
        guard !isCapturing,
              let doc = document,
              let reader = doc.reader,
              let meta = doc.metadata,
              let spec = resolvedTargetSpec(forceViewport: forceViewport) else {
            return
        }

        if alwaysAskSaveLocation {
            performSaveAs(reader: reader, meta: meta, spec: spec, doc: doc)
            return
        }

        var folderURL: URL?
        if let resolved = resolveSaveFolderURL() {
            let token = SecurityScopedToken(url: resolved.url)
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: resolved.url.path, isDirectory: &isDir)
            let writable = FileManager.default.isWritableFile(atPath: resolved.url.path)
            token.release()
            if exists && isDir.boolValue && writable {
                folderURL = resolved.url
            }
        }

        if folderURL == nil {
            folderURL = chooseSaveFolder()
        }
        guard let targetFolder = folderURL else { return }

        let settings = doc.channelSettings
        let asTIFF = format.isTIFF
        let ext = format.fileExtension
        let drawBar = includeScaleBar && (meta.micronsPerPixelX ?? 0) > 0
        let slideTitle = meta.title
        let gen = doc.slideGeneration

        isCapturing = true
        activeCaptureTask?.cancel()
        activeCaptureTask = Task {
            do {
                let result = try await Self.runOffMainCaptureNow(
                    targetFolder: targetFolder,
                    reader: reader,
                    spec: spec,
                    settings: settings,
                    drawBar: drawBar,
                    slideTitle: slideTitle,
                    ext: ext,
                    asTIFF: asTIFF
                )

                self.isCapturing = false
                self.activeCaptureTask = nil
                guard !Task.isCancelled else { return }
                self.savedCountThisSession += 1
                if gen == self.document?.slideGeneration {
                    self.triggerShutterFlash(viewRect: spec.viewRectForFlash)
                }
                self.showToast(
                    title: OpenLoupeLocalization.format("Saved %@", result.url.lastPathComponent),
                    subtitle: self.formatSpecSummary(spec),
                    savedFileURL: result.url,
                    previewImage: result.thumb,
                    isError: false
                )
            } catch is CancellationError {
                self.isCapturing = false
                self.activeCaptureTask = nil
            } catch {
                self.isCapturing = false
                self.activeCaptureTask = nil
                self.showToast(
                    title: OpenLoupeLocalization.string("Screenshot Failed"),
                    subtitle: error.localizedDescription,
                    savedFileURL: nil,
                    previewImage: nil,
                    isError: true
                )
            }
        }
    }

    public func captureSaveAs(forceViewport: Bool = false) {
        guard !isCapturing,
              let doc = document,
              let reader = doc.reader,
              let meta = doc.metadata,
              let spec = resolvedTargetSpec(forceViewport: forceViewport) else {
            return
        }
        performSaveAs(reader: reader, meta: meta, spec: spec, doc: doc)
    }

    private func performSaveAs(
        reader: any SlideReader,
        meta: SlideMetadata,
        spec: CaptureTargetSpec,
        doc: SlideDocumentController
    ) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [format.isTIFF ? .tiff : .png]
        let safeStem = SlideCaptureGeometry.sanitizeFilenameStem(meta.title)
        panel.nameFieldStringValue = "\(safeStem)_\(spec.descriptor).\(format.fileExtension)"
        if let resolved = resolveSaveFolderURL() {
            panel.directoryURL = resolved.url
        }
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        let settings = doc.channelSettings
        let asTIFF = format.isTIFF
        let drawBar = includeScaleBar && (meta.micronsPerPixelX ?? 0) > 0
        let gen = doc.slideGeneration

        isCapturing = true
        activeCaptureTask?.cancel()
        activeCaptureTask = Task {
            do {
                let thumb = try await Self.runOffMainSaveAs(
                    reader: reader,
                    spec: spec,
                    settings: settings,
                    drawBar: drawBar,
                    destURL: destURL,
                    asTIFF: asTIFF
                )

                self.isCapturing = false
                self.activeCaptureTask = nil
                guard !Task.isCancelled else { return }
                if gen == self.document?.slideGeneration {
                    self.triggerShutterFlash(viewRect: spec.viewRectForFlash)
                }
                self.showToast(
                    title: OpenLoupeLocalization.format("Saved %@", destURL.lastPathComponent),
                    subtitle: self.formatSpecSummary(spec),
                    savedFileURL: destURL,
                    previewImage: thumb,
                    isError: false
                )
            } catch is CancellationError {
                self.isCapturing = false
                self.activeCaptureTask = nil
            } catch {
                self.isCapturing = false
                self.activeCaptureTask = nil
                self.showToast(
                    title: OpenLoupeLocalization.string("Screenshot Failed"),
                    subtitle: error.localizedDescription,
                    savedFileURL: nil,
                    previewImage: nil,
                    isError: true
                )
            }
        }
    }

    public func captureToClipboard(forceViewport: Bool = false) {
        guard !isCapturing,
              let doc = document,
              let reader = doc.reader,
              let meta = doc.metadata,
              let spec = resolvedTargetSpec(forceViewport: forceViewport) else {
            return
        }

        let settings = doc.channelSettings
        let drawBar = includeScaleBar && (meta.micronsPerPixelX ?? 0) > 0
        let gen = doc.slideGeneration
        let initialPasteboardChangeCount = NSPasteboard.general.changeCount

        isCapturing = true
        activeCaptureTask?.cancel()
        activeCaptureTask = Task {
            do {
                let payload = try await Self.runOffMainClipboardRender(
                    reader: reader,
                    spec: spec,
                    settings: settings,
                    drawBar: drawBar
                )

                self.isCapturing = false
                self.activeCaptureTask = nil
                guard !Task.isCancelled, gen == self.document?.slideGeneration else { return }

                let pb = NSPasteboard.general
                // Do not clobber newer clipboard contents copied by the user while rendering ran.
                guard pb.changeCount == initialPasteboardChangeCount else { return }
                pb.clearContents()
                let item = NSPasteboardItem()
                item.setData(payload.png, forType: .png)
                item.setData(payload.tiff, forType: .tiff)
                guard pb.writeObjects([item]) else {
                    throw SlideError.ioFailure(OpenLoupeLocalization.string("Failed to write image to clipboard."))
                }

                self.triggerShutterFlash(viewRect: spec.viewRectForFlash)
                self.showToast(
                    title: OpenLoupeLocalization.string("Copied to Clipboard"),
                    subtitle: self.formatSpecSummary(spec),
                    savedFileURL: nil,
                    previewImage: payload.thumb,
                    isError: false
                )
            } catch is CancellationError {
                self.isCapturing = false
                self.activeCaptureTask = nil
            } catch {
                self.isCapturing = false
                self.activeCaptureTask = nil
                self.showToast(
                    title: OpenLoupeLocalization.string("Copy Failed"),
                    subtitle: error.localizedDescription,
                    savedFileURL: nil,
                    previewImage: nil,
                    isError: true
                )
            }
        }
    }

    public func copySavedFileToClipboard(_ fileURL: URL) {
        let folderScopeURL = resolveSaveFolderURL()?.url
        let initialPasteboardChangeCount = NSPasteboard.general.changeCount
        activeClipboardFileTask?.cancel()
        activeClipboardFileTask = Task {
            do {
                let payload = try await Self.runOffMainClipboardFileRead(
                    fileURL: fileURL,
                    folderScopeURL: folderScopeURL
                )

                self.activeClipboardFileTask = nil
                guard !Task.isCancelled else { return }

                let pb = NSPasteboard.general
                guard pb.changeCount == initialPasteboardChangeCount else { return }
                pb.clearContents()
                let item = NSPasteboardItem()
                item.setData(payload.png, forType: .png)
                item.setData(payload.tiff, forType: .tiff)
                guard pb.writeObjects([item]) else {
                    throw SlideError.ioFailure(OpenLoupeLocalization.string("Failed to write image to clipboard."))
                }

                self.showToast(
                    title: OpenLoupeLocalization.string("Copied to Clipboard"),
                    subtitle: "\(payload.width) × \(payload.height) px",
                    savedFileURL: nil,
                    previewImage: payload.thumb,
                    isError: false
                )
            } catch is CancellationError {
                self.activeClipboardFileTask = nil
            } catch {
                self.activeClipboardFileTask = nil
                self.showToast(
                    title: OpenLoupeLocalization.string("Copy Failed"),
                    subtitle: error.localizedDescription,
                    savedFileURL: nil,
                    previewImage: nil,
                    isError: true
                )
            }
        }
    }

    private nonisolated static func runOffMainCaptureNow(
        targetFolder: URL,
        reader: any SlideReader,
        spec: CaptureTargetSpec,
        settings: [ChannelDisplaySetting],
        drawBar: Bool,
        slideTitle: String,
        ext: String,
        asTIFF: Bool
    ) async throws -> (url: URL, thumb: CGImage?) {
        try Task.checkCancellation()
        let token = SecurityScopedToken(url: targetFolder)
        defer { token.release() }

        guard let cg = try await SlideCompositor.renderRegion(
            reader: reader,
            rectInLevel0: spec.level0Rect,
            outputSize: CGSize(width: spec.outputWidth, height: spec.outputHeight),
            channelSettings: settings,
            includeScaleBar: drawBar
        ) else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("Could not render capture region."))
        }

        try Task.checkCancellation()
        let destURL = try SlideCaptureGeometry.reserveUniqueSequentialFileURL(
            in: targetFolder,
            stem: slideTitle,
            descriptor: spec.descriptor,
            fileExtension: ext
        )
        do {
            try SlideCompositor.exportImage(cg, to: destURL, asTIFF: asTIFF)
        } catch {
            try? FileManager.default.removeItem(at: destURL)
            throw error
        }
        return (destURL, makeThumbnail(from: cg, maxDimension: 144))
    }

    private nonisolated static func runOffMainSaveAs(
        reader: any SlideReader,
        spec: CaptureTargetSpec,
        settings: [ChannelDisplaySetting],
        drawBar: Bool,
        destURL: URL,
        asTIFF: Bool
    ) async throws -> CGImage? {
        try Task.checkCancellation()
        guard let cg = try await SlideCompositor.renderRegion(
            reader: reader,
            rectInLevel0: spec.level0Rect,
            outputSize: CGSize(width: spec.outputWidth, height: spec.outputHeight),
            channelSettings: settings,
            includeScaleBar: drawBar
        ) else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("Could not render capture region."))
        }
        try Task.checkCancellation()
        try SlideCompositor.exportImage(cg, to: destURL, asTIFF: asTIFF)
        return makeThumbnail(from: cg, maxDimension: 144)
    }

    private nonisolated static func runOffMainClipboardRender(
        reader: any SlideReader,
        spec: CaptureTargetSpec,
        settings: [ChannelDisplaySetting],
        drawBar: Bool
    ) async throws -> (png: Data, tiff: Data, thumb: CGImage?) {
        try Task.checkCancellation()
        guard let cg = try await SlideCompositor.renderRegion(
            reader: reader,
            rectInLevel0: spec.level0Rect,
            outputSize: CGSize(width: spec.outputWidth, height: spec.outputHeight),
            channelSettings: settings,
            includeScaleBar: drawBar
        ) else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("Could not render capture region."))
        }
        try Task.checkCancellation()
        let pngData = try SlideCompositor.encodeImageData(cg, asTIFF: false)
        let tiffData = try SlideCompositor.encodeImageData(cg, asTIFF: true)
        return (pngData, tiffData, makeThumbnail(from: cg, maxDimension: 144))
    }

    private nonisolated static func runOffMainClipboardFileRead(
        fileURL: URL,
        folderScopeURL: URL?
    ) async throws -> (png: Data, tiff: Data, width: Int, height: Int, thumb: CGImage?) {
        try Task.checkCancellation()
        let folderToken = folderScopeURL.map { SecurityScopedToken(url: $0) }
        let fileToken = SecurityScopedToken(url: fileURL)
        defer {
            fileToken.release()
            folderToken?.release()
        }

        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw SlideError.ioFailure(OpenLoupeLocalization.string("Cannot read saved screenshot."))
        }
        try Task.checkCancellation()
        let pngData = try SlideCompositor.encodeImageData(cg, asTIFF: false)
        let tiffData = try SlideCompositor.encodeImageData(cg, asTIFF: true)
        return (pngData, tiffData, cg.width, cg.height, makeThumbnail(from: cg, maxDimension: 144))
    }

    private nonisolated static func makeThumbnail(from image: CGImage, maxDimension: Int) -> CGImage? {
        let srcW = image.width
        let srcH = image.height
        guard srcW > 0, srcH > 0 else { return nil }
        let maxSide = max(srcW, srcH)
        if maxSide <= maxDimension { return image }
        let ratio = Double(maxDimension) / Double(maxSide)
        let dstW = max(1, Int((Double(srcW) * ratio).rounded()))
        let dstH = max(1, Int((Double(srcH) * ratio).rounded()))
        guard let ctx = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bytesPerRow: dstW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        return ctx.makeImage()
    }

    // MARK: - Feedback Helpers

    private func formatSpecSummary(_ spec: CaptureTargetSpec) -> String {
        var parts = ["\(spec.outputWidth) × \(spec.outputHeight) px"]
        if let phys = spec.physicalMicrons {
            parts.append("\(SlideCaptureGeometry.formatMicrons(phys.width)) × \(SlideCaptureGeometry.formatMicrons(phys.height)) µm")
        }
        return parts.joined(separator: " · ")
    }

    private func triggerShutterFlash(viewRect: CGRect?) {
        lastFlashViewRect = viewRect
        shutterFlashTick &+= 1
    }

    public func showToast(
        title: String,
        subtitle: String,
        savedFileURL: URL?,
        previewImage: CGImage?,
        isError: Bool
    ) {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        isToastHovered = false
        let next = CaptureToast(
            title: title,
            subtitle: subtitle,
            savedFileURL: savedFileURL,
            previewImage: previewImage,
            isError: isError
        )
        toast = next

        let announcement = subtitle.isEmpty ? title : "\(title). \(subtitle)"
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: announcement,
                .priority: (isError ? NSAccessibilityPriorityLevel.high : NSAccessibilityPriorityLevel.medium).rawValue
            ]
        )

        // Error toasts stay visible until explicitly dismissed so users have time to read and act.
        guard !isError else { return }
        scheduleToastAutoDismiss(for: next.id, delaySeconds: 4.5)
    }

    public func setToastHovered(_ hovered: Bool) {
        guard isToastHovered != hovered else { return }
        isToastHovered = hovered
        if hovered {
            toastDismissTask?.cancel()
            toastDismissTask = nil
        } else if let current = toast, !current.isError {
            scheduleToastAutoDismiss(for: current.id, delaySeconds: 2.5)
        }
    }

    private func scheduleToastAutoDismiss(for toastID: UUID, delaySeconds: Double) {
        toastDismissTask?.cancel()
        toastDismissTask = Task {
            try? await Task.sleep(for: .seconds(delaySeconds))
            guard !Task.isCancelled, !self.isToastHovered else { return }
            if self.toast?.id == toastID {
                self.toast = nil
            }
        }
    }

    public func dismissToast() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        isToastHovered = false
        toast = nil
    }
}
