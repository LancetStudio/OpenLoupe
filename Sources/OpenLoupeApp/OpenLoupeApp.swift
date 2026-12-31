import AppKit
import OpenLoupeCore
import SwiftUI

private struct FocusedSlideControllerKey: FocusedValueKey {
    typealias Value = SlideDocumentController
}

extension FocusedValues {
    var slideController: SlideDocumentController? {
        get { self[FocusedSlideControllerKey.self] }
        set { self[FocusedSlideControllerKey.self] = newValue }
    }
}

@MainActor
private final class PendingWindowActionStore {
    enum Action {
        case openFilePanel
        case openFolderPanel
        case openRecent(RecentSlideEntry)
    }

    static let shared = PendingWindowActionStore()
    private var pendingAction: Action?

    func schedule(_ action: Action) {
        pendingAction = action
    }

    func drain(into controller: SlideDocumentController) {
        guard let action = pendingAction else { return }
        pendingAction = nil
        switch action {
        case .openFilePanel:
            controller.openPanelForFile()
        case .openFolderPanel:
            controller.openPanelForFolder()
        case .openRecent(let entry):
            controller.openRecentSlide(entry)
        }
    }
}

private struct WindowLifecycleObserver: NSViewRepresentable {
    let onDidBecomeKey: @MainActor () -> Void
    let onWillClose: @MainActor () -> Void

    func makeNSView(context: Context) -> ObserverNSView {
        ObserverNSView(onDidBecomeKey: onDidBecomeKey, onWillClose: onWillClose)
    }

    func updateNSView(_ nsView: ObserverNSView, context: Context) {
        nsView.onDidBecomeKey = onDidBecomeKey
        nsView.onWillClose = onWillClose
    }

    static func dismantleNSView(_ nsView: ObserverNSView, coordinator: ()) {
        nsView.stopObserving()
    }

    final class ObserverNSView: NSView {
        var onDidBecomeKey: @MainActor () -> Void
        var onWillClose: @MainActor () -> Void
        private weak var observedWindow: NSWindow?

        init(
            onDidBecomeKey: @escaping @MainActor () -> Void,
            onWillClose: @escaping @MainActor () -> Void
        ) {
            self.onDidBecomeKey = onDidBecomeKey
            self.onWillClose = onWillClose
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window !== observedWindow else { return }
            stopObserving()
            guard let targetWindow = window else { return }
            observedWindow = targetWindow
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleWindowDidBecomeKey(_:)),
                name: NSWindow.didBecomeKeyNotification,
                object: targetWindow
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleWindowWillClose(_:)),
                name: NSWindow.willCloseNotification,
                object: targetWindow
            )
            if targetWindow.isKeyWindow {
                onDidBecomeKey()
            }
        }

        @objc private func handleWindowDidBecomeKey(_ notification: Notification) {
            onDidBecomeKey()
        }

        @objc private func handleWindowWillClose(_ notification: Notification) {
            onWillClose()
        }

        func stopObserving() {
            if let targetWindow = observedWindow {
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSWindow.didBecomeKeyNotification,
                    object: targetWindow
                )
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSWindow.willCloseNotification,
                    object: targetWindow
                )
                observedWindow = nil
            }
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }
    }
}

private struct SlideWindowRootView: View {
    @State private var controller = SlideDocumentController()
    @Environment(\.undoManager) private var undoManager
    private var languageStore = AppLanguageStore.shared
    private var purchase = PurchaseManager.shared

    #if OPENLOUPE_APPSTORE
    private var purchaseOfferPresentedBinding: Binding<Bool> {
        Binding(
            get: { purchase.isShowingMainWindowOffer(for: controller.windowID) },
            set: { purchase.setMainWindowOffer($0, for: controller.windowID) }
        )
    }
    #endif

    var body: some View {
        ContentView(controller: controller)
            .background(
                WindowLifecycleObserver(
                    onDidBecomeKey: {
                        purchase.activateMainWindow(controller.windowID)
                    },
                    onWillClose: {
                        controller.handleWindowWillClose()
                        purchase.unregisterMainWindow(controller.windowID)
                    }
                )
                .allowsHitTesting(false)
            )
            .environment(\.locale, languageStore.effectiveLocale)
            .focusedSceneValue(\.slideController, controller)
            .onOpenURL { url in
                guard url.isFileURL else { return }
                controller.openSlide(at: url)
            }
            .onAppear {
                controller.undoManager = undoManager
                purchase.registerMainWindow(controller.windowID)
                PendingWindowActionStore.shared.drain(into: controller)
            }
            .onChange(of: undoManager) { _, newValue in
                controller.undoManager = newValue
            }
            .onChange(of: purchase.accessRevocationTick) { _, _ in
                controller.handleAccessRevoked()
            }
            .onChange(of: purchase.accessRestoredTick) { _, _ in
                controller.showAccessEndedBanner = false
            }
            #if OPENLOUPE_APPSTORE
            .sheet(isPresented: purchaseOfferPresentedBinding, onDismiss: {
                purchase.mainWindowOfferDidDismiss(for: controller.windowID)
                if !purchase.hasFullAccess {
                    controller.releasePendingAccessTokensIfNeeded()
                }
            }) {
                PurchaseOfferView()
                    .onAppear { purchase.mainWindowOfferDidAppear(for: controller.windowID) }
            }
            #endif
            .handlesExternalEvents(preferring: Set(["*"]), allowing: Set(["*"]))
    }
}

private struct OpenLoupeSettingsView: View {
    private var languageStore = AppLanguageStore.shared
    private var capturePrefs = SharedCapturePreferences.shared
    private var purchase = PurchaseManager.shared
    @State private var folderError: FolderSelectionError?

    private enum FolderSelectionError {
        case notWritable(String)
        case bookmarkFailed(String)

        @MainActor
        func localizedDescription(using store: AppLanguageStore) -> String {
            switch self {
            case .notWritable(let folderName):
                return "\(store.string("Folder is Not Writable")): \(folderName)"
            case .bookmarkFailed(let message):
                return "\(store.string("Unable to Save Folder Permission")): \(message)"
            }
        }
    }

    #if OPENLOUPE_APPSTORE
    private var settingsStatusTint: Color {
        switch purchase.accessState {
        case .lifetime:
            return .green
        case .trial:
            return OpenLoupeDesign.primaryTint
        case .trialExpired, .revoked:
            return .orange
        case .verifying:
            return purchase.verificationRetriesExhausted ? .orange : .secondary
        case .locked:
            return .secondary
        }
    }

    private var settingsOfferPresentedBinding: Binding<Bool> {
        Binding(
            get: { purchase.isShowingSettingsWindowOffer },
            set: { purchase.isShowingSettingsWindowOffer = $0 }
        )
    }
    #endif

    private var languageBinding: Binding<AppLanguage> {
        Binding(
            get: { languageStore.language },
            set: { languageStore.language = $0 }
        )
    }

    private var formatBinding: Binding<CaptureFileFormat> {
        Binding(
            get: { capturePrefs.format },
            set: { capturePrefs.format = $0 }
        )
    }

    private var includeScaleBarBinding: Binding<Bool> {
        Binding(
            get: { capturePrefs.includeScaleBar },
            set: { capturePrefs.includeScaleBar = $0 }
        )
    }

    private var alwaysAskBinding: Binding<Bool> {
        Binding(
            get: { capturePrefs.alwaysAskSaveLocation },
            set: { capturePrefs.alwaysAskSaveLocation = $0 }
        )
    }

    var body: some View {
        Form {
            #if OPENLOUPE_APPSTORE
            Section {
                LabeledContent("Status") {
                    if case .trial = purchase.accessState {
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            Text(purchase.statusLabel(at: context.date))
                                .foregroundStyle(settingsStatusTint)
                                .fontWeight(.medium)
                        }
                    } else if purchase.accessState == .verifying && purchase.verificationRetriesExhausted {
                        Text("Unable to Verify Purchases")
                            .foregroundStyle(settingsStatusTint)
                            .fontWeight(.medium)
                    } else {
                        Text(purchase.statusLabel)
                            .foregroundStyle(settingsStatusTint)
                            .fontWeight(.medium)
                    }
                }

                if case .trial(_, let endDate) = purchase.accessState {
                    LabeledContent("Trial Ends") {
                        Text(purchase.formattedExpirationDate(endDate))
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 10) {
                    if purchase.accessState == .verifying && purchase.verificationRetriesExhausted {
                        Button("Retry Verification") {
                            Task { await purchase.retryVerification() }
                        }
                        .prominentCapsuleActionButton(controlSize: .regular)
                        .disabled(purchase.isLoading)
                    } else {
                        Button("Purchase & Trial…") {
                            purchase.presentOffer(in: .settingsWindow)
                        }
                        .prominentCapsuleActionButton(controlSize: .regular)
                    }

                    Button("Restore Purchases") {
                        Task { await purchase.restorePurchases() }
                    }
                    .softCapsuleActionButton(controlSize: .regular)
                    .disabled(purchase.isLoading)
                }

                if let message = purchase.displayedMessage {
                    Text(message)
                        .font(OpenLoupeDesign.rowDetailFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Purchase & Trial")
            }
            #endif

            Section {
                Picker("App Language", selection: languageBinding) {
                    Text("System Default").tag(AppLanguage.system)
                    Text("简体中文").tag(AppLanguage.zhHans)
                    Text("English").tag(AppLanguage.english)
                }
                .pickerStyle(.segmented)

                Text("Interface language updates immediately. macOS system menus update on next launch.")
                    .font(OpenLoupeDesign.rowDetailFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text("Language")
            }

            Section {
                Picker("Default Format", selection: formatBinding) {
                    Text("PNG").tag(CaptureFileFormat.png)
                    Text("TIFF").tag(CaptureFileFormat.tiff)
                }
                .pickerStyle(.segmented)

                Toggle("Include Calibrated Scale Bar", isOn: includeScaleBarBinding)
                    .tint(OpenLoupeDesign.switchTint)

                Toggle("Ask Save Location Every Time", isOn: alwaysAskBinding)
                    .tint(OpenLoupeDesign.switchTint)

                if !capturePrefs.alwaysAskSaveLocation {
                    LabeledContent("Save Folder") {
                        HStack(spacing: 8) {
                            Text(capturePrefs.saveFolderDisplayPath ?? languageStore.string("Not Set"))
                                .foregroundStyle(capturePrefs.saveFolderName == nil ? .secondary : .primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(capturePrefs.saveFolderPath ?? "")
                            Button("Choose…") {
                                switch SlideCaptureController.selectAndPersistSaveFolder() {
                                case .selected:
                                    folderError = nil
                                case .cancelled:
                                    break
                                case .notWritable(let folderName):
                                    folderError = .notWritable(folderName)
                                case .bookmarkFailed(let message):
                                    folderError = .bookmarkFailed(message)
                                }
                            }
                        }
                    }

                    if let folderError {
                        Text(folderError.localizedDescription(using: languageStore))
                            .font(OpenLoupeDesign.rowDetailFont)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: {
                Text("Screenshots")
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.locale, languageStore.effectiveLocale)
        #if OPENLOUPE_APPSTORE
        .sheet(isPresented: settingsOfferPresentedBinding) {
            PurchaseOfferView()
        }
        #endif
    }
}

private struct SlideMenuCommands: Commands {
    @FocusedValue(\.slideController) private var controller
    @Environment(\.openWindow) private var openWindow
    private var languageStore = AppLanguageStore.shared
    private var recentStore = RecentSlidesStore.shared

    private func t(_ key: String) -> String {
        languageStore.string(key)
    }

    private var isFluorescenceSlide: Bool {
        controller?.metadata?.colorMode == .fluorescenceMultiChannel
    }

    private var isBrightfieldSlide: Bool {
        controller?.metadata?.colorMode == .brightfieldRGB
    }

    var body: some Commands {
        #if OPENLOUPE_APPSTORE
        CommandGroup(after: .appInfo) {
            Divider()
            Button(t("Purchase & Trial…")) {
                if let controller {
                    PurchaseManager.shared.presentOffer(in: .mainWindowOwner(controller.windowID))
                } else {
                    PurchaseManager.shared.presentOffer(in: .mainWindow)
                    openWindow(id: "viewer")
                }
            }
            Button(t("Restore Purchases")) {
                if let controller {
                    PurchaseManager.shared.presentOffer(in: .mainWindowOwner(controller.windowID))
                } else {
                    PurchaseManager.shared.presentOffer(in: .mainWindow)
                    openWindow(id: "viewer")
                }
                Task { await PurchaseManager.shared.restorePurchases() }
            }
        }
        #endif

        // MARK: File Menu
        CommandGroup(replacing: .newItem) {
            Button(t("New Window")) {
                openWindow(id: "viewer")
            }
            .keyboardShortcut("n", modifiers: [.command])

            Divider()

            Button(t("Open Slide…")) {
                if let controller {
                    controller.openPanelForFile()
                } else {
                    PendingWindowActionStore.shared.schedule(.openFilePanel)
                    openWindow(id: "viewer")
                }
            }
            .keyboardShortcut("o", modifiers: [.command])

            Button(t("Open MRXS Folder…")) {
                if let controller {
                    controller.openPanelForFolder()
                } else {
                    PendingWindowActionStore.shared.schedule(.openFolderPanel)
                    openWindow(id: "viewer")
                }
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])

            Menu(t("Open Recent")) {
                if recentStore.entries.isEmpty {
                    Text(t("No Recent Slides"))
                } else {
                    ForEach(recentStore.entries) { entry in
                        Button(entry.title) {
                            if let controller {
                                controller.openRecentSlide(entry)
                            } else {
                                PendingWindowActionStore.shared.schedule(.openRecent(entry))
                                openWindow(id: "viewer")
                            }
                        }
                    }
                    Divider()
                    Button(t("Clear Menu")) {
                        recentStore.clear()
                    }
                }
            }

            Divider()

            Button(t((controller?.capture.isOverlayActive ?? false) ? "Close Capture & Export" : "Capture & Export")) {
                controller?.capture.toggleOverlay()
            }
            .keyboardShortcut("e", modifiers: [.command])
            .disabled(controller?.metadata == nil || (controller?.isLoading ?? false))

            Button(t("Save Screenshot")) {
                controller?.capture.captureNow()
            }
            .keyboardShortcut("s", modifiers: [.command])
            .disabled(controller?.metadata == nil || !(controller?.capture.canCaptureCurrentSelection ?? false))

            Button(t("Save Screenshot As…")) {
                controller?.capture.captureSaveAs()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(controller?.metadata == nil || !(controller?.capture.canCaptureCurrentSelection ?? false))

            Button(t("Choose Screenshot Folder…")) {
                _ = controller?.capture.chooseSaveFolder()
            }
            .disabled(controller == nil)

            Divider()

            Button(t("Close Slide")) {
                controller?.closeSlide()
            }
            .keyboardShortcut("w", modifiers: [.command, .shift])
            .disabled(controller?.metadata == nil)
        }

        // MARK: Edit Menu (Clipboard Capture)
        CommandGroup(after: .pasteboard) {
            Divider()
            Button(t("Copy Screenshot")) {
                controller?.capture.captureToClipboard()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(controller?.metadata == nil || !(controller?.capture.canCaptureCurrentSelection ?? false))
        }

        // MARK: System View Menu (Merged cleanly into macOS View menu — no duplicate View menu)
        CommandGroup(before: .toolbar) {
            Button(t("Zoom In")) {
                controller?.zoomIn()
            }
            .keyboardShortcut("=", modifiers: [.command])
            .disabled(controller?.metadata == nil)

            Button(t("Zoom Out")) {
                controller?.zoomOut()
            }
            .keyboardShortcut("-", modifiers: [.command])
            .disabled(controller?.metadata == nil)

            Button(t("Fit Slide to Window")) {
                controller?.fitToWindow()
            }
            .keyboardShortcut("0", modifiers: [.command])
            .disabled(controller?.metadata == nil)

            Button(t("Actual Pixels (1:1)")) {
                controller?.zoomTo1To1()
            }
            .keyboardShortcut("1", modifiers: [.command])
            .disabled(controller?.metadata == nil)

            Menu(t("Magnification")) {
                ForEach(SlideDocumentController.defaultMagnificationPresets, id: \.self) { preset in
                    Button("\(Int(preset))×") {
                        controller?.zoomToMagnification(preset)
                    }
                    .disabled(controller?.metadata == nil)
                }
            }
            .disabled(controller?.metadata == nil)

            Divider()

            Button(t((controller?.showInspector ?? false) ? "Hide Inspector" : "Show Inspector")) {
                controller?.showInspector.toggle()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(controller?.metadata == nil)

            Button(t((controller?.isMinimapVisible ?? false) ? "Hide Minimap" : "Show Minimap")) {
                controller?.toggleMinimap()
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(controller?.metadata == nil)

            Button(t((controller?.showHUD ?? true) ? "Hide HUD Overlays" : "Show HUD Overlays")) {
                controller?.showHUD.toggle()
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .disabled(controller?.metadata == nil)

            Divider()

            Menu(t("Language")) {
                ForEach(AppLanguage.allCases) { option in
                    Button {
                        languageStore.language = option
                    } label: {
                        HStack {
                            Text(languageMenuTitle(for: option))
                            if languageStore.language == option {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Divider()
        }

        // MARK: App-Specific Slide Menu (Inspector & Capture Commands)
        CommandMenu(t("Slide")) {
            Button(t("Auto Contrast")) {
                controller?.applyAutoContrast()
            }
            .keyboardShortcut("a", modifiers: [.command, .option])
            .disabled(!isFluorescenceSlide || (controller?.isLoading ?? false) || (controller?.isComputingAutoContrast ?? false))

            Button(t("Previous Channel")) { controller?.stepSoloChannel(forward: false) }
                .keyboardShortcut("[", modifiers: .option)
                .disabled(!isFluorescenceSlide || (controller?.isLoading ?? false))

            Button(t("Next Channel")) { controller?.stepSoloChannel(forward: true) }
                .keyboardShortcut("]", modifiers: .option)
                .disabled(!isFluorescenceSlide || (controller?.isLoading ?? false))

            Button(t("Show All Channels")) {
                controller?.showAllChannels()
            }
            .disabled(!isFluorescenceSlide || (controller?.isLoading ?? false))

            Button(t("Reset Channels")) {
                controller?.resetAllChannels()
            }
            .disabled(!isFluorescenceSlide || (controller?.isLoading ?? false))

            Button(t("Reset Brightfield Display")) {
                controller?.resetBrightfieldSettings()
            }
            .disabled(!isBrightfieldSlide || (controller?.isLoading ?? false) || (controller?.brightfieldSettings.isDefault ?? true))

            Divider()

            Button(t(controller?.capture.canReturnFromSelection == true ? "Return to Previous View" : "Zoom to Selection")) {
                controller?.capture.toggleSelectionFocus()
            }
            .keyboardShortcut("f", modifiers: [.command, .option])
            .disabled(controller?.capture.isOverlayActive != true || controller?.capture.mode != .freeRegion
                || controller?.capture.canCaptureCurrentSelection != true)

            Button(t("Lock Selection Size")) {
                controller?.capture.lockFreeRegionAsFixedSize()
            }
            .disabled(
                controller?.metadata == nil
                    || (controller?.isLoading ?? false)
                    || !(controller?.capture.isOverlayActive ?? false)
                    || controller?.capture.mode != .freeRegion
                    || !SlideCaptureGeometry.isValidFreeRegion(controller?.capture.freeRegionRectL0)
            )

            Button(t("Redraw Capture Region")) {
                controller?.capture.clearFreeRegion()
            }
            .disabled(
                controller?.metadata == nil
                    || (controller?.isLoading ?? false)
                    || !(controller?.capture.isOverlayActive ?? false)
                    || controller?.capture.mode != .freeRegion
                    || !SlideCaptureGeometry.isValidFreeRegion(controller?.capture.freeRegionRectL0)
            )

            Button(t("Expand Capture Frame")) {
                controller?.capture.resizeFreeRegion(scaleFactor: 1.15)
            }
            .disabled(
                controller?.metadata == nil
                    || (controller?.isLoading ?? false)
                    || !(controller?.capture.isOverlayActive ?? false)
                    || controller?.capture.mode != .freeRegion
                    || !SlideCaptureGeometry.isValidFreeRegion(controller?.capture.freeRegionRectL0)
            )

            Button(t("Shrink Capture Frame")) {
                controller?.capture.resizeFreeRegion(scaleFactor: 1.0 / 1.15)
            }
            .disabled(
                controller?.metadata == nil
                    || (controller?.isLoading ?? false)
                    || !(controller?.capture.isOverlayActive ?? false)
                    || controller?.capture.mode != .freeRegion
                    || !SlideCaptureGeometry.isValidFreeRegion(controller?.capture.freeRegionRectL0)
            )

            Button(t("Center Capture Frame")) {
                controller?.capture.recenterActiveBox()
            }
            .disabled(!(controller?.capture.hasActiveBoxOnCanvas ?? false))
        }
    }

    private func languageMenuTitle(for option: AppLanguage) -> String {
        switch option {
        case .system: return t("System Default")
        case .zhHans: return "简体中文"
        case .english: return "English"
        }
    }
}

@main
struct OpenLoupeApp: App {
    var body: some Scene {
        WindowGroup("OpenLoupe", id: "viewer") {
            SlideWindowRootView()
                .loupeIconStyle()
        }
        .handlesExternalEvents(matching: Set(["*"]))
        .defaultSize(width: 1280, height: 820)
        .commands {
            ToolbarCommands()
            SlideMenuCommands()
        }

        Settings {
            OpenLoupeSettingsView()
                .loupeIconStyle()
        }
    }
}
