import AppKit
import CoreGraphics
import Foundation
import Observation
import OpenLoupeCore
import simd

public struct SlideViewportState: Equatable, Sendable {
    /// Center of viewport in Level-0 slide pixel coordinates.
    public var centerX: Double = 0
    public var centerY: Double = 0
    /// Screen points per Level-0 pixel (`1.0` = 100% native 1:1).
    public var scale: Double = 1.0

    public init(centerX: Double = 0, centerY: Double = 0, scale: Double = 1.0) {
        self.centerX = centerX
        self.centerY = centerY
        self.scale = scale
    }

    public func visibleLevel0Rect(viewSize: CGSize) -> CGRect {
        let safeScale = max(scale, 1e-6)
        let w = Double(viewSize.width) / safeScale
        let h = Double(viewSize.height) / safeScale
        return CGRect(x: centerX - w * 0.5, y: centerY - h * 0.5, width: w, height: h)
    }
}

public struct RecentSlideEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: String { path }
    public let title: String
    public let path: String
    public let formatLabel: String
    public let bookmarkData: Data?
    public let companionBookmarkData: Data?
    public let lastOpenedAt: Date
}

@MainActor
@Observable
public final class RecentSlidesStore {
    public static let shared = RecentSlidesStore()
    private static let recentDefaultsKey = "OpenLoupe.RecentSlides.v1"

    public private(set) var entries: [RecentSlideEntry] = []

    private init() {
        load()
    }

    public func record(url: URL, companionURL: URL?, metadata: SlideMetadata) {
        let bm = try? url.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let cbm = try? companionURL?.bookmarkData(
            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let entry = RecentSlideEntry(
            title: metadata.title,
            path: url.path,
            formatLabel: metadata.format.shortLabel,
            bookmarkData: bm,
            companionBookmarkData: cbm,
            lastOpenedAt: Date()
        )
        entries.removeAll { $0.path == entry.path }
        entries.insert(entry, at: 0)
        if entries.count > 10 {
            entries = Array(entries.prefix(10))
        }
        if let encoded = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(encoded, forKey: Self.recentDefaultsKey)
        }
    }

    public func clear() {
        entries = []
        UserDefaults.standard.removeObject(forKey: Self.recentDefaultsKey)
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.recentDefaultsKey),
              let decoded = try? JSONDecoder().decode([RecentSlideEntry].self, from: data) else {
            return
        }
        entries = decoded
    }
}

@MainActor
@Observable
public final class SlideDocumentController {
    public private(set) var reader: (any SlideReader)?
    public private(set) var metadata: SlideMetadata?
    public private(set) var tileCache = TileCache(maxBytes: 512 * 1024 * 1024)
    public var channelSettings: [ChannelDisplaySetting] = []
    public var viewport = SlideViewportState()
    public var canvasPointSize: CGSize = .zero
    public private(set) var backingScaleFactor: Double = max(1.0, Double(NSScreen.main?.backingScaleFactor ?? 2.0))

    public private(set) var overviewImage: CGImage?
    public private(set) var associatedImages: [AssociatedImageKind: CGImage] = [:]
    public private(set) var isLoading = false
    public private(set) var isComputingAutoContrast = false
    public var errorMessage: String?

    public var showInspector = true
    public var showMinimap = true
    public var showHUD = true
    public var showExportSheet = false
    public var inspectorTab: InspectorTab = .channels
    public let capture = SlideCaptureController()

    public var recentSlides: [RecentSlideEntry] {
        RecentSlidesStore.shared.entries
    }
    /// Incremented whenever the active slide changes so Metal view discards old GPU textures.
    public private(set) var slideGeneration: UInt64 = 0
    /// Currently soloed channel ID, if any (observable so UI & VoiceOver reflect solo state).
    public private(set) var soloedChannelID: Int?

    public enum InspectorTab: String, CaseIterable, Identifiable {
        case channels
        case info
        public var id: String { rawValue }
    }

    @ObservationIgnored public weak var undoManager: UndoManager?
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var overviewTask: Task<Void, Never>?
    @ObservationIgnored private var associatedImagesTask: Task<Void, Never>?
    @ObservationIgnored private var autoContrastTask: Task<Void, Never>?
    @ObservationIgnored private var soloBackupVisibility: [Int: Bool]?
    @ObservationIgnored private var pendingAutoFit = false
    @ObservationIgnored private var canvasRenderHook: (() -> Void)?
    private static let customChannelNamesDefaultsKey = "OpenLoupe.CustomChannelNames.v1"

    public init() {
        capture.attach(to: self)
    }

    public func attachCanvasRenderHook(_ hook: @escaping () -> Void) {
        self.canvasRenderHook = hook
    }

    public func updateCanvasSize(_ newSize: CGSize) {
        guard newSize.width > 10 && newSize.height > 10 && newSize != canvasPointSize else { return }
        canvasPointSize = newSize
        if pendingAutoFit && metadata != nil {
            pendingAutoFit = false
            fitToWindow()
            capture.handleSlideViewportAutoFitted()
        }
    }

    public func updateBackingScaleFactor(_ newScale: Double) {
        guard newScale.isFinite, newScale >= 1.0, abs(newScale - backingScaleFactor) > 0.01 else { return }
        backingScaleFactor = newScale
    }

    // MARK: - Open & Sandbox Companion Folder Grant

    public func openPanelForFile() {
        let panel = NSOpenPanel()
        panel.title = OpenLoupeLocalization.string("Open Whole-Slide Image")
        panel.message = OpenLoupeLocalization.string("Select a .mrxs, .svs, .ndpi, .ome.tif, .tif file, or an MRXS data folder.")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        if panel.runModal() == .OK, let url = panel.url {
            openSlide(at: url)
        }
    }

    public func openPanelForFolder() {
        let panel = NSOpenPanel()
        panel.title = OpenLoupeLocalization.string("Open MRXS Slide Folder")
        panel.message = OpenLoupeLocalization.string("Select the folder containing Slidedat.ini (or the parent folder containing both .mrxs and its data folder).")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            openSlide(at: url)
        }
    }

    public func openSlide(at url: URL, companionDirectoryURL: URL? = nil) {
        openTask?.cancel()
        overviewTask?.cancel()
        associatedImagesTask?.cancel()
        autoContrastTask?.cancel()
        isComputingAutoContrast = false
        errorMessage = nil
        isLoading = true
        soloBackupVisibility = nil
        soloedChannelID = nil

        let targetURL = url
        let companionURL = companionDirectoryURL

        openTask = Task {
            do {
                let openedReader = try await Task.detached(priority: .userInitiated) {
                    try OpenLoupeLoader.open(url: targetURL, companionDirectoryURL: companionURL)
                }.value

                guard !Task.isCancelled else { return }
                let oldCache = self.tileCache
                self.tileCache = TileCache(maxBytes: 512 * 1024 * 1024)
                Task { await oldCache.removeAll() }

                let nextShowInspector = (openedReader.metadata.colorMode == .fluorescenceMultiChannel)
                let inspectorWillResizeCanvas = (self.metadata == nil) || (self.showInspector != nextShowInspector)

                var nextSettings = ChannelDisplaySetting.defaultSettings(for: openedReader.metadata.channels)
                self.applySavedCustomChannelNames(
                    to: &nextSettings,
                    slideKey: openedReader.metadata.sourceURL.standardizedFileURL.path
                )

                self.reader = openedReader
                self.metadata = openedReader.metadata
                self.channelSettings = nextSettings
                self.overviewImage = nil
                self.associatedImages = [:]
                self.slideGeneration &+= 1
                self.inspectorTab = nextShowInspector ? .channels : .info
                self.showInspector = nextShowInspector
                self.isLoading = false
                self.pendingAutoFit = true
                self.capture.handleSlideOpened()

                if self.canvasPointSize.width > 10 && self.canvasPointSize.height > 10 {
                    self.fitToWindow()
                    self.capture.handleSlideViewportAutoFitted()
                    if !inspectorWillResizeCanvas {
                        self.pendingAutoFit = false
                    }
                }

                self.recordRecentSlide(
                    url: targetURL,
                    companionURL: companionURL,
                    metadata: openedReader.metadata
                )
                self.loadOverview(for: openedReader, generation: self.slideGeneration)
                self.loadAssociatedImages(for: openedReader, generation: self.slideGeneration)
            } catch SlideError.companionDirectoryAccessRequired(let expectedDirURL) {
                guard !Task.isCancelled else { return }
                self.isLoading = false
                self.promptForMRXSCompanionFolder(mrxsURL: targetURL, expectedDirectoryURL: expectedDirURL)
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoading = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func openRecentSlide(_ entry: RecentSlideEntry) {
        var resolvedMain: URL?
        var resolvedCompanion: URL?

        if let bm = entry.bookmarkData {
            var stale = false
            resolvedMain = try? URL(
                resolvingBookmarkData: bm,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
        }
        if let cbm = entry.companionBookmarkData {
            var stale = false
            resolvedCompanion = try? URL(
                resolvingBookmarkData: cbm,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
        }
        let finalURL = resolvedMain ?? URL(fileURLWithPath: entry.path)
        openSlide(at: finalURL, companionDirectoryURL: resolvedCompanion)
    }

    public func closeSlide() {
        openTask?.cancel()
        overviewTask?.cancel()
        associatedImagesTask?.cancel()
        autoContrastTask?.cancel()
        isComputingAutoContrast = false
        pendingAutoFit = false
        showExportSheet = false
        capture.handleSlideClosed()
        canvasPointSize = .zero
        reader = nil
        metadata = nil
        channelSettings = []
        soloBackupVisibility = nil
        soloedChannelID = nil
        overviewImage = nil
        associatedImages = [:]
        errorMessage = nil
        let oldCache = self.tileCache
        self.tileCache = TileCache(maxBytes: 512 * 1024 * 1024)
        slideGeneration &+= 1
        requestRender()
        Task { await oldCache.removeAll() }
    }

    private func promptForMRXSCompanionFolder(mrxsURL: URL, expectedDirectoryURL: URL) {
        let panel = NSOpenPanel()
        panel.title = OpenLoupeLocalization.string("Grant Access to MRXS Data Folder")
        panel.message = OpenLoupeLocalization.format(
            "Allow OpenLoupe to read the companion data folder '%@' so this MRXS slide can be opened.",
            expectedDirectoryURL.lastPathComponent
        )
        panel.prompt = OpenLoupeLocalization.string("Grant Folder Access")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = expectedDirectoryURL.deletingLastPathComponent()

        if panel.runModal() == .OK, let grantedDir = panel.url {
            openSlide(at: mrxsURL, companionDirectoryURL: grantedDir)
        } else {
            errorMessage = OpenLoupeLocalization.format(
                "Folder access cancelled. You can also drag the '%@' folder directly into OpenLoupe.",
                expectedDirectoryURL.lastPathComponent
            )
        }
    }

    // MARK: - Viewport Controls

    public static let defaultMagnificationPresets: [Double] = SlideMagnification.defaultPresets

    private var scaleBounds: (min: Double, max: Double) {
        guard let meta = metadata else { return (0.002, 25.0) }
        let effectiveW = canvasPointSize.width > 10 ? Double(canvasPointSize.width) : 1200.0
        let effectiveH = canvasPointSize.height > 10 ? Double(canvasPointSize.height) : 800.0
        let minScale = min(0.002, (min(effectiveW, effectiveH) * 0.25) / Double(max(1, max(meta.baseWidth, meta.baseHeight))))
        let maxScale = 25.0 / max(1.0, backingScaleFactor)
        return (minScale, maxScale)
    }

    public func fitToWindow() {
        guard let meta = metadata else { return }
        let viewW = max(200.0, Double(canvasPointSize.width))
        let viewH = max(200.0, Double(canvasPointSize.height))
        let padFactor = 0.94
        let scaleX = (viewW * padFactor) / Double(meta.baseWidth)
        let scaleY = (viewH * padFactor) / Double(meta.baseHeight)
        viewport = SlideViewportState(
            centerX: Double(meta.baseWidth) * 0.5,
            centerY: Double(meta.baseHeight) * 0.5,
            scale: max(1e-5, min(scaleX, scaleY))
        )
        requestRender()
    }

    @discardableResult
    public func centerAndSetScale(_ proposedScale: Double, centerL0: CGPoint) -> Bool {
        guard metadata != nil, proposedScale.isFinite, proposedScale > 0 else { return false }
        let bounds = scaleBounds
        guard proposedScale >= bounds.min * 0.99, proposedScale <= bounds.max * 1.01 else {
            return false
        }
        let newScale = min(max(proposedScale, bounds.min), bounds.max)
        pendingAutoFit = false
        viewport.centerX = Double(centerL0.x)
        viewport.centerY = Double(centerL0.y)
        viewport.scale = newScale
        clampViewportCenter()
        requestRender()
        return abs(viewport.scale - proposedScale) / max(proposedScale, 1e-9) < 0.015
            && abs(viewport.centerX - Double(centerL0.x)) < 1.0
            && abs(viewport.centerY - Double(centerL0.y)) < 1.0
    }

    public func setScale(_ proposedScale: Double, anchorInView: CGPoint? = nil) {
        guard metadata != nil, proposedScale.isFinite, proposedScale > 0 else { return }
        pendingAutoFit = false
        let oldScale = viewport.scale
        let bounds = scaleBounds
        let newScale = min(max(proposedScale, bounds.min), bounds.max)
        guard abs(newScale - oldScale) > 1e-9 else { return }

        if let anchor = anchorInView {
            let effectiveW = canvasPointSize.width > 10 ? Double(canvasPointSize.width) : 1200.0
            let effectiveH = canvasPointSize.height > 10 ? Double(canvasPointSize.height) : 800.0
            let dxView = Double(anchor.x) - effectiveW * 0.5
            let dyView = Double(anchor.y) - effectiveH * 0.5
            let slideX = viewport.centerX + dxView / oldScale
            let slideY = viewport.centerY + dyView / oldScale
            viewport.centerX = slideX - dxView / newScale
            viewport.centerY = slideY - dyView / newScale
        }
        viewport.scale = newScale
        clampViewportCenter()
        requestRender()
    }

    /// Physical display pixels per Level-0 slide pixel (`1.0` = razor-sharp native 1:1 on Retina and 1× displays).
    public var physicalPixelsPerLevel0: Double {
        viewport.scale * max(1.0, backingScaleFactor)
    }

    public func zoomTo1To1() {
        setScale(1.0 / max(1.0, backingScaleFactor))
    }

    public func zoomToMagnification(_ magnification: Double) {
        guard magnification.isFinite, magnification > 0 else { return }
        let targetPhysicalScale = magnification / effectiveBaseMagnification
        setScale(targetPhysicalScale / max(1.0, backingScaleFactor))
    }

    @discardableResult
    public func applyMagnificationInput(_ rawText: String) -> Bool {
        guard let targetPhysicalScale = SlideMagnification.parseInputToScale(
            rawText,
            baseMagnification: effectiveBaseMagnification
        ) else {
            return false
        }
        setScale(targetPhysicalScale / max(1.0, backingScaleFactor))
        return true
    }

    public func zoom(by factor: Double, anchorInView: CGPoint? = nil) {
        guard factor.isFinite, factor > 0 else { return }
        setScale(viewport.scale * factor, anchorInView: anchorInView)
    }

    public func pan(deltaViewPoints: CGSize) {
        guard metadata != nil else { return }
        pendingAutoFit = false
        let s = max(viewport.scale, 1e-6)
        viewport.centerX -= Double(deltaViewPoints.width) / s
        viewport.centerY -= Double(deltaViewPoints.height) / s
        clampViewportCenter()
        requestRender()
    }

    public func jumpToNormalizedPoint(_ norm: CGPoint) {
        guard let meta = metadata else { return }
        pendingAutoFit = false
        viewport.centerX = Double(min(max(norm.x, 0), 1)) * Double(meta.baseWidth)
        viewport.centerY = Double(min(max(norm.y, 0), 1)) * Double(meta.baseHeight)
        clampViewportCenter()
        requestRender()
    }

    private func clampViewportCenter() {
        guard let meta = metadata else { return }
        let marginX = Double(meta.baseWidth) * 0.15
        let marginY = Double(meta.baseHeight) * 0.15
        viewport.centerX = min(max(viewport.centerX, -marginX), Double(meta.baseWidth) + marginX)
        viewport.centerY = min(max(viewport.centerY, -marginY), Double(meta.baseHeight) + marginY)
    }

    public var effectiveBaseMagnification: Double {
        SlideMagnification.effectiveBaseMagnification(
            objectiveMagnification: metadata?.objectiveMagnification,
            micronsPerPixelX: metadata?.micronsPerPixelX
        )
    }

    public var currentDisplayMagnification: Double {
        effectiveBaseMagnification * physicalPixelsPerLevel0
    }

    public var currentEffectiveMagnification: Double? {
        guard metadata != nil else { return nil }
        return currentDisplayMagnification
    }

    public var currentScaleBar: (pixels: Double, label: String)? {
        guard let mpp0 = metadata?.micronsPerPixelX, mpp0 > 0 else { return nil }
        let screenMPP = mpp0 / max(viewport.scale, 1e-6)
        return SlideCompositor.niceScaleBar(micronsPerPixel: screenMPP, targetPixels: 130.0)
    }

    // MARK: - Fluorescence Channel Controls

    public func isChannelSoloed(id: Int) -> Bool {
        soloedChannelID == id
    }

    private func applyChannelSettingsSnapshot(_ snapshot: [ChannelDisplaySetting], actionName: String) {
        let previous = channelSettings
        let gen = slideGeneration
        channelSettings = snapshot
        soloBackupVisibility = nil
        soloedChannelID = nil
        requestRender()
        refreshOverviewForCurrentChannels()

        undoManager?.registerUndo(withTarget: self) { target in
            Task { @MainActor in
                guard target.slideGeneration == gen else { return }
                target.applyChannelSettingsSnapshot(previous, actionName: actionName)
            }
        }
        undoManager?.setActionName(actionName)
    }

    public func toggleChannelVisibility(id: Int) {
        guard let idx = channelSettings.firstIndex(where: { $0.id == id }) else { return }
        soloBackupVisibility = nil
        soloedChannelID = nil
        channelSettings[idx].isVisible.toggle()
        requestRender()
        refreshOverviewForCurrentChannels()
    }

    public func soloChannel(id: Int) {
        let visibleIDs = channelSettings.filter(\.isVisible).map(\.id)
        if visibleIDs == [id], let backup = soloBackupVisibility {
            // Un-solo: restore previous visibility
            for i in channelSettings.indices {
                channelSettings[i].isVisible = backup[channelSettings[i].id] ?? true
            }
            soloBackupVisibility = nil
            soloedChannelID = nil
        } else {
            if soloBackupVisibility == nil {
                var snapshot: [Int: Bool] = [:]
                for ch in channelSettings { snapshot[ch.id] = ch.isVisible }
                soloBackupVisibility = snapshot
            }
            for i in channelSettings.indices {
                channelSettings[i].isVisible = (channelSettings[i].id == id)
            }
            soloedChannelID = id
        }
        requestRender()
        refreshOverviewForCurrentChannels()
    }

    public func showAllChannels() {
        soloBackupVisibility = nil
        soloedChannelID = nil
        for i in channelSettings.indices {
            channelSettings[i].isVisible = true
        }
        requestRender()
        refreshOverviewForCurrentChannels()
    }

    public func resetAllChannels() {
        guard let meta = metadata else { return }
        var defaults = ChannelDisplaySetting.defaultSettings(for: meta.channels)
        applySavedCustomChannelNames(to: &defaults, slideKey: meta.sourceURL.standardizedFileURL.path)
        applyChannelSettingsSnapshot(defaults, actionName: OpenLoupeLocalization.string("Reset Channels"))
    }

    public func renameChannel(id: Int, newName: String) {
        guard let idx = channelSettings.firstIndex(where: { $0.id == id }) else { return }
        let originalName = metadata?.channels.first(where: { $0.id == id })?.name ?? "Channel \(id + 1)"
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmed.isEmpty ? originalName : trimmed
        channelSettings[idx].name = resolvedName

        if let slideKey = metadata?.sourceURL.standardizedFileURL.path {
            saveCustomChannelName(
                resolvedName == originalName ? nil : resolvedName,
                forChannelID: id,
                slideKey: slideKey
            )
        }
    }

    public func restoreDefaultChannelName(id: Int) {
        renameChannel(id: id, newName: "")
    }

    private func loadCustomChannelNameStore() -> [String: [String: String]] {
        guard let data = UserDefaults.standard.data(forKey: Self.customChannelNamesDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: [String: String]].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func applySavedCustomChannelNames(to settings: inout [ChannelDisplaySetting], slideKey: String) {
        let store = loadCustomChannelNameStore()
        guard let saved = store[slideKey], !saved.isEmpty else { return }
        for i in settings.indices {
            if let custom = saved[String(settings[i].id)],
               !custom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                settings[i].name = custom
            }
        }
    }

    private func saveCustomChannelName(_ customName: String?, forChannelID id: Int, slideKey: String) {
        var store = loadCustomChannelNameStore()
        var perSlide = store[slideKey] ?? [:]
        if let customName, !customName.isEmpty {
            perSlide[String(id)] = customName
        } else {
            perSlide.removeValue(forKey: String(id))
        }
        if perSlide.isEmpty {
            store.removeValue(forKey: slideKey)
        } else {
            store[slideKey] = perSlide
            if store.count > 100, let oldest = store.keys.first(where: { $0 != slideKey }) {
                store.removeValue(forKey: oldest)
            }
        }
        if let encoded = try? JSONEncoder().encode(store) {
            UserDefaults.standard.set(encoded, forKey: Self.customChannelNamesDefaultsKey)
        }
    }

    public func applyAutoContrast() {
        guard let reader, !isComputingAutoContrast else { return }
        autoContrastTask?.cancel()
        isComputingAutoContrast = true
        let current = channelSettings
        let initialLevelsByID = Dictionary(
            uniqueKeysWithValues: current.map { ($0.id, (min: $0.minLevel, max: $0.maxLevel)) }
        )
        let gen = slideGeneration
        let visibleRect: CGRect? = (canvasPointSize.width > 10 && canvasPointSize.height > 10)
            ? viewport.visibleLevel0Rect(viewSize: canvasPointSize)
            : nil
        autoContrastTask = Task {
            defer {
                if gen == self.slideGeneration {
                    self.isComputingAutoContrast = false
                }
            }
            do {
                let auto = try await Task.detached(priority: .userInitiated) {
                    try await SlideCompositor.computeAutoContrast(
                        reader: reader,
                        currentSettings: current,
                        visibleRectInLevel0: visibleRect
                    )
                }.value
                guard !Task.isCancelled, gen == self.slideGeneration else { return }
                let computedByID = Dictionary(uniqueKeysWithValues: auto.map { ($0.id, $0) })
                var merged = self.channelSettings
                for idx in merged.indices {
                    let chID = merged[idx].id
                    guard let computed = computedByID[chID],
                          let initial = initialLevelsByID[chID] else { continue }
                    // Preserve any user edits made while auto-contrast was running (visibility, color, gamma,
                    // custom channel name, or manual min/max slider adjustments).
                    let unchangedMin = abs(merged[idx].minLevel - initial.min) < 1e-6
                    let unchangedMax = abs(merged[idx].maxLevel - initial.max) < 1e-6
                    if unchangedMin && unchangedMax {
                        merged[idx].minLevel = computed.minLevel
                        merged[idx].maxLevel = computed.maxLevel
                    }
                }
                self.applyChannelSettingsSnapshot(
                    merged,
                    actionName: OpenLoupeLocalization.string("Auto Contrast")
                )
            } catch is CancellationError {
                // Cancelled cleanly when switching slides
            } catch {
                guard !Task.isCancelled, gen == self.slideGeneration else { return }
                self.capture.showToast(
                    title: OpenLoupeLocalization.string("Auto Contrast Failed"),
                    subtitle: error.localizedDescription,
                    savedFileURL: nil,
                    previewImage: nil,
                    isError: true
                )
            }
        }
    }

    public func notifyChannelParametersChanged() {
        requestRender()
        refreshOverviewForCurrentChannels()
    }

    public func requestRender() {
        canvasRenderHook?()
    }

    // MARK: - Overview, Associated Images & Recent Persistence

    private func loadOverview(for reader: any SlideReader, generation: UInt64) {
        let settings = channelSettings
        overviewTask?.cancel()
        overviewTask = Task {
            let overview = try? await Task.detached(priority: .utility) {
                try await SlideCompositor.renderOverview(reader: reader, channelSettings: settings, maxDimension: 512)
            }.value
            guard !Task.isCancelled, generation == self.slideGeneration else { return }
            self.overviewImage = overview
        }
    }

    private func loadAssociatedImages(for reader: any SlideReader, generation: UInt64) {
        associatedImagesTask?.cancel()
        associatedImagesTask = Task {
            for kind in reader.metadata.availableAssociatedImages {
                guard !Task.isCancelled else { return }
                let img = try? await Task.detached(priority: .background) {
                    try await reader.readAssociatedImage(kind)
                }.value
                guard !Task.isCancelled, generation == self.slideGeneration else { return }
                if let img {
                    self.associatedImages[kind] = img
                }
            }
        }
    }

    private func refreshOverviewForCurrentChannels() {
        guard let reader, metadata?.colorMode == .fluorescenceMultiChannel else { return }
        let settings = channelSettings
        let gen = slideGeneration
        overviewTask?.cancel()
        overviewTask = Task {
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled, gen == self.slideGeneration else { return }
            let img = try? await Task.detached(priority: .utility) {
                try await SlideCompositor.renderOverview(reader: reader, channelSettings: settings, maxDimension: 384)
            }.value
            guard !Task.isCancelled, gen == self.slideGeneration else { return }
            if let img { self.overviewImage = img }
        }
    }

    private func recordRecentSlide(url: URL, companionURL: URL?, metadata: SlideMetadata) {
        RecentSlidesStore.shared.record(url: url, companionURL: companionURL, metadata: metadata)
    }

    public func clearRecentSlides() {
        RecentSlidesStore.shared.clear()
    }
}
