#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreGraphics
import Foundation
import ImageIO
import Observation
import OpenLoupeCore
import UniformTypeIdentifiers

enum CaptureStorage {
    #if os(macOS)
    static let create: URL.BookmarkCreationOptions = .withSecurityScope
    static let resolve: URL.BookmarkResolutionOptions = .withSecurityScope
    static let limit = SlideCaptureGeometry.maxExportEdge
    #else
    static let create: URL.BookmarkCreationOptions = .minimalBookmark
    static let resolve: URL.BookmarkResolutionOptions = .withoutUI
    static let limit = 4096
    #endif

    static func pixels(_ value: Int) -> Int {
        min(limit, SlideCaptureGeometry.clampedPixelDimension(value))
    }
}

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
    public let folderScopeBookmarkData: Data?
    public let previewImage: CGImage?
    public let isError: Bool

    public static func == (lhs: CaptureToast, rhs: CaptureToast) -> Bool {
        lhs.id == rhs.id
    }
}

public enum SaveFolderSelectionResult: Sendable {
    case selected(URL)
    case cancelled
    case notWritable(String)
    case bookmarkFailed(String)
}

private struct PersistedCapturePreferences: Codable {
    var mode: SlideCaptureMode = .viewport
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

    /// Default templates persisted for newly opened windows (not live-bound across already-open windows).
    @ObservationIgnored var defaultMode: SlideCaptureMode = .viewport
    @ObservationIgnored var defaultFixedUnit: FixedCaptureUnit = .pixels
    @ObservationIgnored var defaultFixedWidthPx: Int = 1024
    @ObservationIgnored var defaultFixedHeightPx: Int = 1024
    @ObservationIgnored var defaultFixedWidthMicrons: Double = 500.0
    @ObservationIgnored var defaultFixedHeightMicrons: Double = 500.0
    #if os(iOS)
    @ObservationIgnored var defaultViewportScaleMultiplier: Double = 1.0
    @ObservationIgnored var defaultRegionResolution: RegionResolutionPreset = .screen1x
    #else
    @ObservationIgnored var defaultViewportScaleMultiplier: Double = 2.0
    @ObservationIgnored var defaultRegionResolution: RegionResolutionPreset = .screen2x
    #endif
    @ObservationIgnored var defaultMicronsResolution: MicronsResolutionPreset = .native1to1

    /// App-wide settings edited in Settings (`⌘,`) and live-synced across windows.
    var format: CaptureFileFormat = .png { didSet { persistIfNeeded() } }
    var includeScaleBar: Bool = true { didSet { persistIfNeeded() } }
    var alwaysAskSaveLocation: Bool = false { didSet { persistIfNeeded() } }
    var saveFolderName: String? { didSet { persistIfNeeded() } }
    var saveFolderPath: String?
    /// Incremented only when the user selects a genuinely different save folder (not on stale bookmark refresh).
    var saveFolderVersion: UInt64 = 0
    @ObservationIgnored var saveFolderBookmarkData: Data?

    var saveFolderDisplayPath: String? {
        if let path = saveFolderPath, !path.isEmpty {
            return SlideCaptureGeometry.abbreviateUserHomePath(path)
        }
        return saveFolderName
    }

    private init() {
        load()
    }

    func updateDefaultMode(_ value: SlideCaptureMode) {
        defaultMode = value
        persistIfNeeded()
    }

    func updateDefaultFixedUnit(_ value: FixedCaptureUnit) {
        defaultFixedUnit = value
        persistIfNeeded()
    }

    func updateDefaultPixelDimensions(width: Int, height: Int) {
        defaultFixedWidthPx = CaptureStorage.pixels(width)
        defaultFixedHeightPx = CaptureStorage.pixels(height)
        persistIfNeeded()
    }

    func updateDefaultMicronDimensions(width: Double, height: Double) {
        defaultFixedWidthMicrons = SlideCaptureGeometry.clampedMicronDimension(width)
        defaultFixedHeightMicrons = SlideCaptureGeometry.clampedMicronDimension(height)
        persistIfNeeded()
    }

    func updateDefaultViewportScaleMultiplier(_ value: Double) {
        defaultViewportScaleMultiplier = value
        persistIfNeeded()
    }

    func updateDefaultRegionResolution(_ value: RegionResolutionPreset) {
        defaultRegionResolution = value
        persistIfNeeded()
    }

    func updateDefaultMicronsResolution(_ value: MicronsResolutionPreset) {
        defaultMicronsResolution = value
        persistIfNeeded()
    }

    func updateBookmark(
        data: Data?,
        folderName: String?,
        folderPath: String? = nil,
        alwaysAsk: Bool? = nil,
        isUserFolderSelection: Bool = false
    ) {
        let normalizedPath = folderPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        let didChangeFolder: Bool
        if isUserFolderSelection {
            if let normalizedPath, let previousPath = saveFolderPath {
                didChangeFolder = (normalizedPath != previousPath)
            } else {
                didChangeFolder = (folderName != saveFolderName) || (saveFolderBookmarkData == nil)
            }
        } else {
            didChangeFolder = false
        }

        isLoading = true
        saveFolderBookmarkData = data
        saveFolderName = folderName
        if normalizedPath != nil || data == nil {
            saveFolderPath = normalizedPath
        }
        if let alwaysAsk {
            alwaysAskSaveLocation = alwaysAsk
        }
        isLoading = false
        if didChangeFolder {
            saveFolderVersion &+= 1
        }
        persist()
    }

    func load() {
        isLoading = true
        defer { isLoading = false }
        guard let data = UserDefaults.standard.data(forKey: Self.preferencesDefaultsKey),
              let prefs = try? JSONDecoder().decode(PersistedCapturePreferences.self, from: data) else {
            return
        }
        defaultMode = prefs.mode
        defaultFixedUnit = prefs.fixedUnit
        defaultFixedWidthPx = CaptureStorage.pixels(prefs.fixedWidthPx)
        defaultFixedHeightPx = CaptureStorage.pixels(prefs.fixedHeightPx)
        defaultFixedWidthMicrons = SlideCaptureGeometry.clampedMicronDimension(prefs.fixedWidthMicrons)
        defaultFixedHeightMicrons = SlideCaptureGeometry.clampedMicronDimension(prefs.fixedHeightMicrons)
        format = prefs.format
        includeScaleBar = prefs.includeScaleBar
        defaultViewportScaleMultiplier = prefs.viewportScaleMultiplier
        defaultRegionResolution = prefs.regionResolution
        defaultMicronsResolution = prefs.micronsResolution
        saveFolderBookmarkData = prefs.saveFolderBookmarkData
        saveFolderName = prefs.saveFolderName
        alwaysAskSaveLocation = prefs.alwaysAskSaveLocation
        if let bm = prefs.saveFolderBookmarkData {
            var stale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bm,
                options: CaptureStorage.resolve,
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                saveFolderPath = resolved.standardizedFileURL.path
            }
        }
    }

    private func persistIfNeeded() {
        guard !isLoading else { return }
        persist()
    }

    func persist() {
        let prefs = PersistedCapturePreferences(
            mode: defaultMode,
            fixedUnit: defaultFixedUnit,
            fixedWidthPx: defaultFixedWidthPx,
            fixedHeightPx: defaultFixedHeightPx,
            fixedWidthMicrons: defaultFixedWidthMicrons,
            fixedHeightMicrons: defaultFixedHeightMicrons,
            format: format,
            includeScaleBar: includeScaleBar,
            viewportScaleMultiplier: defaultViewportScaleMultiplier,
            regionResolution: defaultRegionResolution,
            micronsResolution: defaultMicronsResolution,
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
    @ObservationIgnored private var activeCaptureRequestID: UInt64 = 0
    @ObservationIgnored private var isCaptureCommitting: Bool = false
    @ObservationIgnored private var activeClipboardFileTask: Task<Void, Never>?
    @ObservationIgnored private var activeClipboardFileRequestID: UInt64 = 0
    @ObservationIgnored private var suppressNextFixedDraftCommit: Bool = false
    @ObservationIgnored private var preEditFilenameSnapshot: String?
    @ObservationIgnored private var suppressNextFilenameCommit: Bool = false
    @ObservationIgnored private var preEditFixedSnapshot: (
        widthPx: Int,
        heightPx: Int,
        widthMicrons: Double,
        heightMicrons: Double,
        centerOffset: CGSize,
        unit: FixedCaptureUnit
    )?

    /// Whether the interactive Capture Control Bar & canvas selection overlay are open.
    public var isOverlayActive = false

    /// Per-window capture session state (seeded from `SharedCapturePreferences` on init; never cross-mutates other open windows).
    public var mode: SlideCaptureMode {
        didSet {
            guard mode != oldValue else { return }
            sharedPrefs.updateDefaultMode(mode)
            handleModeChanged(from: oldValue)
            syncFixedDimensionDrafts()
        }
    }
    public var fixedUnit: FixedCaptureUnit {
        didSet {
            guard fixedUnit != oldValue else { return }
            sharedPrefs.updateDefaultFixedUnit(fixedUnit)
            handleFixedUnitChanged()
            syncFixedDimensionDrafts()
        }
    }
    public var fixedWidthPx: Int {
        didSet {
            let clamped = CaptureStorage.pixels(fixedWidthPx)
            if fixedWidthPx != clamped {
                fixedWidthPx = clamped
            }
        }
    }
    public var fixedHeightPx: Int {
        didSet {
            let clamped = CaptureStorage.pixels(fixedHeightPx)
            if fixedHeightPx != clamped {
                fixedHeightPx = clamped
            }
        }
    }
    public var fixedWidthMicrons: Double {
        didSet {
            let clamped = SlideCaptureGeometry.clampedMicronDimension(fixedWidthMicrons)
            if abs(fixedWidthMicrons - clamped) > 1e-9 {
                fixedWidthMicrons = clamped
            }
        }
    }
    public var fixedHeightMicrons: Double {
        didSet {
            let clamped = SlideCaptureGeometry.clampedMicronDimension(fixedHeightMicrons)
            if abs(fixedHeightMicrons - clamped) > 1e-9 {
                fixedHeightMicrons = clamped
            }
        }
    }
    public var viewportScaleMultiplier: Double {
        didSet {
            sharedPrefs.updateDefaultViewportScaleMultiplier(viewportScaleMultiplier)
        }
    }
    public var regionResolution: RegionResolutionPreset {
        didSet {
            sharedPrefs.updateDefaultRegionResolution(regionResolution)
        }
    }
    public var micronsResolution: MicronsResolutionPreset {
        didSet {
            sharedPrefs.updateDefaultMicronsResolution(micronsResolution)
        }
    }

    /// App-wide Settings-synced capture preferences.
    public var format: CaptureFileFormat {
        get { sharedPrefs.format }
        set { sharedPrefs.format = newValue }
    }
    public var includeScaleBar: Bool {
        get { sharedPrefs.includeScaleBar }
        set { sharedPrefs.includeScaleBar = newValue }
    }
    public var alwaysAskSaveLocation: Bool {
        get { sharedPrefs.alwaysAskSaveLocation }
        set { sharedPrefs.alwaysAskSaveLocation = newValue }
    }

    public var saveFolderName: String? { sharedPrefs.saveFolderName }
    public var saveFolderFullPath: String? { sharedPrefs.saveFolderPath }
    public var saveFolderDisplayPath: String? { sharedPrefs.saveFolderDisplayPath }
    public var hasConfiguredSaveFolder: Bool {
        sharedPrefs.saveFolderBookmarkData != nil && sharedPrefs.saveFolderName != nil
    }
    public var usesDirectFolderSave: Bool {
        !alwaysAskSaveLocation && hasConfiguredSaveFolder
    }
    private var rawSavedCountThisSession: Int = 0
    private var savedCountFolderVersion: UInt64 = 0
    public var savedCountThisSession: Int {
        savedCountFolderVersion == sharedPrefs.saveFolderVersion ? rawSavedCountThisSession : 0
    }
    public private(set) var isCapturing: Bool = false
    public private(set) var shutterFlashTick: UInt64 = 0
    public private(set) var lastFlashViewRect: CGRect?
    public private(set) var toast: CaptureToast?

    /// Optional per-slide custom filename stem (without extension) edited in the unified capture panel.
    /// Empty falls back to auto-generated `<slideTitle>_<descriptor>` naming.
    public var customFilenameStem: String = ""

    /// Trimmed custom filename stem with any redundant trailing `.png` / `.tiff` / `.tif` stripped, or `nil` when empty.
    public var normalizedCustomFilenameStem: String? {
        Self.normalizeFilenameStem(customFilenameStem)
    }

    private static func normalizeFilenameStem(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        for ext in [".png", ".tiff", ".tif"] {
            if lower.hasSuffix(ext), trimmed.count > ext.count {
                let stripped = String(trimmed.dropLast(ext.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return stripped.isEmpty ? nil : stripped
            }
        }
        return trimmed
    }

    public func beginEditingFilename() {
        suppressNextFilenameCommit = false
        if preEditFilenameSnapshot == nil {
            preEditFilenameSnapshot = customFilenameStem
        }
    }

    public func consumeSuppressedFilenameCommit() -> Bool {
        guard suppressNextFilenameCommit else { return false }
        suppressNextFilenameCommit = false
        return true
    }

    public func commitFilenameDraft() {
        preEditFilenameSnapshot = nil
        customFilenameStem = Self.normalizeFilenameStem(customFilenameStem) ?? ""
    }

    public func cancelFilenameEditing() {
        if let snap = preEditFilenameSnapshot {
            customFilenameStem = snap
            preEditFilenameSnapshot = nil
        }
        suppressNextFilenameCommit = true
    }

    /// Only apply the panel's custom filename when the panel is visibly open and capturing its active scope,
    /// preventing closed-panel `⌘S` shortcuts from silently reusing a stale region filename.
    private func effectiveCustomFilenameStem(forceViewport: Bool) -> String? {
        guard isOverlayActive, !forceViewport else { return nil }
        return normalizedCustomFilenameStem
    }

    /// Auto-generated default filename stem (without extension) shown as the Filename field placeholder.
    public var defaultFilenameStem: String {
        guard let title = document?.metadata?.title else { return "Slide" }
        let descriptor = resolvedTargetSpec(requireValidDrafts: false)?.descriptor ?? "View"
        let ext = format.fileExtension
        let suffix = "_\(descriptor).\(ext)"
        return SlideCaptureGeometry.sanitizeFilenameStem(title, reserving: suffix) + "_\(descriptor)"
    }

    /// True when the requested resolution exceeds `CaptureStorage.limit` (8192 px on macOS) and is scaled down.
    public var isCurrentTargetScaledDownToLimit: Bool {
        guard let doc = document, let meta = doc.metadata else { return false }
        let maxEdge = Double(CaptureStorage.limit)
        let canvas = effectiveCanvasSize
        let backing = max(1.0, doc.backingScaleFactor.isFinite ? doc.backingScaleFactor : 1.0)
        let effectiveMode: SlideCaptureMode = isOverlayActive ? mode : .viewport
        let requestedLongEdge: Double
        switch effectiveMode {
        case .viewport:
            requestedLongEdge = max(Double(canvas.width), Double(canvas.height)) * backing * viewportScaleMultiplier
        case .freeRegion:
            guard let rectL0 = freeRegionRectL0, SlideCaptureGeometry.isValidFreeRegion(rectL0) else { return false }
            let std = rectL0.standardized
            let basePx = max(Double(std.width), Double(std.height))
            let screenScale = max(doc.viewport.scale, 1e-6) * backing
            switch regionResolution {
            case .screen1x: requestedLongEdge = basePx * screenScale
            case .screen2x: requestedLongEdge = basePx * screenScale * 2.0
            case .screen4x: requestedLongEdge = basePx * screenScale * 4.0
            case .native1to1: requestedLongEdge = basePx
            }
        case .fixedSize:
            guard effectiveFixedUnit == .microns,
                  let mppX = meta.micronsPerPixelX, mppX > 0 else { return false }
            if let targetLong = micronsResolution.targetLongEdge {
                requestedLongEdge = Double(targetLong)
            } else {
                let mppY = meta.micronsPerPixelY ?? mppX
                requestedLongEdge = max(fixedWidthMicrons / mppX, fixedHeightMicrons / max(mppY, 1e-6))
            }
        }
        return requestedLongEdge > maxEdge + 0.5
    }

    /// Shared fixed-size dimension drafts & validation state so all capture entry points enforce the same validity rules.
    public var fixedWidthDraft: String = ""
    public var fixedHeightDraft: String = ""
    public var showWidthDraftError: Bool = false
    public var showHeightDraftError: Bool = false
    public var fixedDimensionErrorMessage: String?

    /// Level-0 slide rect for `.freeRegion` mode (nil until the user draws a region).
    public var freeRegionRectL0: CGRect?
    private var beforeFocus: (viewport: SlideViewportState, fitted: Bool, region: CGRect, focused: SlideViewportState)?
    var canReturnFromSelection: Bool {
        guard let old = beforeFocus else { return false }
        return freeRegionRectL0 == old.region && document?.viewport == old.focused
    }

    func toggleSelectionFocus() {
        guard let doc = document, !doc.isLoading, isOverlayActive, mode == .freeRegion else { return }
        if canReturnFromSelection, let old = beforeFocus {
            beforeFocus = nil
            if old.fitted {
                doc.fitToWindow()
            } else {
                doc.applyPlannedViewport(centerL0: CGPoint(x: old.viewport.centerX, y: old.viewport.centerY),
                                         scale: old.viewport.scale)
            }
            return
        }
        guard let rect = freeRegionRectL0,
              let focus = SlideCaptureGeometry.focusViewport(for: rect, canvas: doc.canvasPointSize,
                                                            bounds: doc.scaleBounds) else { return }
        let previous = doc.viewport
        let fitted = doc.isFittedToWindow
        doc.applyPlannedViewport(centerL0: CGPoint(x: focus.centerX, y: focus.centerY), scale: focus.scale)
        beforeFocus = (previous, fitted, rect, doc.viewport)
    }

    /// Offset from canvas center in view points for `.fixedSize` + `.pixels` viewfinder mode (preserved across slides for consistent side-by-side capture).
    public var fixedPixelCenterOffset: CGSize = .zero
    /// Center in Level-0 slide pixels for `.fixedSize` + `.microns` tissue-locked mode.
    public var fixedMicronsCenterL0: CGPoint?
    /// True while the user is actively dragging/resizing a capture box (renders alignment guides).
    public var isDraggingSelection: Bool = false

    public init() {
        let prefs = SharedCapturePreferences.shared
        self.mode = prefs.defaultMode
        self.fixedUnit = prefs.defaultFixedUnit
        self.fixedWidthPx = prefs.defaultFixedWidthPx
        self.fixedHeightPx = prefs.defaultFixedHeightPx
        self.fixedWidthMicrons = prefs.defaultFixedWidthMicrons
        self.fixedHeightMicrons = prefs.defaultFixedHeightMicrons
        self.viewportScaleMultiplier = prefs.defaultViewportScaleMultiplier
        self.regionResolution = prefs.defaultRegionResolution
        self.micronsResolution = prefs.defaultMicronsResolution
        self.savedCountFolderVersion = prefs.saveFolderVersion
        syncFixedDimensionDrafts()
    }

    public func attach(to document: SlideDocumentController) {
        self.document = document
        syncFixedDimensionDrafts()
    }

    public func createCenteredFreeRegion() {
        guard let doc = document, !doc.isLoading, doc.metadata != nil else { return }
        if !isOverlayActive {
            isOverlayActive = true
        }
        if mode != .freeRegion {
            mode = .freeRegion
        }
        let canvas = doc.canvasPointSize
        guard canvas.width > 20, canvas.height > 20 else { return }
        let visL0 = doc.viewport.visibleLevel0Rect(viewSize: canvas)
        let regionW = visL0.width * 0.5
        let regionH = visL0.height * 0.5
        let candidate = CGRect(
            x: visL0.midX - regionW * 0.5,
            y: visL0.midY - regionH * 0.5,
            width: regionW,
            height: regionH
        )
        if SlideCaptureGeometry.isValidFreeRegion(candidate) {
            freeRegionRectL0 = candidate
        }
    }

    public func nudgeActiveSelection(dxFraction: Double, dyFraction: Double) {
        guard let doc = document, isOverlayActive, doc.canvasPointSize.width > 10, doc.canvasPointSize.height > 10 else { return }
        let dx = doc.canvasPointSize.width * dxFraction
        let dy = doc.canvasPointSize.height * dyFraction
        if mode == .freeRegion, let current = freeRegionRectL0 {
            let safeScale = max(doc.viewport.scale, 1e-6)
            freeRegionRectL0 = current.offsetBy(dx: dx / safeScale, dy: dy / safeScale)
        } else if mode == .fixedSize {
            moveActiveBoxByViewDelta(dxPoints: dx, dyPoints: dy)
        }
    }

    public func resizeFreeRegion(scaleFactor: Double) {
        guard let doc = document, isOverlayActive, mode == .freeRegion,
              let current = freeRegionRectL0?.standardized, scaleFactor.isFinite, scaleFactor > 0 else { return }
        let minL0 = 12.0 / max(doc.viewport.scale, 1e-6)
        let newW = max(minL0, current.width * scaleFactor)
        let newH = max(minL0, current.height * scaleFactor)
        let resized = CGRect(
            x: current.midX - newW * 0.5,
            y: current.midY - newH * 0.5,
            width: newW,
            height: newH
        )
        if SlideCaptureGeometry.isValidFreeRegion(resized) {
            freeRegionRectL0 = resized
        }
    }

    // MARK: - Slide Lifecycle Hooks

    public func handleSlideOpened() {
        #if os(iOS)
        isOverlayActive = false
        #endif
        beforeFocus = nil
        // Keep `fixedPixelCenterOffset` intact across slide switches for consistent side-by-side capture.
        // Clear per-slide selection state, stale toasts, and any transient input validation errors.
        freeRegionRectL0 = nil
        fixedMicronsCenterL0 = nil
        customFilenameStem = ""
        preEditFilenameSnapshot = nil
        suppressNextFilenameCommit = false
        isDraggingSelection = false
        preEditFixedSnapshot = nil
        dismissToast()
        syncFixedDimensionDrafts()
    }

    public func handleSlideViewportAutoFitted() {
        if mode == .fixedSize && effectiveFixedUnit == .microns && fixedMicronsCenterL0 == nil {
            ensureMicronsCenterInitialized()
        }
    }

    public func handleSlideClosed() {
        beforeFocus = nil
        activeCaptureRequestID &+= 1
        activeCaptureTask?.cancel()
        activeCaptureTask = nil
        activeClipboardFileRequestID &+= 1
        activeClipboardFileTask?.cancel()
        activeClipboardFileTask = nil
        isCapturing = false
        freeRegionRectL0 = nil
        fixedMicronsCenterL0 = nil
        customFilenameStem = ""
        preEditFilenameSnapshot = nil
        suppressNextFilenameCommit = false
        isDraggingSelection = false
        isOverlayActive = false
        preEditFixedSnapshot = nil
        suppressNextFixedDraftCommit = false
        syncFixedDimensionDrafts()
        dismissToast()
    }

    public func handleWindowWillClose() {
        activeCaptureRequestID &+= 1
        activeCaptureTask?.cancel()
        activeCaptureTask = nil
        activeClipboardFileRequestID &+= 1
        activeClipboardFileTask?.cancel()
        activeClipboardFileTask = nil
        isCapturing = false
        preEditFixedSnapshot = nil
        suppressNextFixedDraftCommit = false
        dismissToast()
    }

    public func handleAccessRevoked() {
        closeOverlay()
        if !isCaptureCommitting {
            activeCaptureRequestID &+= 1
            activeCaptureTask?.cancel()
            activeCaptureTask = nil
            isCapturing = false
        }
        activeClipboardFileRequestID &+= 1
        activeClipboardFileTask?.cancel()
        activeClipboardFileTask = nil
    }

    func requireCaptureAccess(onUnlocked: (@MainActor () -> Void)? = nil) -> Bool {
        #if OPENLOUPE_APPSTORE
        guard let doc = document else { return false }
        let capturedGen = doc.slideGeneration
        let guardedCallback: (@MainActor () -> Void)?
        if let onUnlocked {
            guardedCallback = { [weak self] in
                guard let self, self.document?.slideGeneration == capturedGen else { return }
                onUnlocked()
            }
        } else {
            guardedCallback = nil
        }
        return PurchaseManager.shared.requireFullAccess(
            in: .mainWindowOwner(doc.windowID),
            onUnlocked: guardedCallback
        )
        #else
        return true
        #endif
    }

    // MARK: - Overlay Visibility & Mode Management

    #if os(iOS)
    func selectFixedSize(_ unit: FixedCaptureUnit, width: Double, height: Double) {
        guard let doc = document, doc.metadata != nil, !doc.isLoading else { return }
        guard requireCaptureAccess(onUnlocked: { [weak self] in
            self?.selectFixedSize(unit, width: width, height: height)
        }) else { return }
        if isOverlayActive { mode = .fixedSize }
        else { openOverlay(preferredMode: .fixedSize) }
        if unit == .pixels {
            applyPixelPreset(width: Int(width), height: Int(height))
        } else {
            applyMicronPreset(width: width, height: height)
        }
        recenterActiveBox()
        if unit == .microns, let rect = fixedMicronsLevel0Rect(),
           let fit = SlideCaptureGeometry.focusViewport(for: rect, canvas: doc.canvasPointSize, bounds: doc.scaleBounds) {
            doc.applyPlannedViewport(centerL0: CGPoint(x: fit.centerX, y: fit.centerY), scale: fit.scale)
        }
    }
    #endif

    public func toggleOverlay(preferredMode: SlideCaptureMode? = nil) {
        guard document?.metadata != nil else { return }
        if isOverlayActive {
            if let preferredMode, preferredMode != mode {
                mode = preferredMode
            } else {
                closeOverlay()
            }
        } else {
            guard requireCaptureAccess(onUnlocked: { [weak self] in
                self?.toggleOverlay(preferredMode: preferredMode)
            }) else {
                return
            }
            openOverlay(preferredMode: preferredMode)
        }
    }

    private func openOverlay(preferredMode: SlideCaptureMode?) {
        if let preferredMode { mode = preferredMode }
        if mode == .fixedSize && effectiveFixedUnit == .microns {
            ensureMicronsCenterInitialized()
        }
        syncFixedDimensionDrafts()
        isOverlayActive = true
    }

    public func closeOverlay() {
        beforeFocus = nil
        isOverlayActive = false
        isDraggingSelection = false
        preEditFixedSnapshot = nil
        syncFixedDimensionDrafts()
    }

    private func handleModeChanged(from oldValue: SlideCaptureMode) {
        beforeFocus = nil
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
        let y = document?.metadata?.micronsPerPixelY ?? mpp
        return mpp.isFinite && mpp > 0 && y.isFinite && y > 0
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
            return SlideCaptureGeometry.isValidFreeRegion(freeRegionRectL0)
        case .fixedSize:
            return true
        }
    }

    public func isFixedDimensionDraftValid(isWidth: Bool) -> Bool {
        let raw = isWidth ? fixedWidthDraft : fixedHeightDraft
        return SlideCaptureGeometry.parseDimensionInput(raw, unit: effectiveFixedUnit, clamp: false, maxEdge: CaptureStorage.limit) != nil
    }

    public var hasValidFixedDimensionDrafts: Bool {
        guard isOverlayActive, mode == .fixedSize else { return true }
        return isFixedDimensionDraftValid(isWidth: true) && isFixedDimensionDraftValid(isWidth: false)
    }

    public var canCaptureCurrentSelection: Bool {
        guard let doc = document, doc.metadata != nil, !doc.isLoading, !isCapturing, !isDraggingSelection else { return false }
        if !isOverlayActive || mode == .viewport { return true }
        if mode == .freeRegion { return SlideCaptureGeometry.isValidFreeRegion(freeRegionRectL0) }
        return hasValidFixedDimensionDrafts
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

    public func resolvedTargetSpec(forceViewport: Bool = false, requireValidDrafts: Bool = true) -> CaptureTargetSpec? {
        guard let doc = document, let meta = doc.metadata else { return nil }
        let canvas = effectiveCanvasSize
        let visL0 = doc.viewport.visibleLevel0Rect(viewSize: canvas)

        let effectiveMode: SlideCaptureMode = (forceViewport || !isOverlayActive) ? .viewport : mode
        if effectiveMode == .fixedSize && requireValidDrafts && !hasValidFixedDimensionDrafts {
            return nil
        }

        switch effectiveMode {
        case .viewport:
            #if os(iOS)
            // Mobile exposes the same screen-scale and native choices for both scopes.
            let dims = SlideCaptureGeometry.freeRegionOutputDimensions(
                rectInLevel0: visL0, viewportScale: doc.viewport.scale,
                backingScaleFactor: doc.backingScaleFactor, preset: regionResolution,
                maxEdge: CaptureStorage.limit
            )
            #else
            let dims = SlideCaptureGeometry.viewportOutputDimensions(
                canvasPointSize: canvas,
                backingScaleFactor: doc.backingScaleFactor,
                scaleMultiplier: viewportScaleMultiplier,
                maxEdge: CaptureStorage.limit
            )
            #endif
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
            guard let rectL0 = freeRegionRectL0, SlideCaptureGeometry.isValidFreeRegion(rectL0) else {
                return nil
            }
            let dims = SlideCaptureGeometry.freeRegionOutputDimensions(
                rectInLevel0: rectL0,
                viewportScale: doc.viewport.scale,
                backingScaleFactor: doc.backingScaleFactor,
                preset: regionResolution,
                maxEdge: CaptureStorage.limit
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
                    preset: micronsResolution,
                    maxEdge: CaptureStorage.limit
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
        guard canUseMicrons, let mppX = meta.micronsPerPixelX else { return nil }
        let mppY = meta.micronsPerPixelY ?? mppX
        return (Double(rectL0.width) * mppX, Double(rectL0.height) * mppY)
    }

    // MARK: - Dimension Editing, Validation, Presets & Canvas Box Helpers

    public func syncFixedDimensionDrafts() {
        switch effectiveFixedUnit {
        case .pixels:
            fixedWidthDraft = "\(fixedWidthPx)"
            fixedHeightDraft = "\(fixedHeightPx)"
        case .microns:
            fixedWidthDraft = SlideCaptureGeometry.micronInput(fixedWidthMicrons)
            fixedHeightDraft = SlideCaptureGeometry.micronInput(fixedHeightMicrons)
        }
        showWidthDraftError = false
        showHeightDraftError = false
        fixedDimensionErrorMessage = nil
    }

    public func beginEditingFixedDimension() {
        suppressNextFixedDraftCommit = false
        if preEditFixedSnapshot == nil {
            preEditFixedSnapshot = (
                widthPx: fixedWidthPx,
                heightPx: fixedHeightPx,
                widthMicrons: fixedWidthMicrons,
                heightMicrons: fixedHeightMicrons,
                centerOffset: fixedPixelCenterOffset,
                unit: effectiveFixedUnit
            )
        }
    }

    /// Consumes a one-shot suppression flag set by Escape cancellation so the ensuing focus-loss
    /// `.onChange(of: focusedField)` does not re-commit or beep after cancelling.
    public func consumeSuppressedFixedDraftCommit() -> Bool {
        guard suppressNextFixedDraftCommit else { return false }
        suppressNextFixedDraftCommit = false
        return true
    }

    /// Updates a live draft without immediately flashing an error border while the user is mid-typing.
    /// When the draft is already in valid range, updates the canvas box preview live.
    public func updateFixedDimensionDraft(_ rawText: String, isWidth: Bool) {
        if isWidth {
            if fixedWidthDraft != rawText { fixedWidthDraft = rawText }
            showWidthDraftError = false
        } else {
            if fixedHeightDraft != rawText { fixedHeightDraft = rawText }
            showHeightDraftError = false
        }
        if !showWidthDraftError && !showHeightDraftError {
            fixedDimensionErrorMessage = nil
        }

        let unit = effectiveFixedUnit
        guard let parsed = SlideCaptureGeometry.parseDimensionInput(rawText, unit: unit, clamp: false, maxEdge: CaptureStorage.limit) else {
            return
        }

        switch unit {
        case .pixels:
            let intVal = CaptureStorage.pixels(Int(parsed.rounded()))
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

    /// Commits one fixed dimension field on blur or Return: clamps valid out-of-range numbers and displays
    /// the clamped result explicitly, or marks the field invalid without overwriting the active value.
    @discardableResult
    public func commitFixedDimensionDraft(isWidth: Bool, clearSnapshotIfAllValid: Bool = false) -> Bool {
        let unit = effectiveFixedUnit
        let rawText = isWidth ? fixedWidthDraft : fixedHeightDraft
        guard let parsed = SlideCaptureGeometry.parseDimensionInput(rawText, unit: unit, clamp: true, maxEdge: CaptureStorage.limit) else {
            if isWidth {
                showWidthDraftError = true
            } else {
                showHeightDraftError = true
            }
            fixedDimensionErrorMessage = OpenLoupeLocalization.string("Enter a valid positive number.")
            #if os(macOS)
            NSSound.beep()
            #endif
            return false
        }

        switch unit {
        case .pixels:
            let clamped = CaptureStorage.pixels(Int(parsed.rounded()))
            if isWidth {
                fixedWidthPx = clamped
                fixedWidthDraft = "\(clamped)"
                showWidthDraftError = false
            } else {
                fixedHeightPx = clamped
                fixedHeightDraft = "\(clamped)"
                showHeightDraftError = false
            }
            if let layout = fixedPixelLayout() {
                fixedPixelCenterOffset = layout.clampedCenterOffset
            }
            if isFixedDimensionDraftValid(isWidth: true) && isFixedDimensionDraftValid(isWidth: false) {
                sharedPrefs.updateDefaultPixelDimensions(width: fixedWidthPx, height: fixedHeightPx)
            }
        case .microns:
            let clamped = SlideCaptureGeometry.clampedMicronDimension(parsed)
            if isWidth {
                fixedWidthMicrons = clamped
                fixedWidthDraft = SlideCaptureGeometry.micronInput(clamped)
                showWidthDraftError = false
            } else {
                fixedHeightMicrons = clamped
                fixedHeightDraft = SlideCaptureGeometry.micronInput(clamped)
                showHeightDraftError = false
            }
            if isFixedDimensionDraftValid(isWidth: true) && isFixedDimensionDraftValid(isWidth: false) {
                sharedPrefs.updateDefaultMicronDimensions(width: fixedWidthMicrons, height: fixedHeightMicrons)
            }
        }

        if !showWidthDraftError && !showHeightDraftError {
            fixedDimensionErrorMessage = nil
            if clearSnapshotIfAllValid {
                preEditFixedSnapshot = nil
            }
        }
        return true
    }

    @discardableResult
    public func commitAllFixedDimensionDrafts() -> Bool {
        let okW = commitFixedDimensionDraft(isWidth: true, clearSnapshotIfAllValid: false)
        let okH = commitFixedDimensionDraft(isWidth: false, clearSnapshotIfAllValid: false)
        if okW && okH {
            preEditFixedSnapshot = nil
        }
        return okW && okH
    }

    /// True Escape cancellation: restores the pre-edit dimensions and viewfinder center offset
    /// even if live preview already mutated the box, and suppresses the ensuing blur commit.
    public func cancelFixedDimensionEditing() {
        if let snap = preEditFixedSnapshot {
            fixedWidthPx = snap.widthPx
            fixedHeightPx = snap.heightPx
            fixedWidthMicrons = snap.widthMicrons
            fixedHeightMicrons = snap.heightMicrons
            fixedPixelCenterOffset = snap.centerOffset
            if effectiveFixedUnit == .pixels, let layout = fixedPixelLayout() {
                fixedPixelCenterOffset = layout.clampedCenterOffset
            }
            preEditFixedSnapshot = nil
        }
        suppressNextFixedDraftCommit = true
        syncFixedDimensionDrafts()
    }

    private func flagInvalidFixedDraftsIfNeeded(forceViewport: Bool) -> Bool {
        guard !forceViewport, isOverlayActive, mode == .fixedSize else { return true }
        let validW = isFixedDimensionDraftValid(isWidth: true)
        let validH = isFixedDimensionDraftValid(isWidth: false)
        guard validW && validH else {
            showWidthDraftError = !validW
            showHeightDraftError = !validH
            fixedDimensionErrorMessage = OpenLoupeLocalization.string("Enter a valid positive number.")
            #if os(macOS)
            NSSound.beep()
            #endif
            return false
        }
        return true
    }

    public func applyPixelPreset(width: Int, height: Int) {
        preEditFixedSnapshot = nil
        fixedUnit = .pixels
        fixedWidthPx = CaptureStorage.pixels(width)
        fixedHeightPx = CaptureStorage.pixels(height)
        sharedPrefs.updateDefaultPixelDimensions(width: fixedWidthPx, height: fixedHeightPx)
        if let layout = fixedPixelLayout() {
            fixedPixelCenterOffset = layout.clampedCenterOffset
        }
        syncFixedDimensionDrafts()
    }

    public func applyMicronPreset(width: Double, height: Double) {
        guard canUseMicrons else { return }
        preEditFixedSnapshot = nil
        fixedUnit = .microns
        fixedWidthMicrons = SlideCaptureGeometry.clampedMicronDimension(width)
        fixedHeightMicrons = SlideCaptureGeometry.clampedMicronDimension(height)
        sharedPrefs.updateDefaultMicronDimensions(width: fixedWidthMicrons, height: fixedHeightMicrons)
        ensureMicronsCenterInitialized()
        syncFixedDimensionDrafts()
    }

    public func swapFixedDimensions() {
        guard commitAllFixedDimensionDrafts() else { return }
        switch effectiveFixedUnit {
        case .pixels:
            let oldW = fixedWidthPx
            fixedWidthPx = fixedHeightPx
            fixedHeightPx = oldW
            sharedPrefs.updateDefaultPixelDimensions(width: fixedWidthPx, height: fixedHeightPx)
            if let layout = fixedPixelLayout() {
                fixedPixelCenterOffset = layout.clampedCenterOffset
            }
        case .microns:
            let oldW = fixedWidthMicrons
            fixedWidthMicrons = fixedHeightMicrons
            fixedHeightMicrons = oldW
            sharedPrefs.updateDefaultMicronDimensions(width: fixedWidthMicrons, height: fixedHeightMicrons)
        }
        syncFixedDimensionDrafts()
    }

    public func clearFreeRegion() {
        beforeFocus = nil
        freeRegionRectL0 = nil
        isDraggingSelection = false
    }

    public func previewLockFreeRegionToFixedPixels() -> (width: Int, height: Int)? {
        guard let doc = document,
              let meta = doc.metadata,
              let rectL0 = freeRegionRectL0,
              SlideCaptureGeometry.isValidFreeRegion(rectL0),
              let plan = SlideCaptureGeometry.planLockFreeRegionToFixedPixels(
                  rectL0: rectL0,
                  currentCenterL0: CGPoint(x: doc.viewport.centerX, y: doc.viewport.centerY),
                  currentViewportScale: doc.viewport.scale,
                  scaleBounds: doc.scaleBounds,
                  slideBaseSize: CGSize(width: meta.baseWidth, height: meta.baseHeight),
                  canvasPointSize: effectiveCanvasSize,
                  backingScaleFactor: max(1.0, doc.backingScaleFactor),
                  maxEdge: CaptureStorage.limit
              ) else {
            return nil
        }
        return (plan.widthPx, plan.heightPx)
    }

    public func previewLockFreeRegionToFixedMicrons() -> (width: Double, height: Double)? {
        guard canUseMicrons,
              let mppX = document?.metadata?.micronsPerPixelX,
              let rectL0 = freeRegionRectL0,
              SlideCaptureGeometry.isValidFreeRegion(rectL0),
              let plan = SlideCaptureGeometry.planLockFreeRegionToFixedMicrons(
                  rectL0: rectL0,
                  micronsPerPixelX: mppX,
                  micronsPerPixelY: document?.metadata?.micronsPerPixelY
              ) else {
            return nil
        }
        return (plan.widthMicrons, plan.heightMicrons)
    }

    /// Locks the currently drawn freehand region's dimensions into `.fixedSize` mode in-place for consistent capture.
    /// Runs a pure-geometry pre-simulation first so invalid aspect ratios, zoom-limit violations, or excessive
    /// clamping expansion never silently crop the tissue selection or mutate viewport/preferences on failure.
    public func lockFreeRegionAsFixedSize(unit: FixedCaptureUnit? = nil) {
        guard let doc = document,
              !doc.isLoading,
              let meta = doc.metadata,
              let rectL0 = freeRegionRectL0,
              SlideCaptureGeometry.isValidFreeRegion(rectL0) else {
            return
        }

        if (unit ?? effectiveFixedUnit) == .microns {
            guard canUseMicrons, let mppX = meta.micronsPerPixelX else { return }
            guard let plan = SlideCaptureGeometry.planLockFreeRegionToFixedMicrons(
                rectL0: rectL0,
                micronsPerPixelX: mppX,
                micronsPerPixelY: meta.micronsPerPixelY
            ) else {
                showToast(
                    title: OpenLoupeLocalization.string("Selection Cannot Be Locked"),
                    subtitle: OpenLoupeLocalization.string("Could not lock the selection to a fixed size without cropping or exceeding size limits; kept your freehand region."),
                    savedFileURL: nil,
                    previewImage: nil,
                    isError: true
                )
                return
            }
            preEditFixedSnapshot = nil
            fixedUnit = .microns
            fixedWidthMicrons = plan.widthMicrons
            fixedHeightMicrons = plan.heightMicrons
            sharedPrefs.updateDefaultMicronDimensions(width: fixedWidthMicrons, height: fixedHeightMicrons)
            fixedMicronsCenterL0 = plan.centerL0
            mode = .fixedSize
            syncFixedDimensionDrafts()
            return
        }

        guard let plan = SlideCaptureGeometry.planLockFreeRegionToFixedPixels(
            rectL0: rectL0,
            currentCenterL0: CGPoint(x: doc.viewport.centerX, y: doc.viewport.centerY),
            currentViewportScale: doc.viewport.scale,
            scaleBounds: doc.scaleBounds,
            slideBaseSize: CGSize(width: meta.baseWidth, height: meta.baseHeight),
            canvasPointSize: effectiveCanvasSize,
            backingScaleFactor: max(1.0, doc.backingScaleFactor),
            maxEdge: CaptureStorage.limit
        ) else {
            showToast(
                title: OpenLoupeLocalization.string("Selection Cannot Be Locked"),
                subtitle: OpenLoupeLocalization.string("Could not lock the selection to a fixed size without cropping or exceeding size limits; kept your freehand region."),
                savedFileURL: nil,
                previewImage: nil,
                isError: true
            )
            return
        }

        // Single atomic commit after pure-geometry validation succeeds.
        if let targetCenter = plan.targetViewportCenterL0, let targetScale = plan.targetViewportScale {
            doc.applyPlannedViewport(centerL0: targetCenter, scale: targetScale)
        }
        preEditFixedSnapshot = nil
        fixedUnit = .pixels
        fixedWidthPx = plan.widthPx
        fixedHeightPx = plan.heightPx
        sharedPrefs.updateDefaultPixelDimensions(width: fixedWidthPx, height: fixedHeightPx)
        fixedPixelCenterOffset = plan.centerOffsetPoints
        mode = .fixedSize
        syncFixedDimensionDrafts()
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

    // MARK: - Save Folder Bookmark Management

    #if os(macOS)

    @discardableResult
    static func selectAndPersistSaveFolder(preserveAlwaysAsk: Bool = false) -> SaveFolderSelectionResult {
        let panel = NSOpenPanel()
        panel.title = OpenLoupeLocalization.string("Choose Screenshot Folder")
        panel.message = OpenLoupeLocalization.string("Select a folder where OpenLoupe will automatically save consecutive screenshots with sequential filenames.")
        panel.prompt = OpenLoupeLocalization.string("Use Folder")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false

        if let existing = resolveBookmarkURL(SharedCapturePreferences.shared.saveFolderBookmarkData)?.url {
            panel.directoryURL = existing
        }

        guard panel.runModal() == .OK, let folderURL = panel.url else {
            return .cancelled
        }

        return persistSaveFolder(folderURL, preserveAlwaysAsk: preserveAlwaysAsk)
    }
    #endif

    static func persistSaveFolder(_ folderURL: URL, preserveAlwaysAsk: Bool = false) -> SaveFolderSelectionResult {
        let access = SecurityScopedToken(url: folderURL)
        defer { access.release() }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDirectory),
              isDirectory.boolValue, FileManager.default.isWritableFile(atPath: folderURL.path) else {
            return .notWritable(folderURL.lastPathComponent)
        }

        do {
            let bookmark = try folderURL.bookmarkData(
                options: CaptureStorage.create,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            SharedCapturePreferences.shared.updateBookmark(
                data: bookmark,
                folderName: folderURL.lastPathComponent,
                folderPath: folderURL.path,
                alwaysAsk: preserveAlwaysAsk ? nil : false,
                isUserFolderSelection: true
            )
            return .selected(folderURL)
        } catch {
            return .bookmarkFailed(error.localizedDescription)
        }
    }

    #if os(iOS)
    func forgetSaveFolder() {
        sharedPrefs.updateBookmark(data: nil, folderName: nil, alwaysAsk: false, isUserFolderSelection: true)
    }
    #else
    @discardableResult
    public func chooseSaveFolder(preserveAlwaysAsk: Bool = false) -> URL? {
        switch Self.selectAndPersistSaveFolder(preserveAlwaysAsk: preserveAlwaysAsk) {
        case .selected(let folderURL):
            rawSavedCountThisSession = 0
            savedCountFolderVersion = sharedPrefs.saveFolderVersion
            return folderURL
        case .cancelled:
            return nil
        case .notWritable(let folderName):
            showToast(
                title: OpenLoupeLocalization.string("Folder is Not Writable"),
                subtitle: folderName,
                savedFileURL: nil,
                previewImage: nil,
                isError: true
            )
            return nil
        case .bookmarkFailed(let message):
            showToast(
                title: OpenLoupeLocalization.string("Unable to Save Folder Permission"),
                subtitle: message,
                savedFileURL: nil,
                previewImage: nil,
                isError: true
            )
            return nil
        }
    }

    public func revealSaveFolderInFinder() {
        guard let resolved = resolveSaveFolderURL() else {
            _ = chooseSaveFolder(preserveAlwaysAsk: true)
            return
        }
        let token = SecurityScopedToken(url: resolved.url)
        defer { token.release() }
        NSWorkspace.shared.open(resolved.url)
    }

    public func revealFileInFinder(_ url: URL, folderScopeBookmarkData: Data? = nil) {
        let resolvedFolder = folderScopeBookmarkData.flatMap { Self.resolveBookmarkURL($0) }
            ?? resolveSaveFolderURL()
        if let resolved = resolvedFolder {
            let token = SecurityScopedToken(url: resolved.url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
            token.release()
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    #endif

    private static func resolveBookmarkURL(_ bookmarkData: Data?) -> (url: URL, isStale: Bool)? {
        guard let bm = bookmarkData else { return nil }
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bm,
            options: CaptureStorage.resolve,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }
        return (url, isStale)
    }

    private func resolveSaveFolderURL() -> (url: URL, isStale: Bool)? {
        guard let resolved = Self.resolveBookmarkURL(sharedPrefs.saveFolderBookmarkData) else {
            return nil
        }
        if resolved.isStale {
            let token = SecurityScopedToken(url: resolved.url)
            if let refreshed = try? resolved.url.bookmarkData(
                options: CaptureStorage.create,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                sharedPrefs.updateBookmark(
                    data: refreshed,
                    folderName: resolved.url.lastPathComponent,
                    folderPath: resolved.url.path,
                    isUserFolderSelection: false
                )
            }
            token.release()
        }
        return resolved
    }

    // MARK: - Capture Actions (Auto-Save, Save As, Clipboard)

    public func captureNow(forceViewport: Bool = false, ignoreAlwaysAsk: Bool = false) {
        guard !isCapturing,
              let doc = document,
              !doc.isLoading,
              doc.metadata != nil else {
            return
        }
        guard requireCaptureAccess(onUnlocked: { [weak self] in
            self?.captureNow(forceViewport: forceViewport, ignoreAlwaysAsk: ignoreAlwaysAsk)
        }) else {
            return
        }
        guard flagInvalidFixedDraftsIfNeeded(forceViewport: forceViewport),
              let reader = doc.reader,
              let meta = doc.metadata,
              let spec = resolvedTargetSpec(forceViewport: forceViewport) else {
            return
        }

        // Freeze immutable capture parameters before any modal folder/save panel runs.
        let frozenSettings = doc.channelSettings
        let frozenBrightfield = doc.brightfieldSettings
        let frozenAsTIFF = format.isTIFF
        let frozenExt = format.fileExtension
        let frozenDrawBar = includeScaleBar && canUseMicrons
        let frozenSlideTitle = meta.title
        let frozenCustomStem = effectiveCustomFilenameStem(forceViewport: forceViewport)
        let frozenGen = doc.slideGeneration
        let frozenOpenRequestID = doc.activeOpenRequestID

        #if os(macOS)
        if !ignoreAlwaysAsk && (alwaysAskSaveLocation || sharedPrefs.saveFolderBookmarkData == nil) {
            performSaveAs(
                reader: reader,
                meta: meta,
                spec: spec,
                settings: frozenSettings,
                brightfield: frozenBrightfield,
                asTIFF: frozenAsTIFF,
                fileExtension: frozenExt,
                drawBar: frozenDrawBar,
                preferredCustomStem: frozenCustomStem,
                frozenGen: frozenGen,
                frozenOpenRequestID: frozenOpenRequestID,
                doc: doc
            )
            return
        }

        #endif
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
            #if os(iOS)
            forgetSaveFolder()
            doc.presentError(
                titleKey: "Screenshot Failed",
                messageKey: "Choose a writable screenshot folder again."
            )
            return
            #else
            folderURL = chooseSaveFolder(preserveAlwaysAsk: ignoreAlwaysAsk)
            guard doc.slideGeneration == frozenGen,
                  !doc.isLoading,
                  doc.metadata != nil,
                  doc.activeOpenRequestID == frozenOpenRequestID else {
                return
            }
            #endif
        }
        guard let targetFolder = folderURL else { return }

        let folderVersionAtStart = sharedPrefs.saveFolderVersion
        let folderBookmarkSnapshot = sharedPrefs.saveFolderBookmarkData

        activeCaptureRequestID &+= 1
        let requestID = activeCaptureRequestID
        isCapturing = true
        activeCaptureTask?.cancel()
        activeCaptureTask = Task {
            do {
                // Phase 1 & 2 (cancellable): render & encode in memory before reserving or writing any file.
                let encoded = try await Self.runOffMainRenderAndEncode(
                    reader: reader,
                    spec: spec,
                    settings: frozenSettings,
                    brightfield: frozenBrightfield,
                    drawBar: frozenDrawBar,
                    asTIFF: frozenAsTIFF
                )

                // Synchronous MainActor commit barrier: re-check access before touching disk.
                guard !Task.isCancelled,
                      requestID == self.activeCaptureRequestID,
                      frozenGen == self.document?.slideGeneration,
                      frozenOpenRequestID == self.document?.activeOpenRequestID,
                      !(self.document?.isLoading ?? true) else {
                    if requestID == self.activeCaptureRequestID {
                        self.isCapturing = false
                        self.activeCaptureTask = nil
                    }
                    return
                }
                #if OPENLOUPE_APPSTORE
                guard PurchaseManager.shared.checkAccessNow() else {
                    self.isCapturing = false
                    self.activeCaptureTask = nil
                    if let docID = self.document?.windowID {
                        PurchaseManager.shared.presentOffer(in: .mainWindowOwner(docID))
                    }
                    return
                }
                #endif

                // Phase 3 (uncancellable atomic commit): once started, finish writing atomically.
                let sourceURL = meta.sourceURL
                self.isCaptureCommitting = true
                defer { self.isCaptureCommitting = false }
                let commitTask = Task.detached(priority: .userInitiated) { () throws -> URL in
                    let token = SecurityScopedToken(url: targetFolder)
                    defer { token.release() }
                    do {
                        if let customStem = frozenCustomStem {
                            return try SlideCaptureGeometry.writeSafeExportImageData(
                                encoded.data,
                                in: targetFolder,
                                preferredStem: customStem,
                                fileExtension: frozenExt,
                                sourceSlideURL: sourceURL
                            )
                        }
                        return try SlideCaptureGeometry.writeUniqueSequentialImageData(
                            encoded.data,
                            in: targetFolder,
                            stem: frozenSlideTitle,
                            descriptor: spec.descriptor,
                            fileExtension: frozenExt,
                            sourceSlideURL: sourceURL
                        )
                    } catch SlideCaptureGeometry.SafeExportError.conflictsWithSourceSlide {
                        throw SlideError.ioFailure(
                            OpenLoupeLocalization.string("Choose a different file name or folder so the currently open slide is not overwritten.")
                        )
                    }
                }
                let savedURL = try await commitTask.value

                guard requestID == self.activeCaptureRequestID else { return }
                self.isCapturing = false
                self.activeCaptureTask = nil
                if folderVersionAtStart == self.sharedPrefs.saveFolderVersion {
                    if self.savedCountFolderVersion != folderVersionAtStart {
                        self.rawSavedCountThisSession = 0
                        self.savedCountFolderVersion = folderVersionAtStart
                    }
                    self.rawSavedCountThisSession += 1
                }
                guard frozenGen == self.document?.slideGeneration, !(self.document?.isLoading ?? true) else { return }
                self.triggerShutterFlash(viewRect: spec.viewRectForFlash)
                self.showToast(
                    title: OpenLoupeLocalization.format("Saved %@", savedURL.lastPathComponent),
                    subtitle: self.formatSpecSummary(spec, requestedScaleBar: frozenDrawBar, micronsPerPixelX: meta.micronsPerPixelX),
                    savedFileURL: savedURL,
                    folderScopeBookmarkData: folderBookmarkSnapshot,
                    previewImage: encoded.thumb,
                    isError: false
                )
            } catch is CancellationError {
                if requestID == self.activeCaptureRequestID {
                    self.isCapturing = false
                    self.activeCaptureTask = nil
                }
            } catch {
                guard requestID == self.activeCaptureRequestID else { return }
                self.isCapturing = false
                self.activeCaptureTask = nil
                guard frozenGen == self.document?.slideGeneration else { return }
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

    #if os(macOS)
    public func captureSaveAs(forceViewport: Bool = false) {
        guard !isCapturing,
              let doc = document,
              !doc.isLoading,
              doc.metadata != nil else {
            return
        }
        guard requireCaptureAccess(onUnlocked: { [weak self] in
            self?.captureSaveAs(forceViewport: forceViewport)
        }) else {
            return
        }
        guard flagInvalidFixedDraftsIfNeeded(forceViewport: forceViewport),
              let reader = doc.reader,
              let meta = doc.metadata,
              let spec = resolvedTargetSpec(forceViewport: forceViewport) else {
            return
        }
        performSaveAs(
            reader: reader,
            meta: meta,
            spec: spec,
            settings: doc.channelSettings,
            brightfield: doc.brightfieldSettings,
            asTIFF: format.isTIFF,
            fileExtension: format.fileExtension,
            drawBar: includeScaleBar && canUseMicrons,
            preferredCustomStem: effectiveCustomFilenameStem(forceViewport: forceViewport),
            frozenGen: doc.slideGeneration,
            frozenOpenRequestID: doc.activeOpenRequestID,
            doc: doc
        )
    }

    private func performSaveAs(
        reader: any SlideReader,
        meta: SlideMetadata,
        spec: CaptureTargetSpec,
        settings: [ChannelDisplaySetting],
        brightfield: BrightfieldDisplaySetting,
        asTIFF: Bool,
        fileExtension: String,
        drawBar: Bool,
        preferredCustomStem: String? = nil,
        frozenGen: UInt64,
        frozenOpenRequestID: UInt64,
        doc: SlideDocumentController
    ) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [asTIFF ? .tiff : .png]
        let defaultFilename: String
        if let customStem = preferredCustomStem {
            let extSuffix = ".\(fileExtension)"
            defaultFilename = SlideCaptureGeometry.sanitizeFilenameStem(customStem, reserving: extSuffix) + extSuffix
        } else {
            let suffix = "_\(spec.descriptor).\(fileExtension)"
            defaultFilename = SlideCaptureGeometry.sanitizeFilenameStem(meta.title, reserving: suffix) + suffix
        }
        panel.nameFieldStringValue = defaultFilename
        if let resolved = resolveSaveFolderURL() {
            panel.directoryURL = resolved.url
        }
        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let destURL = panel.url else { return }
            let destSnapshot = SlideCompositor.ExportDestinationSnapshot.capture(for: destURL)
            guard doc.slideGeneration == frozenGen,
                  !doc.isLoading,
                  doc.metadata != nil,
                  doc.activeOpenRequestID == frozenOpenRequestID else {
                return
            }
            if SlideCaptureGeometry.conflictsWithSourceSlide(destinationURL: destURL, sourceURL: meta.sourceURL) {
                self.showToast(
                    title: OpenLoupeLocalization.string("Cannot Overwrite Source Slide"),
                    subtitle: OpenLoupeLocalization.string("Choose a different file name or folder so the currently open slide is not overwritten."),
                    savedFileURL: nil,
                    previewImage: nil,
                    isError: true
                )
                return
            }
            #if OPENLOUPE_APPSTORE
            guard PurchaseManager.shared.checkAccessNow() else {
                PurchaseManager.shared.presentOffer(in: .mainWindowOwner(doc.windowID))
                return
            }
            #endif

            self.activeCaptureRequestID &+= 1
            let requestID = self.activeCaptureRequestID
            self.isCapturing = true
            self.activeCaptureTask?.cancel()
            self.activeCaptureTask = Task {
                do {
                    // Phase 1 & 2 (cancellable): render region & encode lossless bytes in memory.
                    let encoded = try await Self.runOffMainRenderAndEncode(
                        reader: reader,
                        spec: spec,
                        settings: settings,
                        brightfield: brightfield,
                        drawBar: drawBar,
                        asTIFF: asTIFF
                    )

                    // Synchronous MainActor commit barrier: once crossed, atomic write is uncancelled.
                    guard !Task.isCancelled,
                          requestID == self.activeCaptureRequestID,
                          frozenGen == self.document?.slideGeneration,
                          !(self.document?.isLoading ?? true) else {
                        if requestID == self.activeCaptureRequestID {
                            self.isCapturing = false
                            self.activeCaptureTask = nil
                        }
                        return
                    }
                    guard !SlideCaptureGeometry.conflictsWithSourceSlide(destinationURL: destURL, sourceURL: meta.sourceURL) else {
                        self.isCapturing = false
                        self.activeCaptureTask = nil
                        self.showToast(
                            title: OpenLoupeLocalization.string("Cannot Overwrite Source Slide"),
                            subtitle: OpenLoupeLocalization.string("Choose a different file name or folder so the currently open slide is not overwritten."),
                            savedFileURL: nil,
                            previewImage: nil,
                            isError: true
                        )
                        return
                    }
                    #if OPENLOUPE_APPSTORE
                    guard PurchaseManager.shared.checkAccessNow() else {
                        self.isCapturing = false
                        self.activeCaptureTask = nil
                        if let docID = self.document?.windowID {
                            PurchaseManager.shared.presentOffer(in: .mainWindowOwner(docID))
                        }
                        return
                    }
                    #endif

                    // Phase 3 (uncancellable atomic commit): closing/switching slides cannot corrupt destination file.
                    self.isCaptureCommitting = true
                    defer { self.isCaptureCommitting = false }
                    let commitTask = Task.detached(priority: .userInitiated) {
                        try SlideCompositor.writeEncodedImageAtomically(
                            encoded.data,
                            to: destURL,
                            expectedDestination: destSnapshot
                        )
                    }
                    try await commitTask.value

                    guard requestID == self.activeCaptureRequestID else { return }
                    self.isCapturing = false
                    self.activeCaptureTask = nil
                    guard frozenGen == self.document?.slideGeneration else { return }
                    self.triggerShutterFlash(viewRect: spec.viewRectForFlash)
                    self.showToast(
                        title: OpenLoupeLocalization.format("Saved %@", destURL.lastPathComponent),
                        subtitle: self.formatSpecSummary(spec, requestedScaleBar: drawBar, micronsPerPixelX: meta.micronsPerPixelX),
                        savedFileURL: destURL,
                        folderScopeBookmarkData: nil,
                        previewImage: encoded.thumb,
                        isError: false
                    )
                } catch is CancellationError {
                    if requestID == self.activeCaptureRequestID {
                        self.isCapturing = false
                        self.activeCaptureTask = nil
                    }
                } catch {
                    guard requestID == self.activeCaptureRequestID else { return }
                    self.isCapturing = false
                    self.activeCaptureTask = nil
                    guard frozenGen == self.document?.slideGeneration else { return }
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
        if let hostWindow = NSApp.keyWindow ?? NSApp.mainWindow {
            panel.beginSheetModal(for: hostWindow, completionHandler: handleResponse)
        } else {
            panel.begin(completionHandler: handleResponse)
        }
    }

    #endif

    public func captureToClipboard(forceViewport: Bool = false) {
        guard !isCapturing,
              let doc = document,
              !doc.isLoading,
              doc.metadata != nil else {
            return
        }
        guard requireCaptureAccess(onUnlocked: { [weak self] in
            self?.captureToClipboard(forceViewport: forceViewport)
        }) else {
            return
        }
        guard flagInvalidFixedDraftsIfNeeded(forceViewport: forceViewport),
              let reader = doc.reader,
              let spec = resolvedTargetSpec(forceViewport: forceViewport) else {
            return
        }

        let settings = doc.channelSettings
        let brightfield = doc.brightfieldSettings
        let drawBar = includeScaleBar && canUseMicrons
        let gen = doc.slideGeneration
        let openID = doc.activeOpenRequestID
        #if os(macOS)
        let initialPasteboardChangeCount = NSPasteboard.general.changeCount
        #else
        let initialPasteboardChangeCount = UIPasteboard.general.changeCount
        #endif

        activeCaptureRequestID &+= 1
        let requestID = activeCaptureRequestID
        isCapturing = true
        activeCaptureTask?.cancel()
        activeCaptureTask = Task {
            do {
                #if os(iOS)
                let payload = try await Self.runOffMainRenderAndEncode(
                    reader: reader, spec: spec, settings: settings, brightfield: brightfield, drawBar: drawBar, asTIFF: false
                )
                #else
                let payload = try await Self.runOffMainClipboardRender(
                    reader: reader,
                    spec: spec,
                    settings: settings,
                    brightfield: brightfield,
                    drawBar: drawBar
                )

                #endif
                guard requestID == self.activeCaptureRequestID else { return }
                self.isCapturing = false
                self.activeCaptureTask = nil
                guard !Task.isCancelled,
                      gen == self.document?.slideGeneration,
                      openID == self.document?.activeOpenRequestID,
                      !(self.document?.isLoading ?? true) else { return }
                #if OPENLOUPE_APPSTORE
                guard PurchaseManager.shared.checkAccessNow() else {
                    if let docID = self.document?.windowID {
                        PurchaseManager.shared.presentOffer(in: .mainWindowOwner(docID))
                    }
                    return
                }
                #endif

                #if os(iOS)
                let pb = UIPasteboard.general
                guard pb.changeCount == initialPasteboardChangeCount else { return }
                pb.setItems([[UTType.png.identifier: payload.data]], options: [:])
                #else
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

                #endif
                self.triggerShutterFlash(viewRect: spec.viewRectForFlash)
                self.showToast(
                    title: OpenLoupeLocalization.string("Copied to Clipboard"),
                    subtitle: self.formatSpecSummary(spec, requestedScaleBar: drawBar, micronsPerPixelX: self.document?.metadata?.micronsPerPixelX),
                    savedFileURL: nil,
                    previewImage: payload.thumb,
                    isError: false
                )
            } catch is CancellationError {
                if requestID == self.activeCaptureRequestID {
                    self.isCapturing = false
                    self.activeCaptureTask = nil
                }
            } catch {
                guard requestID == self.activeCaptureRequestID else { return }
                self.isCapturing = false
                self.activeCaptureTask = nil
                guard gen == self.document?.slideGeneration else { return }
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

    #if os(macOS)
    public func copySavedFileToClipboard(_ fileURL: URL, folderScopeBookmarkData: Data? = nil) {
        guard requireCaptureAccess(onUnlocked: { [weak self] in
            self?.copySavedFileToClipboard(fileURL, folderScopeBookmarkData: folderScopeBookmarkData)
        }) else {
            return
        }
        let folderScopeURL = (folderScopeBookmarkData.flatMap { Self.resolveBookmarkURL($0) } ?? resolveSaveFolderURL())?.url
        let initialPasteboardChangeCount = NSPasteboard.general.changeCount
        let gen = document?.slideGeneration
        activeClipboardFileRequestID &+= 1
        let requestID = activeClipboardFileRequestID
        activeClipboardFileTask?.cancel()
        activeClipboardFileTask = Task {
            do {
                let payload = try await Self.runOffMainClipboardFileRead(
                    fileURL: fileURL,
                    folderScopeURL: folderScopeURL
                )

                guard requestID == self.activeClipboardFileRequestID else { return }
                self.activeClipboardFileTask = nil
                guard !Task.isCancelled, gen == self.document?.slideGeneration else { return }
                #if OPENLOUPE_APPSTORE
                guard PurchaseManager.shared.checkAccessNow() else {
                    if let docID = self.document?.windowID {
                        PurchaseManager.shared.presentOffer(in: .mainWindowOwner(docID))
                    }
                    return
                }
                #endif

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
                if requestID == self.activeClipboardFileRequestID {
                    self.activeClipboardFileTask = nil
                }
            } catch {
                guard requestID == self.activeClipboardFileRequestID else { return }
                self.activeClipboardFileTask = nil
                guard gen == self.document?.slideGeneration else { return }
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

    #endif

    private nonisolated static func runOffMainRenderAndEncode(
        reader: any SlideReader,
        spec: CaptureTargetSpec,
        settings: [ChannelDisplaySetting],
        brightfield: BrightfieldDisplaySetting,
        drawBar: Bool,
        asTIFF: Bool
    ) async throws -> (data: Data, thumb: CGImage?) {
        let detached = Task.detached(priority: .userInitiated) { () async throws -> (data: Data, thumb: CGImage?) in
            try Task.checkCancellation()
            guard let cg = try await SlideCompositor.renderRegion(
                reader: reader,
                rectInLevel0: spec.level0Rect,
                outputSize: CGSize(width: spec.outputWidth, height: spec.outputHeight),
                channelSettings: settings,
                brightfieldSettings: brightfield,
                includeScaleBar: drawBar
            ) else {
                throw SlideError.decodingFailure(OpenLoupeLocalization.string("Could not render capture region."))
            }
            try Task.checkCancellation()
            let encoded = try SlideCompositor.encodeImageData(cg, asTIFF: asTIFF, metadata: reader.metadata, rectInLevel0: spec.level0Rect)
            try Task.checkCancellation()
            return (encoded, makeThumbnail(from: cg, maxDimension: 144))
        }
        return try await withTaskCancellationHandler {
            try await detached.value
        } onCancel: {
            detached.cancel()
        }
    }

    #if os(macOS)
    private nonisolated static func runOffMainClipboardRender(
        reader: any SlideReader,
        spec: CaptureTargetSpec,
        settings: [ChannelDisplaySetting],
        brightfield: BrightfieldDisplaySetting,
        drawBar: Bool
    ) async throws -> (png: Data, tiff: Data, thumb: CGImage?) {
        try Task.checkCancellation()
        guard let cg = try await SlideCompositor.renderRegion(
            reader: reader,
            rectInLevel0: spec.level0Rect,
            outputSize: CGSize(width: spec.outputWidth, height: spec.outputHeight),
            channelSettings: settings,
            brightfieldSettings: brightfield,
            includeScaleBar: drawBar
        ) else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("Could not render capture region."))
        }
        try Task.checkCancellation()
        let pngData = try SlideCompositor.encodeImageData(cg, asTIFF: false)
        let tiffData = try SlideCompositor.encodeImageData(cg, asTIFF: true, metadata: reader.metadata, rectInLevel0: spec.level0Rect)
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
        let tiffData = try (CGImageSourceGetType(src) as String? == UTType.tiff.identifier)
            ? Data(contentsOf: fileURL, options: .mappedIfSafe)
            : SlideCompositor.encodeImageData(cg, asTIFF: true)
        return (pngData, tiffData, cg.width, cg.height, makeThumbnail(from: cg, maxDimension: 144))
    }

    #endif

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
            space: SlideCompositor.outputColorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
        return ctx.makeImage()
    }

    // MARK: - Feedback Helpers

    private func formatSpecSummary(
        _ spec: CaptureTargetSpec,
        requestedScaleBar: Bool = false,
        micronsPerPixelX: Double? = nil
    ) -> String {
        var parts = ["\(spec.outputWidth) × \(spec.outputHeight) px"]
        if let phys = spec.physicalMicrons {
            parts.append("\(SlideCaptureGeometry.formatMicrons(phys.width)) × \(SlideCaptureGeometry.formatMicrons(phys.height)) µm")
        }
        if requestedScaleBar, let mpp0 = micronsPerPixelX, mpp0 > 0, spec.outputWidth > 0 {
            let outputMPP = mpp0 * (Double(spec.level0Rect.width) / Double(spec.outputWidth))
            if !SlideCompositor.canFitScaleBar(
                outputWidth: spec.outputWidth,
                outputHeight: spec.outputHeight,
                micronsPerPixel: outputMPP
            ) {
                parts.append(OpenLoupeLocalization.string("Output size is too small to include a calibrated scale bar."))
            }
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
        folderScopeBookmarkData: Data? = nil,
        previewImage: CGImage?,
        isError: Bool
    ) {
        let preserveHover = (toast != nil) && isToastHovered
        toastDismissTask?.cancel()
        toastDismissTask = nil
        isToastHovered = preserveHover
        let next = CaptureToast(
            title: title,
            subtitle: subtitle,
            savedFileURL: savedFileURL,
            folderScopeBookmarkData: folderScopeBookmarkData,
            previewImage: previewImage,
            isError: isError
        )
        toast = next

        let announcement = subtitle.isEmpty ? title : "\(title). \(subtitle)"
        #if os(macOS)
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: announcement,
                .priority: (isError ? NSAccessibilityPriorityLevel.high : NSAccessibilityPriorityLevel.medium).rawValue
            ]
        )

        #else
        UIAccessibility.post(notification: .announcement, argument: announcement)
        #endif

        // Error toasts stay visible until explicitly dismissed; hovered toasts pause auto-dismiss until unhovered.
        guard !isError, !isToastHovered else { return }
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
                self.isToastHovered = false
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
