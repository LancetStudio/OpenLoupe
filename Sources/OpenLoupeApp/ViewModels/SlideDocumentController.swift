#if os(macOS)
import AppKit
#endif
import CoreGraphics
import Foundation
import Observation
import OpenLoupeCore
import simd

public struct RecentSlideEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: String { path }
    public let title: String
    public let path: String
    public let formatLabel: String
    public let bookmarkData: Data?
    public let companionBookmarkData: Data?
    public let lastOpenedAt: Date
}

private enum SlideStorage {
    #if os(iOS)
    static let create: URL.BookmarkCreationOptions = .minimalBookmark
    static let resolve: URL.BookmarkResolutionOptions = .withoutUI
    static let cacheBytes = 64 * 1024 * 1024
    #else
    static let create: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
    static let resolve: URL.BookmarkResolutionOptions = [.withSecurityScope]
    static let cacheBytes = 512 * 1024 * 1024
    #endif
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
            options: SlideStorage.create,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let cbm = try? companionURL?.bookmarkData(
            options: SlideStorage.create,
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
    public private(set) var tileCache = TileCache(maxBytes: SlideStorage.cacheBytes)
    public var channelSettings: [ChannelDisplaySetting] = []
    public private(set) var brightfieldSettings: BrightfieldDisplaySetting = .default
    public var viewport = SlideViewportState()
    /// Scale-only observable mirror of `viewport.scale` so scale-only HUD leaves do not re-evaluate during 120 Hz panning.
    public private(set) var viewportScale: Double = 1.0
    public var canvasPointSize: CGSize = .zero
    #if os(macOS)
    public private(set) var backingScaleFactor: Double = max(1.0, Double(NSScreen.main?.backingScaleFactor ?? 2.0))
    #else
    public private(set) var backingScaleFactor: Double = 1
    struct FolderRequest: Identifiable {
        let id: UInt64
        let file: URL
        let expectedName: String
        let mismatch: Bool
    }
    var folderRequest: FolderRequest?
    #endif
    public var isGPUViewportBudgetConstrained: Bool = false

    public private(set) var overviewImage: CGImage?
    public private(set) var rawBrightfieldOverviewImage: CGImage?
    public private(set) var overviewLoadFailed = false
    public private(set) var associatedImages: [AssociatedImageKind: CGImage] = [:]
    public private(set) var isLoading = false
    public private(set) var isComputingAutoContrast = false
    public enum LocalizedDisplayContent: Sendable {
        case key(String)
        case format(String, [String])
        case error(any Error)
        case literal(String)

        @MainActor
        public func resolved(using languageStore: AppLanguageStore = .shared) -> String {
            _ = languageStore.language
            switch self {
            case .key(let key):
                return languageStore.string(key)
            case .format(let key, let args):
                let template = languageStore.string(key)
                return String(
                    format: template,
                    locale: languageStore.effectiveLocale,
                    arguments: args.map { $0 as CVarArg }
                )
            case .error(let error):
                return error.localizedDescription
            case .literal(let text):
                return text
            }
        }
    }

    private var errorTitleContent: LocalizedDisplayContent?
    private var errorMessageContent: LocalizedDisplayContent?
    private var tileDecodeErrorContent: LocalizedDisplayContent?

    public var errorTitle: String? {
        get { errorTitleContent?.resolved() }
        set { errorTitleContent = newValue.map(LocalizedDisplayContent.literal) }
    }
    public var errorMessage: String? {
        get { errorMessageContent?.resolved() }
        set { errorMessageContent = newValue.map(LocalizedDisplayContent.literal) }
    }
    public var tileDecodeError: String? {
        tileDecodeErrorContent?.resolved()
    }
    public private(set) var tileDecodeRetryTick: UInt64 = 0

    public func presentError(titleKey: String? = nil, messageKey: String) {
        errorTitleContent = titleKey.map(LocalizedDisplayContent.key)
        errorMessageContent = .key(messageKey)
    }

    public func presentError(titleKey: String? = nil, formatKey: String, arguments: [String]) {
        errorTitleContent = titleKey.map(LocalizedDisplayContent.key)
        errorMessageContent = .format(formatKey, arguments)
    }

    public func presentError(titleKey: String? = nil, error: any Error) {
        errorTitleContent = titleKey.map(LocalizedDisplayContent.key)
        errorMessageContent = .error(error)
    }

    public var showInspector = true
    public var showMinimap = true
    public var showHUD = true
    #if os(iOS)
    public var showExportSheet = false
    public var isExportCommitting = false
    #endif
    public var showAccessEndedBanner = false
    public var inspectorTab: InspectorTab = .channels
    public let capture = SlideCaptureController()
    public let windowID = UUID()

    public var recentSlides: [RecentSlideEntry] {
        RecentSlidesStore.shared.entries
    }
    /// Incremented whenever the active slide changes so Metal view discards old GPU textures.
    public private(set) var slideGeneration: UInt64 = 0
    /// Incremented when brightfield decoded-tile inputs change (e.g. toggling embedded ICC profile) without changing slides.
    public private(set) var brightfieldTileGeneration: UInt64 = 0
    /// Incremented when floating controls finish text editing so macOS restores keyboard focus to the canvas.
    public private(set) var canvasFocusRequestTick: UInt64 = 0
    /// Currently soloed channel ID, if any (observable so UI & VoiceOver reflect solo state).
    public private(set) var soloedChannelID: Int?

    public func focusCanvas() {
        canvasFocusRequestTick &+= 1
    }

    public enum InspectorTab: String, CaseIterable, Identifiable {
        case channels
        case info
        public var id: String { rawValue }
    }

    @ObservationIgnored public weak var undoManager: UndoManager?
    @ObservationIgnored public private(set) var activeOpenRequestID: UInt64 = 0
    @ObservationIgnored private(set) var isFittedToWindow = false
    @ObservationIgnored private var isWindowClosing = false
    @ObservationIgnored private var openIntentSerial: UInt64 = 0
    @ObservationIgnored private var pendingAccessOpenTask: Task<Void, Never>?
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var overviewTask: Task<Void, Never>?
    @ObservationIgnored private var associatedImagesTask: Task<Void, Never>?
    @ObservationIgnored private var autoContrastTask: Task<Void, Never>?
    @ObservationIgnored private var activeAutoContrastRequestID: UInt64 = 0
    @ObservationIgnored private var soloBackupVisibility: [Int: Bool]?
    @ObservationIgnored private var awaitingInitialAutoFit = false
    @ObservationIgnored private var autoFitSettleGeneration: UInt64?
    @ObservationIgnored private var autoFitSettleID: UInt64 = 0
    @ObservationIgnored private var autoFitSettleTask: Task<Void, Never>?
    @ObservationIgnored private var canvasRenderHook: (() -> Void)?
    @ObservationIgnored private var pendingCoalescedUndo: PendingCoalescedChannelUndo?
    @ObservationIgnored private var activeSliderDrag: ActiveChannelSliderDrag?
    @ObservationIgnored private var channelNameKey: String?
    @ObservationIgnored private var pendingSecurityScopedTokens: [(requestID: UInt64?, intentID: UInt64, isCompanion: Bool, token: SecurityScopedToken)] = []
    private static let customChannelNamesDefaultsKey = "OpenLoupe.CustomChannelNames.v1"

    public enum BrightfieldAdjustmentParameter: Equatable, Sendable {
        case brightness
        case contrast
        case gamma
        case saturation
    }

    private enum ActiveChannelSliderDrag {
        case levels(channelID: Int, initialMin: Float, initialMax: Float, generation: UInt64)
        case gamma(channelID: Int, initialGamma: Float, generation: UInt64)
        case brightfield(parameter: BrightfieldAdjustmentParameter, initial: BrightfieldDisplaySetting, generation: UInt64)
    }

    private struct ChannelLevelDelta: Equatable {
        let id: Int
        let minLevel: Float
        let maxLevel: Float
    }

    private struct ChannelDisplayValues: Equatable {
        let color: SIMD3<Float>
        let isVisible: Bool
        let minLevel: Float
        let maxLevel: Float
        let gamma: Float
    }

    private struct ChannelVisibilityState: Equatable {
        let visibilityByID: [Int: Bool]
        let soloedChannelID: Int?
        let soloBackupVisibility: [Int: Bool]?
    }

    private struct ChannelResetDisplaySnapshot: Equatable {
        let valuesByID: [Int: ChannelDisplayValues]
        let soloedChannelID: Int?
        let soloBackupVisibility: [Int: Bool]?
    }

    private enum PendingCoalescedChannelUndo {
        case color(channelID: Int, initialColor: SIMD3<Float>, generation: UInt64, task: Task<Void, Never>)
        case levels(channelID: Int, initialMin: Float, initialMax: Float, generation: UInt64, task: Task<Void, Never>)
        case gamma(channelID: Int, initialGamma: Float, generation: UInt64, task: Task<Void, Never>)
        case brightfield(parameter: BrightfieldAdjustmentParameter, initial: BrightfieldDisplaySetting, generation: UInt64, task: Task<Void, Never>)

        var task: Task<Void, Never> {
            switch self {
            case .color(_, _, _, let t), .levels(_, _, _, _, let t), .gamma(_, _, _, let t), .brightfield(_, _, _, let t):
                return t
            }
        }
    }

    public init() {
        capture.attach(to: self)
    }

    public func attachCanvasRenderHook(_ hook: @escaping () -> Void) {
        self.canvasRenderHook = hook
    }

    public var isMinimapVisible: Bool {
        showHUD && showMinimap
    }

    public func toggleMinimap() {
        if !showHUD {
            showHUD = true
            showMinimap = true
        } else {
            showMinimap.toggle()
        }
    }

    public func setMinimapVisible(_ visible: Bool) {
        if visible {
            showHUD = true
            showMinimap = true
        } else {
            showMinimap = false
        }
    }

    public func cancelAutoFit() {
        awaitingInitialAutoFit = false
        autoFitSettleGeneration = nil
        autoFitSettleID &+= 1
        autoFitSettleTask?.cancel()
        autoFitSettleTask = nil
    }

    private func startAutoFitSettleWindow(for generation: UInt64) {
        autoFitSettleGeneration = generation
        autoFitSettleID &+= 1
        let token = autoFitSettleID
        autoFitSettleTask?.cancel()
        autoFitSettleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled, self.autoFitSettleID == token else { return }
            self.autoFitSettleGeneration = nil
            self.autoFitSettleTask = nil
        }
    }

    public func updateCanvasSize(_ newSize: CGSize) {
        guard newSize.width > 10 && newSize.height > 10 && newSize != canvasPointSize else { return }
        canvasPointSize = newSize
        guard metadata != nil else { return }
        let initial = awaitingInitialAutoFit
        // Resize a fitted view with the inspector/window. Never override manual navigation.
        guard initial || autoFitSettleGeneration == slideGeneration || isFittedToWindow else { return }
        awaitingInitialAutoFit = false
        fitToWindow(cancelPendingAutoFit: false)
        capture.handleSlideViewportAutoFitted()
        if initial { startAutoFitSettleWindow(for: slideGeneration) }
    }

    public func updateBackingScaleFactor(_ newScale: Double) {
        guard newScale.isFinite, newScale >= 1.0, abs(newScale - backingScaleFactor) > 0.01 else { return }
        backingScaleFactor = newScale
        guard metadata != nil else { return }
        if isFittedToWindow {
            fitToWindow(cancelPendingAutoFit: false)
        } else {
            let bounds = scaleBounds
            let clamped = min(max(viewport.scale, bounds.min), bounds.max)
            if abs(clamped - viewport.scale) > 1e-9 {
                viewport.scale = clamped
                viewportScale = clamped
                clampViewportCenter()
                requestRender()
            }
        }
    }

    public func allocateOpenRequestID() -> UInt64 {
        activeOpenRequestID &+= 1
        return activeOpenRequestID
    }

    public func allocateDropAttemptID() -> UInt64 {
        openIntentSerial &+= 1
        return openIntentSerial
    }

    public func openDroppedSlide(at url: URL, dropAttemptID: UInt64) {
        guard !isWindowClosing, dropAttemptID == openIntentSerial else { return }
        openSlide(at: url)
    }

    /// Idempotent window-close cleanup canceling all cancellable background work while preserving
    /// any already-committed atomic Save As disk write.
    public func handleWindowWillClose() {
        guard !isWindowClosing else { return }
        isWindowClosing = true
        openIntentSerial &+= 1
        activeOpenRequestID &+= 1
        pendingAccessOpenTask?.cancel()
        pendingAccessOpenTask = nil
        openTask?.cancel()
        openTask = nil
        overviewTask?.cancel()
        overviewTask = nil
        associatedImagesTask?.cancel()
        associatedImagesTask = nil
        cancelActiveAutoContrast()
        cancelAutoFit()
        discardPendingCoalescedUndo()
        undoManager?.removeAllActions(withTarget: self)
        isLoading = false
        #if os(iOS)
        showExportSheet = false
        #endif
        showAccessEndedBanner = false
        isGPUViewportBudgetConstrained = false
        releasePendingSecurityScopedTokens()
        capture.handleWindowWillClose()
        let oldCache = tileCache
        tileCache = TileCache(maxBytes: 64 * 1024 * 1024)
        Task { await oldCache.removeAll() }
    }

    public func handleAccessRevoked() {
        let keepOfferPendingTokens = PurchaseManager.shared.isShowingMainWindowOffer(for: windowID)
            && !isLoading
            && pendingAccessOpenTask == nil
        pendingAccessOpenTask?.cancel()
        pendingAccessOpenTask = nil
        #if os(iOS)
        if let pendingFolder = folderRequest {
            folderRequest = nil
            if activeOpenRequestID == pendingFolder.id {
                activeOpenRequestID &+= 1
            }
            releasePendingSecurityScopedTokens(forRequestID: pendingFolder.id)
        }
        #endif
        if isLoading {
            activeOpenRequestID &+= 1
            openTask?.cancel()
            openTask = nil
            isLoading = false
        }
        if !keepOfferPendingTokens {
            if pendingSecurityScopedTokens.contains(where: { $0.requestID == activeOpenRequestID }) {
                activeOpenRequestID &+= 1
            }
            releasePendingSecurityScopedTokens()
        }
        capture.handleAccessRevoked()
        #if os(iOS)
        if !isExportCommitting {
            showExportSheet = false
        }
        #endif
        if metadata != nil {
            showAccessEndedBanner = true
        }
    }

    #if os(iOS)
    public func requestExportSheet() {
        guard metadata != nil, !isLoading else { return }
        #if OPENLOUPE_APPSTORE
        guard PurchaseManager.shared.requireFullAccess(
            in: .mainWindowOwner(windowID),
            onUnlocked: { [weak self] in
                guard let self, self.metadata != nil, !self.isLoading else { return }
                self.showAccessEndedBanner = false
                self.presentValidatedExportSheet()
            }
        ) else {
            return
        }
        #endif
        presentValidatedExportSheet()
    }

    private func presentValidatedExportSheet() {
        if capture.isOverlayActive, capture.mode == .fixedSize {
            guard capture.commitAllFixedDimensionDrafts(), capture.resolvedTargetSpec() != nil else { return }
        }
        showExportSheet = true
    }
    #endif

    private nonisolated static func runCancellableDetached<T: Sendable>(
        priority: TaskPriority,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let detached = Task.detached(priority: priority) {
            try await operation()
        }
        return try await withTaskCancellationHandler {
            try await detached.value
        } onCancel: {
            detached.cancel()
        }
    }

    // MARK: - Open & Sandbox Companion Folder Grant

    #if os(macOS)
    public func openPanelForFile() {
        guard !isWindowClosing else { return }
        openIntentSerial &+= 1
        #if OPENLOUPE_APPSTORE
        let intentID = openIntentSerial
        let purchase = PurchaseManager.shared
        if !purchase.isAccessResolved {
            pendingAccessOpenTask?.cancel()
            pendingAccessOpenTask = Task { @MainActor [weak self] in
                await purchase.ensureAccessResolved()
                guard let self, !Task.isCancelled, !self.isWindowClosing, intentID == self.openIntentSerial else { return }
                self.pendingAccessOpenTask = nil
                guard purchase.requireFullAccess(
                    in: .mainWindowOwner(self.windowID),
                    onUnlocked: { [weak self] in
                        guard let self, intentID == self.openIntentSerial else { return }
                        self.showAccessEndedBanner = false
                        self.presentOpenPanelForFile()
                    }
                ) else { return }
                self.presentOpenPanelForFile()
            }
            return
        }
        guard purchase.requireFullAccess(
            in: .mainWindowOwner(windowID),
            onUnlocked: { [weak self] in
                guard let self, intentID == self.openIntentSerial else { return }
                self.showAccessEndedBanner = false
                self.presentOpenPanelForFile()
            }
        ) else {
            return
        }
        #endif
        presentOpenPanelForFile()
    }

    private func presentOpenPanelForFile() {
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
        guard !isWindowClosing else { return }
        openIntentSerial &+= 1
        #if OPENLOUPE_APPSTORE
        let intentID = openIntentSerial
        let purchase = PurchaseManager.shared
        if !purchase.isAccessResolved {
            pendingAccessOpenTask?.cancel()
            pendingAccessOpenTask = Task { @MainActor [weak self] in
                await purchase.ensureAccessResolved()
                guard let self, !Task.isCancelled, !self.isWindowClosing, intentID == self.openIntentSerial else { return }
                self.pendingAccessOpenTask = nil
                guard purchase.requireFullAccess(
                    in: .mainWindowOwner(self.windowID),
                    onUnlocked: { [weak self] in
                        guard let self, intentID == self.openIntentSerial else { return }
                        self.showAccessEndedBanner = false
                        self.presentOpenPanelForFolder()
                    }
                ) else { return }
                self.presentOpenPanelForFolder()
            }
            return
        }
        guard purchase.requireFullAccess(
            in: .mainWindowOwner(windowID),
            onUnlocked: { [weak self] in
                guard let self, intentID == self.openIntentSerial else { return }
                self.showAccessEndedBanner = false
                self.presentOpenPanelForFolder()
            }
        ) else {
            return
        }
        #endif
        presentOpenPanelForFolder()
    }

    private func presentOpenPanelForFolder() {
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

    #endif

    public func reportTileDecodeError(_ message: String, generation: UInt64) {
        guard generation == slideGeneration, tileDecodeErrorContent == nil else { return }
        tileDecodeErrorContent = .literal(message)
    }

    public func reportTileDecodeError(_ error: any Error, generation: UInt64) {
        guard generation == slideGeneration, tileDecodeErrorContent == nil else { return }
        tileDecodeErrorContent = .error(error)
    }

    public func retryTileDecoding() {
        tileDecodeErrorContent = nil
        tileDecodeRetryTick &+= 1
        let needsOverview = overviewImage == nil
            || (metadata?.colorMode == .brightfieldRGB && rawBrightfieldOverviewImage == nil)
        if needsOverview, let reader {
            overviewLoadFailed = false
            loadOverview(for: reader, generation: slideGeneration)
        }
        requestRender()
    }

    public func panByViewportFraction(dx: Double, dy: Double) {
        guard metadata != nil, canvasPointSize.width > 10, canvasPointSize.height > 10 else { return }
        pan(deltaViewPoints: CGSize(width: canvasPointSize.width * dx, height: canvasPointSize.height * dy))
    }

    private func releasePendingSecurityScopedTokens(
        forRequestID requestID: UInt64? = nil,
        onlyCompanion: Bool = false
    ) {
        if let requestID {
            var remaining: [(requestID: UInt64?, intentID: UInt64, isCompanion: Bool, token: SecurityScopedToken)] = []
            for entry in pendingSecurityScopedTokens {
                let matches = (entry.requestID == requestID) && (!onlyCompanion || entry.isCompanion)
                if matches {
                    entry.token.release()
                } else {
                    remaining.append(entry)
                }
            }
            pendingSecurityScopedTokens = remaining
        } else {
            for entry in pendingSecurityScopedTokens {
                entry.token.release()
            }
            pendingSecurityScopedTokens.removeAll()
        }
    }

    private func releaseUnboundSecurityScopedTokens(forIntentID intentID: UInt64? = nil) {
        var remaining: [(requestID: UInt64?, intentID: UInt64, isCompanion: Bool, token: SecurityScopedToken)] = []
        for entry in pendingSecurityScopedTokens {
            let matchesUnbound = entry.requestID == nil && (intentID == nil || entry.intentID == intentID)
            if matchesUnbound {
                entry.token.release()
            } else {
                remaining.append(entry)
            }
        }
        pendingSecurityScopedTokens = remaining
    }

    public func releasePendingAccessTokensIfNeeded() {
        #if os(iOS)
        if let pendingFolder = folderRequest {
            folderRequest = nil
            if activeOpenRequestID == pendingFolder.id {
                activeOpenRequestID &+= 1
            }
        }
        #endif
        if pendingSecurityScopedTokens.contains(where: { $0.requestID == activeOpenRequestID }) {
            activeOpenRequestID &+= 1
        }
        releasePendingSecurityScopedTokens()
    }

    private func retagPendingSecurityScopedTokens(forRequestID requestID: UInt64?, toIntentID intentID: UInt64) {
        for i in pendingSecurityScopedTokens.indices where pendingSecurityScopedTokens[i].requestID == requestID {
            pendingSecurityScopedTokens[i].intentID = intentID
        }
    }

    private func releasePendingTokensForAbortedOpen(requestID: UInt64?, intentID: UInt64) {
        if let requestID {
            if activeOpenRequestID == requestID {
                activeOpenRequestID &+= 1
            }
            releasePendingSecurityScopedTokens(forRequestID: requestID)
        }
        releaseUnboundSecurityScopedTokens(forIntentID: intentID)
    }

    private func bindUnboundPendingTokens(toRequestID requestID: UInt64) {
        for i in pendingSecurityScopedTokens.indices where pendingSecurityScopedTokens[i].requestID == nil {
            pendingSecurityScopedTokens[i].requestID = requestID
        }
    }

    #if os(iOS)
    func cancelPendingFolderRequest(requestID: UInt64) {
        if folderRequest?.id == requestID {
            folderRequest = nil
        }
        if activeOpenRequestID == requestID {
            activeOpenRequestID &+= 1
        }
        releasePendingSecurityScopedTokens(forRequestID: requestID)
    }
    #endif

    public func openSlide(
        at url: URL,
        companionDirectoryURL: URL? = nil,
        requestID: UInt64? = nil,
        acquiredToken: SecurityScopedToken? = nil,
        preservingPendingTokens: Bool = false
    ) {
        guard !isWindowClosing else {
            acquiredToken?.release()
            return
        }
        if let requestID, requestID != activeOpenRequestID {
            acquiredToken?.release()
            return
        }
        openIntentSerial &+= 1
        let currentIntent = openIntentSerial
        if requestID == nil && !preservingPendingTokens {
            releasePendingSecurityScopedTokens()
        }
        if preservingPendingTokens {
            retagPendingSecurityScopedTokens(forRequestID: requestID, toIntentID: currentIntent)
        }
        if let acquiredToken {
            pendingSecurityScopedTokens.append((
                requestID: requestID,
                intentID: currentIntent,
                isCompanion: companionDirectoryURL != nil,
                token: acquiredToken
            ))
        }

        #if os(iOS)
        folderRequest = nil
        #endif
        // Gate BEFORE cancelling active tasks or mutating any existing open slide state.
        #if OPENLOUPE_APPSTORE
        let intentID = openIntentSerial
        let purchase = PurchaseManager.shared
        if !purchase.isAccessResolved {
            let pendingURL = url
            let pendingCompanion = companionDirectoryURL
            let pendingRequestID = requestID
            pendingAccessOpenTask?.cancel()
            pendingAccessOpenTask = Task { @MainActor [weak self] in
                await purchase.ensureAccessResolved()
                guard let self, !Task.isCancelled, !self.isWindowClosing, intentID == self.openIntentSerial else {
                    self?.releasePendingTokensForAbortedOpen(requestID: pendingRequestID, intentID: intentID)
                    return
                }
                self.pendingAccessOpenTask = nil
                if let pendingRequestID, pendingRequestID != self.activeOpenRequestID {
                    self.releasePendingSecurityScopedTokens(forRequestID: pendingRequestID)
                    return
                }
                guard purchase.requireFullAccess(
                    in: .mainWindowOwner(self.windowID),
                    onUnlocked: { [weak self] in
                        guard let self, intentID == self.openIntentSerial else { return }
                        self.showAccessEndedBanner = false
                        self.openSlide(
                            at: pendingURL,
                            companionDirectoryURL: pendingCompanion,
                            requestID: pendingRequestID,
                            preservingPendingTokens: true
                        )
                    }
                ) else {
                    if !purchase.isShowingMainWindowOffer(for: self.windowID) {
                        self.releasePendingTokensForAbortedOpen(requestID: pendingRequestID, intentID: intentID)
                    }
                    return
                }
                self.openSlide(
                    at: pendingURL,
                    companionDirectoryURL: pendingCompanion,
                    requestID: pendingRequestID,
                    preservingPendingTokens: true
                )
            }
            return
        }
        guard purchase.requireFullAccess(
            in: .mainWindowOwner(windowID),
            onUnlocked: { [weak self] in
                guard let self, intentID == self.openIntentSerial else { return }
                self.showAccessEndedBanner = false
                self.openSlide(
                    at: url,
                    companionDirectoryURL: companionDirectoryURL,
                    requestID: requestID,
                    preservingPendingTokens: true
                )
            }
        ) else {
            if !purchase.isShowingMainWindowOffer(for: windowID) {
                releasePendingTokensForAbortedOpen(requestID: requestID, intentID: intentID)
            }
            return
        }
        #endif

        let effectiveRequestID: UInt64
        if let requestID {
            guard requestID == activeOpenRequestID else {
                releasePendingSecurityScopedTokens(forRequestID: requestID)
                return
            }
            effectiveRequestID = requestID
        } else {
            activeOpenRequestID &+= 1
            effectiveRequestID = activeOpenRequestID
        }
        bindUnboundPendingTokens(toRequestID: effectiveRequestID)

        pendingAccessOpenTask?.cancel()
        pendingAccessOpenTask = nil
        showAccessEndedBanner = false
        openTask?.cancel()
        cancelActiveAutoContrast()
        errorTitle = nil
        errorMessage = nil
        isLoading = true

        let targetURL = url
        let companionURL = companionDirectoryURL

        openTask = Task {
            do {
                let (openedReader, nameKey) = try await Self.runCancellableDetached(priority: .userInitiated) {
                    let reader = try OpenLoupeLoader.open(url: targetURL, companionDirectoryURL: companionURL)
                    return (reader, Self.channelNameKey(for: reader.metadata))
                }

                guard !Task.isCancelled, !self.isWindowClosing, effectiveRequestID == self.activeOpenRequestID else {
                    self.releasePendingSecurityScopedTokens(forRequestID: effectiveRequestID)
                    return
                }
                #if OPENLOUPE_APPSTORE
                guard PurchaseManager.shared.checkAccessNow() else {
                    self.isLoading = false
                    weak let weakController = self
                    PurchaseManager.shared.presentOffer(
                        in: .mainWindowOwner(self.windowID),
                        onUnlocked: {
                            guard let weakController,
                                  effectiveRequestID == weakController.activeOpenRequestID,
                                  currentIntent == weakController.openIntentSerial else { return }
                            weakController.showAccessEndedBanner = false
                            weakController.openSlide(
                                at: targetURL,
                                companionDirectoryURL: companionURL,
                                requestID: effectiveRequestID,
                                preservingPendingTokens: true
                            )
                        }
                    )
                    if !PurchaseManager.shared.isShowingMainWindowOffer(for: self.windowID) {
                        if self.activeOpenRequestID == effectiveRequestID {
                            self.activeOpenRequestID &+= 1
                        }
                        self.releasePendingSecurityScopedTokens(forRequestID: effectiveRequestID)
                    }
                    return
                }
                #endif
                self.overviewTask?.cancel()
                self.associatedImagesTask?.cancel()
                self.cancelActiveAutoContrast()
                self.discardPendingCoalescedUndo()
                self.undoManager?.removeAllActions(withTarget: self)

                let oldCache = self.tileCache
                self.tileCache = TileCache(maxBytes: SlideStorage.cacheBytes)
                Task { await oldCache.removeAll() }

                let nextShowInspector = (openedReader.metadata.colorMode == .fluorescenceMultiChannel)
                let inspectorWillResizeCanvas = (self.metadata == nil) || (self.showInspector != nextShowInspector)

                var nextSettings = ChannelDisplaySetting.defaultSettings(for: openedReader.metadata.channels)
                self.channelNameKey = nameKey
                self.applySavedCustomChannelNames(to: &nextSettings, slideKey: nameKey,
                                                  legacyPath: openedReader.metadata.sourceURL.standardizedFileURL.path)

                self.reader = openedReader
                self.metadata = openedReader.metadata
                self.channelSettings = nextSettings
                self.brightfieldSettings = .default
                self.soloBackupVisibility = nil
                self.soloedChannelID = nil
                self.overviewImage = nil
                self.rawBrightfieldOverviewImage = nil
                self.overviewLoadFailed = false
                self.tileDecodeErrorContent = nil
                self.associatedImages = [:]
                self.isGPUViewportBudgetConstrained = false
                self.isFittedToWindow = false
                self.slideGeneration &+= 1
                self.brightfieldTileGeneration &+= 1
                self.inspectorTab = .channels
                self.showInspector = nextShowInspector
                #if os(iOS)
                self.showHUD = true
                #endif
                self.isLoading = false
                self.releasePendingSecurityScopedTokens(forRequestID: effectiveRequestID)
                self.cancelAutoFit()
                self.capture.handleSlideOpened()

                if self.canvasPointSize.width > 10 && self.canvasPointSize.height > 10 {
                    self.fitToWindow(cancelPendingAutoFit: false)
                    self.capture.handleSlideViewportAutoFitted()
                    if inspectorWillResizeCanvas {
                        self.startAutoFitSettleWindow(for: self.slideGeneration)
                    }
                } else {
                    self.awaitingInitialAutoFit = true
                }

                self.recordRecentSlide(
                    url: targetURL,
                    companionURL: companionURL,
                    metadata: openedReader.metadata
                )
                self.loadOverview(for: openedReader, generation: self.slideGeneration)
                self.loadAssociatedImages(for: openedReader, generation: self.slideGeneration)
            } catch SlideError.companionDirectoryAccessRequired(let expectedDirURL) {
                guard !Task.isCancelled, !self.isWindowClosing, effectiveRequestID == self.activeOpenRequestID else {
                    self.releasePendingSecurityScopedTokens(forRequestID: effectiveRequestID)
                    return
                }
                self.isLoading = false
                self.promptForMRXSCompanionFolder(
                    mrxsURL: targetURL,
                    expectedDirectoryURL: expectedDirURL,
                    requestID: effectiveRequestID,
                    mismatchSelectedDirectoryURL: nil
                )
            } catch SlideError.companionDirectoryMismatch(let expectedDirURL, let selectedDirURL) {
                guard !Task.isCancelled, !self.isWindowClosing, effectiveRequestID == self.activeOpenRequestID else {
                    self.releasePendingSecurityScopedTokens(forRequestID: effectiveRequestID)
                    return
                }
                self.releasePendingSecurityScopedTokens(forRequestID: effectiveRequestID, onlyCompanion: true)
                self.isLoading = false
                self.promptForMRXSCompanionFolder(
                    mrxsURL: targetURL,
                    expectedDirectoryURL: expectedDirURL,
                    requestID: effectiveRequestID,
                    mismatchSelectedDirectoryURL: selectedDirURL
                )
            } catch {
                guard !Task.isCancelled, !self.isWindowClosing, effectiveRequestID == self.activeOpenRequestID else {
                    self.releasePendingSecurityScopedTokens(forRequestID: effectiveRequestID)
                    return
                }
                self.isLoading = false
                self.releasePendingSecurityScopedTokens(forRequestID: effectiveRequestID)
                self.presentError(titleKey: "Unable to Open Slide", error: error)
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
                options: SlideStorage.resolve,
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
        }
        if let cbm = entry.companionBookmarkData {
            var stale = false
            resolvedCompanion = try? URL(
                resolvingBookmarkData: cbm,
                options: SlideStorage.resolve,
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
        }
        let finalURL = resolvedMain ?? URL(fileURLWithPath: entry.path)
        openSlide(at: finalURL, companionDirectoryURL: resolvedCompanion)
    }

    func cancelOpening() {
        guard isLoading else { return }
        let cancelledRequestID = activeOpenRequestID
        activeOpenRequestID &+= 1
        openIntentSerial &+= 1
        openTask?.cancel()
        openTask = nil
        isLoading = false
        releasePendingSecurityScopedTokens(forRequestID: cancelledRequestID)
        releasePendingSecurityScopedTokens()
    }

    public func closeSlide() {
        #if os(iOS)
        folderRequest = nil
        #endif
        openIntentSerial &+= 1
        activeOpenRequestID &+= 1
        pendingAccessOpenTask?.cancel()
        pendingAccessOpenTask = nil
        openTask?.cancel()
        overviewTask?.cancel()
        associatedImagesTask?.cancel()
        cancelActiveAutoContrast()
        discardPendingCoalescedUndo()
        undoManager?.removeAllActions(withTarget: self)
        isLoading = false
        isFittedToWindow = false
        isGPUViewportBudgetConstrained = false
        cancelAutoFit()
        #if os(iOS)
        showExportSheet = false
        #endif
        showAccessEndedBanner = false
        capture.handleSlideClosed()
        canvasPointSize = .zero
        viewport = SlideViewportState()
        viewportScale = 1.0
        reader = nil
        metadata = nil
        channelSettings = []
        brightfieldSettings = .default
        channelNameKey = nil
        soloBackupVisibility = nil
        soloedChannelID = nil
        overviewImage = nil
        rawBrightfieldOverviewImage = nil
        overviewLoadFailed = false
        tileDecodeErrorContent = nil
        associatedImages = [:]
        errorTitle = nil
        errorMessage = nil
        releasePendingSecurityScopedTokens()
        let oldCache = self.tileCache
        self.tileCache = TileCache(maxBytes: SlideStorage.cacheBytes)
        slideGeneration &+= 1
        brightfieldTileGeneration &+= 1
        requestRender()
        Task { await oldCache.removeAll() }
    }

    private func promptForMRXSCompanionFolder(
        mrxsURL: URL,
        expectedDirectoryURL: URL,
        requestID: UInt64,
        mismatchSelectedDirectoryURL: URL?
    ) {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.title = OpenLoupeLocalization.string("Grant Access to MRXS Data Folder")
        if let mismatchSelectedDirectoryURL {
            panel.message = OpenLoupeLocalization.format(
                "Selected folder '%@' does not match the expected MRXS data folder '%@'. Please choose '%@' or its parent folder.",
                mismatchSelectedDirectoryURL.lastPathComponent,
                expectedDirectoryURL.lastPathComponent,
                expectedDirectoryURL.lastPathComponent
            )
        } else {
            panel.message = OpenLoupeLocalization.format(
                "Allow OpenLoupe to read the companion data folder '%@' so this MRXS slide can be opened.",
                expectedDirectoryURL.lastPathComponent
            )
        }
        panel.prompt = OpenLoupeLocalization.string("Grant Folder Access")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = expectedDirectoryURL.deletingLastPathComponent()

        if panel.runModal() == .OK, let grantedDir = panel.url {
            guard requestID == activeOpenRequestID, !isWindowClosing else { return }
            openSlide(at: mrxsURL, companionDirectoryURL: grantedDir, requestID: requestID)
        } else {
            releasePendingSecurityScopedTokens(forRequestID: requestID)
            guard requestID == activeOpenRequestID, !isWindowClosing else { return }
            presentError(
                formatKey: "Folder access cancelled. You can also drag the '%@' folder directly into OpenLoupe.",
                arguments: [expectedDirectoryURL.lastPathComponent]
            )
        }
        #else
        folderRequest = FolderRequest(id: requestID, file: mrxsURL, expectedName: expectedDirectoryURL.lastPathComponent,
                                      mismatch: mismatchSelectedDirectoryURL != nil)
        #endif
    }

    // MARK: - Viewport Controls

    public static let defaultMagnificationPresets: [Double] = SlideMagnification.defaultPresets
    public static let zoomInStepFactor: Double = 1.5
    public static let zoomOutStepFactor: Double = 1.0 / 1.5

    public func zoomIn() {
        zoom(by: Self.zoomInStepFactor)
    }

    public func zoomOut() {
        zoom(by: Self.zoomOutStepFactor)
    }

    public var scaleBounds: (min: Double, max: Double) {
        guard let meta = metadata else { return (0.002, 25.0) }
        let effectiveW = canvasPointSize.width > 10 ? Double(canvasPointSize.width) : 1200.0
        let effectiveH = canvasPointSize.height > 10 ? Double(canvasPointSize.height) : 800.0
        let minScale = min(0.002, (min(effectiveW, effectiveH) * 0.25) / Double(max(1, max(meta.baseWidth, meta.baseHeight))))
        let maxScale = 25.0 / max(1.0, backingScaleFactor)
        return (minScale, maxScale)
    }

    public func fitToWindow(cancelPendingAutoFit: Bool = true) {
        guard let meta = metadata else { return }
        if cancelPendingAutoFit {
            cancelAutoFit()
        }
        #if os(macOS)
        let viewW = max(200.0, Double(canvasPointSize.width))
        let viewH = max(200.0, Double(canvasPointSize.height))
        #else
        let viewW = max(1.0, Double(canvasPointSize.width))
        let viewH = max(1.0, Double(canvasPointSize.height))
        #endif
        let padFactor = 0.94
        let scaleX = (viewW * padFactor) / Double(meta.baseWidth)
        let scaleY = (viewH * padFactor) / Double(meta.baseHeight)
        let nextScale = min(scaleBounds.max, max(1e-5, min(scaleX, scaleY)))
        isFittedToWindow = true
        viewport = SlideViewportState(
            centerX: Double(meta.baseWidth) * 0.5,
            centerY: Double(meta.baseHeight) * 0.5,
            scale: nextScale
        )
        viewportScale = nextScale
        requestRender()
    }

    /// Atomically commits a pre-validated viewport center & scale without rollback side effects.
    public func applyPlannedViewport(centerL0: CGPoint, scale: Double) {
        guard metadata != nil, scale.isFinite, scale > 0 else { return }
        let bounds = scaleBounds
        let clampedScale = min(max(scale, bounds.min), bounds.max)
        isFittedToWindow = false
        cancelAutoFit()
        viewport.centerX = Double(centerL0.x)
        viewport.centerY = Double(centerL0.y)
        viewport.scale = clampedScale
        viewportScale = clampedScale
        clampViewportCenter()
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
        isFittedToWindow = false
        cancelAutoFit()
        viewport.centerX = Double(centerL0.x)
        viewport.centerY = Double(centerL0.y)
        viewport.scale = newScale
        viewportScale = newScale
        clampViewportCenter()
        requestRender()
        return abs(viewport.scale - proposedScale) / max(proposedScale, 1e-9) < 0.015
            && abs(viewport.centerX - Double(centerL0.x)) < 1.0
            && abs(viewport.centerY - Double(centerL0.y)) < 1.0
    }

    public func setScale(_ proposedScale: Double, anchorInView: CGPoint? = nil) {
        guard metadata != nil, proposedScale.isFinite, proposedScale > 0 else { return }
        isFittedToWindow = false
        cancelAutoFit()
        let oldScale = viewport.scale
        let bounds = scaleBounds
        let newScale = min(max(proposedScale, bounds.min), bounds.max)
        guard abs(newScale - oldScale) > 1e-9 else { return }

        if let anchor = anchorInView {
            let effectiveW = canvasPointSize.width > 10 ? Double(canvasPointSize.width) : 1200.0
            let effectiveH = canvasPointSize.height > 10 ? Double(canvasPointSize.height) : 800.0
            viewport = viewport.zoomed(scale: newScale, from: anchor, to: anchor,
                                       viewSize: CGSize(width: effectiveW, height: effectiveH))
        } else {
            viewport.scale = newScale
        }
        viewportScale = newScale
        clampViewportCenter()
        requestRender()
    }

    #if os(iOS)
    func pinch(by factor: Double, from previous: CGPoint, to current: CGPoint) {
        guard metadata != nil, factor.isFinite, factor > 0 else { return }
        let scale = min(max(viewport.scale * factor, scaleBounds.min), scaleBounds.max)
        let next = viewport.zoomed(scale: scale, from: previous, to: current, viewSize: canvasPointSize)
        applyPlannedViewport(centerL0: CGPoint(x: next.centerX, y: next.centerY), scale: next.scale)
    }
    #endif

    /// Physical display pixels per Level-0 slide pixel (`1.0` = razor-sharp native 1:1 on Retina and 1× displays).
    /// Reads scale-only `viewportScale` so scale-only HUD badges do not re-evaluate on 120 Hz panning.
    public var physicalPixelsPerLevel0: Double {
        viewportScale * max(1.0, backingScaleFactor)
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
        isFittedToWindow = false
        cancelAutoFit()
        let s = max(viewport.scale, 1e-6)
        viewport.centerX -= Double(deltaViewPoints.width) / s
        viewport.centerY -= Double(deltaViewPoints.height) / s
        clampViewportCenter()
        requestRender()
    }

    public func jumpToNormalizedPoint(_ norm: CGPoint) {
        guard let meta = metadata else { return }
        isFittedToWindow = false
        cancelAutoFit()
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
        let screenMPP = mpp0 / max(viewportScale, 1e-6)
        let bar = SlideCompositor.niceScaleBar(micronsPerPixel: screenMPP, targetPixels: 130.0)
        return bar.pixels > 0 ? bar : nil
    }

    // MARK: - Fluorescence Channel Controls & Synchronous Undo/Redo

    public func isChannelSoloed(id: Int) -> Bool {
        soloedChannelID == id
    }

    private func cancelActiveAutoContrast() {
        activeAutoContrastRequestID &+= 1
        autoContrastTask?.cancel()
        autoContrastTask = nil
        isComputingAutoContrast = false
    }

    private func discardPendingCoalescedUndo() {
        pendingCoalescedUndo?.task.cancel()
        pendingCoalescedUndo = nil
        activeSliderDrag = nil
    }

    public func flushPendingChannelEdits() {
        flushPendingCoalescedUndo()
    }

    private func flushPendingCoalescedUndo() {
        if let drag = activeSliderDrag {
            activeSliderDrag = nil
            switch drag {
            case .levels(let channelID, let initialMin, let initialMax, let gen):
                if gen == slideGeneration,
                   let ch = channelSettings.first(where: { $0.id == channelID }),
                   abs(ch.minLevel - initialMin) > 1e-6 || abs(ch.maxLevel - initialMax) > 1e-6 {
                    let previous = [ChannelLevelDelta(id: channelID, minLevel: initialMin, maxLevel: initialMax)]
                    registerChannelLevelsUndo(
                        previousLevels: previous,
                        actionName: OpenLoupeLocalization.string("Adjust Channel Contrast"),
                        generation: gen
                    )
                }
            case .gamma(let channelID, let initialGamma, let gen):
                if gen == slideGeneration,
                   let ch = channelSettings.first(where: { $0.id == channelID }),
                   abs(ch.gamma - initialGamma) > 1e-6 {
                    registerChannelGammaUndo(id: channelID, previousGamma: initialGamma, generation: gen)
                }
            case .brightfield(_, let initial, let gen):
                if gen == slideGeneration, brightfieldSettings != initial {
                    registerBrightfieldUndo(
                        previous: initial,
                        actionName: OpenLoupeLocalization.string("Adjust Brightfield Display"),
                        generation: gen
                    )
                }
            }
        }
        guard let pending = pendingCoalescedUndo else { return }
        pendingCoalescedUndo = nil
        pending.task.cancel()
        switch pending {
        case .color(let channelID, let initialColor, let gen, _):
            guard gen == slideGeneration,
                  let current = channelSettings.first(where: { $0.id == channelID })?.color,
                  !colorsApproximatelyEqual(current, initialColor) else { return }
            registerChannelColorUndo(id: channelID, previousColor: initialColor, generation: gen)
        case .levels(let channelID, let initialMin, let initialMax, let gen, _):
            guard gen == slideGeneration,
                  let ch = channelSettings.first(where: { $0.id == channelID }),
                  abs(ch.minLevel - initialMin) > 1e-6 || abs(ch.maxLevel - initialMax) > 1e-6 else { return }
            let previous = [ChannelLevelDelta(id: channelID, minLevel: initialMin, maxLevel: initialMax)]
            registerChannelLevelsUndo(
                previousLevels: previous,
                actionName: OpenLoupeLocalization.string("Adjust Channel Contrast"),
                generation: gen
            )
        case .gamma(let channelID, let initialGamma, let gen, _):
            guard gen == slideGeneration,
                  let ch = channelSettings.first(where: { $0.id == channelID }),
                  abs(ch.gamma - initialGamma) > 1e-6 else { return }
            registerChannelGammaUndo(id: channelID, previousGamma: initialGamma, generation: gen)
        case .brightfield(_, let initial, let gen, _):
            guard gen == slideGeneration, brightfieldSettings != initial else { return }
            registerBrightfieldUndo(
                previous: initial,
                actionName: OpenLoupeLocalization.string("Adjust Brightfield Display"),
                generation: gen
            )
        }
    }

    private func colorsApproximatelyEqual(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Bool {
        abs(a.x - b.x) < 1e-4 && abs(a.y - b.y) < 1e-4 && abs(a.z - b.z) < 1e-4
    }

    private func currentVisibilityState() -> ChannelVisibilityState {
        var map: [Int: Bool] = [:]
        map.reserveCapacity(channelSettings.count)
        for ch in channelSettings {
            map[ch.id] = ch.isVisible
        }
        return ChannelVisibilityState(
            visibilityByID: map,
            soloedChannelID: soloedChannelID,
            soloBackupVisibility: soloBackupVisibility
        )
    }

    private func currentResetDisplaySnapshot() -> ChannelResetDisplaySnapshot {
        var map: [Int: ChannelDisplayValues] = [:]
        map.reserveCapacity(channelSettings.count)
        for ch in channelSettings {
            map[ch.id] = ChannelDisplayValues(
                color: ch.color,
                isVisible: ch.isVisible,
                minLevel: ch.minLevel,
                maxLevel: ch.maxLevel,
                gamma: ch.gamma
            )
        }
        return ChannelResetDisplaySnapshot(
            valuesByID: map,
            soloedChannelID: soloedChannelID,
            soloBackupVisibility: soloBackupVisibility
        )
    }

    private func registerSynchronousUndo(
        generation: UInt64,
        actionName: String,
        perform: @escaping @MainActor (SlideDocumentController) -> Void
    ) {
        undoManager?.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                guard target.slideGeneration == generation else { return }
                perform(target)
            }
        }
        undoManager?.setActionName(actionName)
    }

    private func applyChannelLevelsDelta(_ targetLevels: [ChannelLevelDelta], actionName: String) {
        flushPendingCoalescedUndo()
        cancelActiveAutoContrast()
        let gen = slideGeneration
        var previousLevels: [ChannelLevelDelta] = []
        previousLevels.reserveCapacity(targetLevels.count)

        for entry in targetLevels {
            guard let idx = channelSettings.firstIndex(where: { $0.id == entry.id }) else { continue }
            let oldMin = channelSettings[idx].minLevel
            let oldMax = channelSettings[idx].maxLevel
            if abs(oldMin - entry.minLevel) > 1e-6 || abs(oldMax - entry.maxLevel) > 1e-6 {
                previousLevels.append(ChannelLevelDelta(id: entry.id, minLevel: oldMin, maxLevel: oldMax))
                channelSettings[idx].minLevel = entry.minLevel
                channelSettings[idx].maxLevel = entry.maxLevel
            }
        }
        guard !previousLevels.isEmpty else { return }

        requestRender()
        refreshOverviewForCurrentChannels()
        registerChannelLevelsUndo(previousLevels: previousLevels, actionName: actionName, generation: gen)
    }

    private func registerChannelLevelsUndo(
        previousLevels: [ChannelLevelDelta],
        actionName: String,
        generation: UInt64
    ) {
        registerSynchronousUndo(generation: generation, actionName: actionName) { target in
            target.applyChannelLevelsDelta(previousLevels, actionName: actionName)
        }
    }

    private func applyChannelGamma(id: Int, gamma: Float, actionName: String) {
        flushPendingCoalescedUndo()
        guard let idx = channelSettings.firstIndex(where: { $0.id == id }) else { return }
        let oldGamma = channelSettings[idx].gamma
        guard abs(oldGamma - gamma) > 1e-6 else { return }
        let gen = slideGeneration
        channelSettings[idx].gamma = gamma
        requestRender()
        refreshOverviewForCurrentChannels()
        registerChannelGammaUndo(id: id, previousGamma: oldGamma, generation: gen)
    }

    private func registerChannelGammaUndo(id: Int, previousGamma: Float, generation: UInt64) {
        let actionName = OpenLoupeLocalization.string("Adjust Channel Gamma")
        registerSynchronousUndo(generation: generation, actionName: actionName) { target in
            target.applyChannelGamma(id: id, gamma: previousGamma, actionName: actionName)
        }
    }

    private func applyChannelColor(id: Int, color: SIMD3<Float>) {
        flushPendingCoalescedUndo()
        guard let idx = channelSettings.firstIndex(where: { $0.id == id }) else { return }
        let oldColor = channelSettings[idx].color
        guard !colorsApproximatelyEqual(oldColor, color) else { return }
        let gen = slideGeneration
        channelSettings[idx].color = color
        requestRender()
        refreshOverviewForCurrentChannels()
        registerChannelColorUndo(id: id, previousColor: oldColor, generation: gen)
    }

    private func registerChannelColorUndo(id: Int, previousColor: SIMD3<Float>, generation: UInt64) {
        let actionName = OpenLoupeLocalization.string("Change Channel Color")
        registerSynchronousUndo(generation: generation, actionName: actionName) { target in
            target.applyChannelColor(id: id, color: previousColor)
        }
    }

    private func applyVisibilityState(_ targetState: ChannelVisibilityState, actionName: String) {
        flushPendingCoalescedUndo()
        let previousState = currentVisibilityState()
        guard previousState != targetState else { return }
        let gen = slideGeneration

        for i in channelSettings.indices {
            if let visible = targetState.visibilityByID[channelSettings[i].id] {
                channelSettings[i].isVisible = visible
            }
        }
        soloedChannelID = targetState.soloedChannelID
        soloBackupVisibility = targetState.soloBackupVisibility
        requestRender()
        refreshOverviewForCurrentChannels()

        registerSynchronousUndo(generation: gen, actionName: actionName) { target in
            target.applyVisibilityState(previousState, actionName: actionName)
        }
    }

    private func applyResetDisplaySnapshot(_ targetSnapshot: ChannelResetDisplaySnapshot, actionName: String) {
        flushPendingCoalescedUndo()
        cancelActiveAutoContrast()
        let previousSnapshot = currentResetDisplaySnapshot()
        guard previousSnapshot != targetSnapshot else { return }
        let gen = slideGeneration

        for i in channelSettings.indices {
            guard let target = targetSnapshot.valuesByID[channelSettings[i].id] else { continue }
            channelSettings[i].color = target.color
            channelSettings[i].isVisible = target.isVisible
            channelSettings[i].minLevel = target.minLevel
            channelSettings[i].maxLevel = target.maxLevel
            channelSettings[i].gamma = target.gamma
        }
        soloedChannelID = targetSnapshot.soloedChannelID
        soloBackupVisibility = targetSnapshot.soloBackupVisibility
        requestRender()
        refreshOverviewForCurrentChannels()

        registerSynchronousUndo(generation: gen, actionName: actionName) { target in
            target.applyResetDisplaySnapshot(previousSnapshot, actionName: actionName)
        }
    }

    public func setChannelColor(id: Int, color: SIMD3<Float>) {
        guard !isLoading else { return }
        applyChannelColor(id: id, color: color)
    }

    public func setChannelColorLive(id: Int, color: SIMD3<Float>) {
        guard !isLoading, let idx = channelSettings.firstIndex(where: { $0.id == id }) else { return }
        let currentColor = channelSettings[idx].color
        guard !colorsApproximatelyEqual(currentColor, color) else { return }

        let gen = slideGeneration
        let initialColor: SIMD3<Float>
        if case .color(let existingID, let existingInitial, let existingGen, let existingTask) = pendingCoalescedUndo,
           existingID == id, existingGen == gen {
            existingTask.cancel()
            initialColor = existingInitial
        } else {
            flushPendingCoalescedUndo()
            initialColor = currentColor
        }

        channelSettings[idx].color = color
        requestRender()
        refreshOverviewForCurrentChannels()

        let task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            self.flushPendingCoalescedUndo()
        }
        pendingCoalescedUndo = .color(channelID: id, initialColor: initialColor, generation: gen, task: task)
    }

    public func beginChannelLevelDrag(id: Int) {
        guard !isLoading, let ch = channelSettings.first(where: { $0.id == id }) else { return }
        cancelActiveAutoContrast()
        let gen = slideGeneration
        if case .levels(let existingID, let prevMin, let prevMax, let existingGen, let existingTask) = pendingCoalescedUndo,
           existingID == id, existingGen == gen {
            // Track-click delivered `binding.set` right before `onEditingChanged(true)`: promote cleanly into one drag.
            existingTask.cancel()
            pendingCoalescedUndo = nil
            activeSliderDrag = .levels(channelID: id, initialMin: prevMin, initialMax: prevMax, generation: gen)
            return
        }
        flushPendingCoalescedUndo()
        activeSliderDrag = .levels(channelID: id, initialMin: ch.minLevel, initialMax: ch.maxLevel, generation: gen)
    }

    public func updateChannelLevelsLive(id: Int, minLevel: Float? = nil, maxLevel: Float? = nil) {
        guard !isLoading, let idx = channelSettings.firstIndex(where: { $0.id == id }) else { return }
        let oldMin = channelSettings[idx].minLevel
        let oldMax = channelSettings[idx].maxLevel
        let nextMin = minLevel ?? oldMin
        let nextMax = maxLevel ?? oldMax
        guard abs(nextMin - oldMin) > 1e-6 || abs(nextMax - oldMax) > 1e-6 else { return }

        cancelActiveAutoContrast()
        let gen = slideGeneration

        if case .levels(let dragID, _, _, let dragGen) = activeSliderDrag,
           dragID == id, dragGen == gen {
            channelSettings[idx].minLevel = nextMin
            channelSettings[idx].maxLevel = nextMax
            requestRender()
            refreshOverviewForCurrentChannels()
            return
        }

        let initialMin: Float
        let initialMax: Float
        if case .levels(let existingID, let prevMin, let prevMax, let existingGen, let existingTask) = pendingCoalescedUndo,
           existingID == id, existingGen == gen {
            existingTask.cancel()
            initialMin = prevMin
            initialMax = prevMax
        } else {
            flushPendingCoalescedUndo()
            initialMin = oldMin
            initialMax = oldMax
        }
        channelSettings[idx].minLevel = nextMin
        channelSettings[idx].maxLevel = nextMax
        requestRender()
        refreshOverviewForCurrentChannels()

        let task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled else { return }
            self.flushPendingCoalescedUndo()
        }
        pendingCoalescedUndo = .levels(channelID: id, initialMin: initialMin, initialMax: initialMax, generation: gen, task: task)
    }

    public func endChannelLevelDrag(id: Int) {
        guard case .levels(let dragID, let initialMin, let initialMax, let dragGen) = activeSliderDrag,
              dragID == id else { return }
        activeSliderDrag = nil
        guard dragGen == slideGeneration,
              let ch = channelSettings.first(where: { $0.id == id }),
              abs(ch.minLevel - initialMin) > 1e-6 || abs(ch.maxLevel - initialMax) > 1e-6 else { return }
        let previous = [ChannelLevelDelta(id: id, minLevel: initialMin, maxLevel: initialMax)]
        registerChannelLevelsUndo(
            previousLevels: previous,
            actionName: OpenLoupeLocalization.string("Adjust Channel Contrast"),
            generation: dragGen
        )
    }

    public func beginChannelGammaDrag(id: Int) {
        guard !isLoading, let ch = channelSettings.first(where: { $0.id == id }) else { return }
        let gen = slideGeneration
        if case .gamma(let existingID, let prevGamma, let existingGen, let existingTask) = pendingCoalescedUndo,
           existingID == id, existingGen == gen {
            existingTask.cancel()
            pendingCoalescedUndo = nil
            activeSliderDrag = .gamma(channelID: id, initialGamma: prevGamma, generation: gen)
            return
        }
        flushPendingCoalescedUndo()
        activeSliderDrag = .gamma(channelID: id, initialGamma: ch.gamma, generation: gen)
    }

    public func updateChannelGammaLive(id: Int, gamma: Float) {
        guard !isLoading, let idx = channelSettings.firstIndex(where: { $0.id == id }) else { return }
        let oldGamma = channelSettings[idx].gamma
        guard abs(gamma - oldGamma) > 1e-6 else { return }
        let gen = slideGeneration

        if case .gamma(let dragID, _, let dragGen) = activeSliderDrag,
           dragID == id, dragGen == gen {
            channelSettings[idx].gamma = gamma
            requestRender()
            refreshOverviewForCurrentChannels()
            return
        }

        let initialGamma: Float
        if case .gamma(let existingID, let prevGamma, let existingGen, let existingTask) = pendingCoalescedUndo,
           existingID == id, existingGen == gen {
            existingTask.cancel()
            initialGamma = prevGamma
        } else {
            flushPendingCoalescedUndo()
            initialGamma = oldGamma
        }
        channelSettings[idx].gamma = gamma
        requestRender()
        refreshOverviewForCurrentChannels()

        let task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let self, !Task.isCancelled else { return }
            self.flushPendingCoalescedUndo()
        }
        pendingCoalescedUndo = .gamma(channelID: id, initialGamma: initialGamma, generation: gen, task: task)
    }

    public func endChannelGammaDrag(id: Int) {
        guard case .gamma(let dragID, let initialGamma, let dragGen) = activeSliderDrag,
              dragID == id else { return }
        activeSliderDrag = nil
        guard dragGen == slideGeneration,
              let ch = channelSettings.first(where: { $0.id == id }),
              abs(ch.gamma - initialGamma) > 1e-6 else { return }
        registerChannelGammaUndo(id: id, previousGamma: initialGamma, generation: dragGen)
    }

    public func toggleChannelVisibility(id: Int) {
        guard !isLoading, let idx = channelSettings.firstIndex(where: { $0.id == id }) else { return }
        var nextMap = currentVisibilityState().visibilityByID
        nextMap[id] = !channelSettings[idx].isVisible
        let nextState = ChannelVisibilityState(
            visibilityByID: nextMap,
            soloedChannelID: nil,
            soloBackupVisibility: nil
        )
        applyVisibilityState(nextState, actionName: OpenLoupeLocalization.string("Toggle Channel Visibility"))
    }

    func stepSoloChannel(forward: Bool) {
        guard channelSettings.count > 1 else { return }
        let start = channelSettings.firstIndex { $0.id == soloedChannelID }
        let index = (start ?? (forward ? -1 : 0)) + (forward ? 1 : -1)
        soloChannel(id: channelSettings[(index + channelSettings.count) % channelSettings.count].id)
    }

    public func soloChannel(id: Int) {
        guard !isLoading, channelSettings.contains(where: { $0.id == id }) else { return }
        let visibleIDs = channelSettings.filter(\.isVisible).map(\.id)
        let nextState: ChannelVisibilityState
        if visibleIDs == [id], let backup = soloBackupVisibility {
            var restored: [Int: Bool] = [:]
            for ch in channelSettings {
                restored[ch.id] = backup[ch.id] ?? true
            }
            nextState = ChannelVisibilityState(
                visibilityByID: restored,
                soloedChannelID: nil,
                soloBackupVisibility: nil
            )
        } else {
            let backup: [Int: Bool]
            if let existing = soloBackupVisibility {
                backup = existing
            } else {
                var snapshot: [Int: Bool] = [:]
                for ch in channelSettings { snapshot[ch.id] = ch.isVisible }
                backup = snapshot
            }
            var soloMap: [Int: Bool] = [:]
            for ch in channelSettings {
                soloMap[ch.id] = (ch.id == id)
            }
            nextState = ChannelVisibilityState(
                visibilityByID: soloMap,
                soloedChannelID: id,
                soloBackupVisibility: backup
            )
        }
        applyVisibilityState(nextState, actionName: OpenLoupeLocalization.string("Solo Channel"))
    }

    public func showAllChannels() {
        guard !isLoading else { return }
        var allOn: [Int: Bool] = [:]
        for ch in channelSettings {
            allOn[ch.id] = true
        }
        let nextState = ChannelVisibilityState(
            visibilityByID: allOn,
            soloedChannelID: nil,
            soloBackupVisibility: nil
        )
        applyVisibilityState(nextState, actionName: OpenLoupeLocalization.string("Show All Channels"))
    }

    public func resetChannelLevels(id: Int) {
        guard !isLoading, channelSettings.contains(where: { $0.id == id }) else { return }
        applyChannelLevelsDelta(
            [ChannelLevelDelta(id: id, minLevel: 0.0, maxLevel: 1.0)],
            actionName: OpenLoupeLocalization.string("Reset Channel Levels")
        )
    }

    public func resetChannelGamma(id: Int) {
        guard !isLoading, channelSettings.contains(where: { $0.id == id }) else { return }
        applyChannelGamma(
            id: id,
            gamma: 1.0,
            actionName: OpenLoupeLocalization.string("Adjust Channel Gamma")
        )
    }

    public func resetChannel(id: Int) {
        guard !isLoading,
              let meta = metadata,
              let defaultChannel = ChannelDisplaySetting.defaultSettings(for: meta.channels).first(where: { $0.id == id }) else {
            return
        }
        let current = currentResetDisplaySnapshot()
        guard let existing = current.valuesByID[id] else { return }
        var valuesByID = current.valuesByID
        valuesByID[id] = ChannelDisplayValues(
            color: defaultChannel.color,
            isVisible: existing.isVisible,
            minLevel: defaultChannel.minLevel,
            maxLevel: defaultChannel.maxLevel,
            gamma: defaultChannel.gamma
        )
        let targetSnapshot = ChannelResetDisplaySnapshot(
            valuesByID: valuesByID,
            soloedChannelID: current.soloedChannelID,
            soloBackupVisibility: current.soloBackupVisibility
        )
        applyResetDisplaySnapshot(targetSnapshot, actionName: OpenLoupeLocalization.string("Reset Channel"))
    }

    public func resetAllChannels() {
        guard !isLoading, let meta = metadata else { return }
        let defaults = ChannelDisplaySetting.defaultSettings(for: meta.channels)
        var valuesByID: [Int: ChannelDisplayValues] = [:]
        valuesByID.reserveCapacity(defaults.count)
        for ch in defaults {
            valuesByID[ch.id] = ChannelDisplayValues(
                color: ch.color,
                isVisible: ch.isVisible,
                minLevel: ch.minLevel,
                maxLevel: ch.maxLevel,
                gamma: ch.gamma
            )
        }
        let targetSnapshot = ChannelResetDisplaySnapshot(
            valuesByID: valuesByID,
            soloedChannelID: nil,
            soloBackupVisibility: nil
        )
        applyResetDisplaySnapshot(targetSnapshot, actionName: OpenLoupeLocalization.string("Reset Channels"))
    }

    public func renameChannel(id: Int, newName: String) {
        guard let idx = channelSettings.firstIndex(where: { $0.id == id }) else { return }
        let originalName = metadata?.channels.first(where: { $0.id == id })?.name ?? "Channel \(id + 1)"
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmed.isEmpty ? originalName : trimmed
        let previousName = channelSettings[idx].name
        guard previousName != resolvedName else { return }
        flushPendingCoalescedUndo()
        channelSettings[idx].name = resolvedName

        if let slideKey = channelNameKey {
            saveCustomChannelName(
                resolvedName == originalName ? nil : resolvedName,
                forChannelID: id,
                slideKey: slideKey
            )
        }
        registerSynchronousUndo(generation: slideGeneration, actionName: OpenLoupeLocalization.string("Rename Channel")) { target in
            target.renameChannel(id: id, newName: previousName)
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

    // Freeze file identity at open time. An atomic replacement at this path may
    // already refer to a different slide by the time a channel is renamed.
    private nonisolated static func channelNameKey(for meta: SlideMetadata) -> String {
        let url = meta.sourceURL.standardizedFileURL
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let inode = (attrs?[.systemFileNumber] as? NSNumber)?.stringValue ?? ""
        let size = (attrs?[.size] as? NSNumber)?.stringValue ?? ""
        let modified = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let names = meta.channels.map { "\($0.name.utf8.count):\($0.name)" }.joined()
        return "v2:\(url.path):\(inode):\(size):\(modified):\(meta.baseWidth)x\(meta.baseHeight):\(names)"
    }

    private func applySavedCustomChannelNames(to settings: inout [ChannelDisplaySetting], slideKey: String, legacyPath: String) {
        var store = loadCustomChannelNameStore()
        // Bind existing path-only customizations to the first slide opened after upgrade.
        if let legacy = store.removeValue(forKey: legacyPath) {
            if store[slideKey] == nil { store[slideKey] = legacy }
            if let encoded = try? JSONEncoder().encode(store) {
                UserDefaults.standard.set(encoded, forKey: Self.customChannelNamesDefaultsKey)
            }
        }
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
        guard let reader, !isLoading, !isComputingAutoContrast else { return }
        flushPendingCoalescedUndo()
        cancelActiveAutoContrast()
        let requestID = activeAutoContrastRequestID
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
                if requestID == self.activeAutoContrastRequestID {
                    self.isComputingAutoContrast = false
                    self.autoContrastTask = nil
                }
            }
            do {
                let auto = try await Self.runCancellableDetached(priority: .userInitiated) {
                    try await SlideCompositor.computeAutoContrast(
                        reader: reader,
                        currentSettings: current,
                        visibleRectInLevel0: visibleRect
                    )
                }
                guard !Task.isCancelled,
                      gen == self.slideGeneration,
                      requestID == self.activeAutoContrastRequestID else { return }
                let computedByID = Dictionary(uniqueKeysWithValues: auto.map { ($0.id, $0) })
                var deltas: [ChannelLevelDelta] = []
                deltas.reserveCapacity(self.channelSettings.count)
                for ch in self.channelSettings {
                    guard let computed = computedByID[ch.id],
                          let initial = initialLevelsByID[ch.id] else { continue }
                    // Preserve any manual min/max edits made while auto-contrast was running.
                    let unchangedMin = abs(ch.minLevel - initial.min) < 1e-6
                    let unchangedMax = abs(ch.maxLevel - initial.max) < 1e-6
                    if unchangedMin && unchangedMax {
                        deltas.append(ChannelLevelDelta(
                            id: ch.id,
                            minLevel: computed.minLevel,
                            maxLevel: computed.maxLevel
                        ))
                    }
                }
                self.applyChannelLevelsDelta(
                    deltas,
                    actionName: OpenLoupeLocalization.string("Auto Contrast")
                )
            } catch is CancellationError {
                // Cancelled cleanly when switching slides or superseded by reset/edit
            } catch {
                guard !Task.isCancelled,
                      gen == self.slideGeneration,
                      requestID == self.activeAutoContrastRequestID else { return }
                #if os(macOS)
                self.capture.showToast(
                    title: OpenLoupeLocalization.string("Auto Contrast Failed"),
                    subtitle: error.localizedDescription,
                    savedFileURL: nil,
                    previewImage: nil,
                    isError: true
                )
                #else
                self.presentError(titleKey: "Auto Contrast Failed", error: error)
                #endif
            }
        }
    }

    public func notifyChannelParametersChanged() {
        requestRender()
        refreshOverviewForCurrentChannels()
    }

    // MARK: - Brightfield RGB Display Adjustments & Synchronous Undo/Redo

    private func registerBrightfieldUndo(
        previous: BrightfieldDisplaySetting,
        actionName: String,
        generation: UInt64
    ) {
        registerSynchronousUndo(generation: generation, actionName: actionName) { target in
            target.applyBrightfieldSettings(previous, actionName: actionName)
        }
    }

    private func applyBrightfieldSettings(_ target: BrightfieldDisplaySetting, actionName: String) {
        flushPendingCoalescedUndo()
        guard metadata?.colorMode == .brightfieldRGB else { return }
        let clamped = target.clamped()
        let previous = brightfieldSettings
        guard previous != clamped else { return }
        let gen = slideGeneration
        let iccChanged = (previous.applyEmbeddedICCProfile != clamped.applyEmbeddedICCProfile)
        brightfieldSettings = clamped

        if iccChanged {
            invalidateBrightfieldTileCacheAndReloadOverview()
        } else {
            refreshBrightfieldOverview()
        }
        requestRender()
        registerBrightfieldUndo(previous: previous, actionName: actionName, generation: gen)
    }

    public func beginBrightfieldDisplayDrag(parameter: BrightfieldAdjustmentParameter) {
        guard !isLoading, metadata?.colorMode == .brightfieldRGB else { return }
        let gen = slideGeneration
        if case .brightfield(let existingParam, let prevInitial, let existingGen, let existingTask) = pendingCoalescedUndo,
           existingParam == parameter, existingGen == gen {
            existingTask.cancel()
            pendingCoalescedUndo = nil
            activeSliderDrag = .brightfield(parameter: parameter, initial: prevInitial, generation: gen)
            return
        }
        flushPendingCoalescedUndo()
        activeSliderDrag = .brightfield(parameter: parameter, initial: brightfieldSettings, generation: gen)
    }

    public func updateBrightfieldDisplayLive(
        parameter: BrightfieldAdjustmentParameter,
        value: Float
    ) {
        guard !isLoading, metadata?.colorMode == .brightfieldRGB else { return }
        let current = brightfieldSettings
        let next = BrightfieldDisplaySetting(
            brightness: parameter == .brightness ? value : current.brightness,
            contrast: parameter == .contrast ? value : current.contrast,
            gamma: parameter == .gamma ? value : current.gamma,
            saturation: parameter == .saturation ? value : current.saturation,
            applyEmbeddedICCProfile: current.applyEmbeddedICCProfile
        )
        guard next != current else { return }

        let gen = slideGeneration
        if case .brightfield(let dragParam, _, let dragGen) = activeSliderDrag,
           dragParam == parameter, dragGen == gen {
            brightfieldSettings = next
            requestRender()
            refreshBrightfieldOverview()
            return
        }

        let initialSetting: BrightfieldDisplaySetting
        if case .brightfield(let existingParam, let prevInitial, let existingGen, let existingTask) = pendingCoalescedUndo,
           existingParam == parameter, existingGen == gen {
            existingTask.cancel()
            initialSetting = prevInitial
        } else {
            flushPendingCoalescedUndo()
            initialSetting = current
        }

        brightfieldSettings = next
        requestRender()
        refreshBrightfieldOverview()

        let task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard let self, !Task.isCancelled else { return }
            self.flushPendingCoalescedUndo()
        }
        pendingCoalescedUndo = .brightfield(parameter: parameter, initial: initialSetting, generation: gen, task: task)
    }

    public func endBrightfieldDisplayDrag(parameter: BrightfieldAdjustmentParameter) {
        guard case .brightfield(let dragParam, let initial, let dragGen) = activeSliderDrag,
              dragParam == parameter else { return }
        activeSliderDrag = nil
        guard dragGen == slideGeneration, brightfieldSettings != initial else { return }
        registerBrightfieldUndo(
            previous: initial,
            actionName: OpenLoupeLocalization.string("Adjust Brightfield Display"),
            generation: dragGen
        )
    }

    public func setBrightfieldEmbeddedICCEnabled(_ enabled: Bool) {
        guard !isLoading, metadata?.colorMode == .brightfieldRGB else { return }
        var next = brightfieldSettings
        next.applyEmbeddedICCProfile = enabled
        applyBrightfieldSettings(
            next,
            actionName: OpenLoupeLocalization.string("Toggle Embedded ICC Profile")
        )
    }

    public func resetBrightfieldSettings() {
        guard !isLoading, metadata?.colorMode == .brightfieldRGB else { return }
        applyBrightfieldSettings(
            .default,
            actionName: OpenLoupeLocalization.string("Reset Brightfield Display")
        )
    }

    private func invalidateBrightfieldTileCacheAndReloadOverview() {
        let oldCache = tileCache
        tileCache = TileCache(maxBytes: SlideStorage.cacheBytes)
        Task { await oldCache.removeAll() }
        brightfieldTileGeneration &+= 1
        rawBrightfieldOverviewImage = nil
        overviewImage = nil
        overviewLoadFailed = false
        if let reader {
            loadOverview(for: reader, generation: slideGeneration)
        }
    }

    private func refreshBrightfieldOverview() {
        guard metadata?.colorMode == .brightfieldRGB,
              let raw = rawBrightfieldOverviewImage else { return }
        let target = brightfieldSettings.clamped()
        if target.isIdentityColorAdjustment {
            overviewTask?.cancel()
            overviewImage = raw
            return
        }
        let gen = slideGeneration
        let bfTileGen = brightfieldTileGeneration
        overviewTask?.cancel()
        overviewTask = Task {
            try? await Task.sleep(for: .milliseconds(32))
            guard !Task.isCancelled, gen == self.slideGeneration, bfTileGen == self.brightfieldTileGeneration else { return }
            let adjusted = try? await Self.runCancellableDetached(priority: .userInitiated) {
                SlideCompositor.applyBrightfieldDisplay(target, to: raw)
            }
            guard !Task.isCancelled, gen == self.slideGeneration, bfTileGen == self.brightfieldTileGeneration else { return }
            if let adjusted {
                self.overviewImage = adjusted
            }
        }
    }

    public func requestRender() {
        canvasRenderHook?()
    }

    // MARK: - Overview, Associated Images & Recent Persistence

    private func loadOverview(for reader: any SlideReader, generation: UInt64) {
        let settings = channelSettings
        let isBrightfield = (reader.metadata.colorMode == .brightfieldRGB)
        let rawBrightfield = BrightfieldDisplaySetting(applyEmbeddedICCProfile: brightfieldSettings.applyEmbeddedICCProfile)
        let bfTileGen = brightfieldTileGeneration
        overviewLoadFailed = false
        overviewTask?.cancel()
        overviewTask = Task {
            do {
                let overview = try await Self.runCancellableDetached(priority: .utility) {
                    try await SlideCompositor.renderOverview(
                        reader: reader,
                        channelSettings: settings,
                        brightfieldSettings: rawBrightfield,
                        maxDimension: 512
                    )
                }
                guard !Task.isCancelled,
                      generation == self.slideGeneration,
                      (!isBrightfield || bfTileGen == self.brightfieldTileGeneration) else { return }
                if isBrightfield {
                    self.rawBrightfieldOverviewImage = overview
                    if let overview {
                        let currentBF = self.brightfieldSettings.clamped()
                        self.overviewImage = currentBF.isIdentityColorAdjustment
                            ? overview
                            : (SlideCompositor.applyBrightfieldDisplay(currentBF, to: overview) ?? overview)
                    } else {
                        self.overviewImage = nil
                    }
                } else {
                    self.overviewImage = overview
                }
                self.overviewLoadFailed = (overview == nil)
                if overview != nil, isBrightfield {
                    self.requestRender()
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      generation == self.slideGeneration,
                      (!isBrightfield || bfTileGen == self.brightfieldTileGeneration) else { return }
                self.overviewLoadFailed = true
            }
        }
    }

    private func loadAssociatedImages(for reader: any SlideReader, generation: UInt64) {
        associatedImagesTask?.cancel()
        associatedImagesTask = Task {
            for kind in reader.metadata.availableAssociatedImages {
                guard !Task.isCancelled else { return }
                let img = try? await Self.runCancellableDetached(priority: .background) {
                    try await reader.readAssociatedImage(kind)
                }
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
            let img = try? await Self.runCancellableDetached(priority: .utility) {
                try await SlideCompositor.renderOverview(reader: reader, channelSettings: settings, maxDimension: 384)
            }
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
