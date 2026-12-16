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

private struct WindowCloseObserver: NSViewRepresentable {
    let onWillClose: @MainActor () -> Void

    func makeNSView(context: Context) -> ObserverNSView {
        ObserverNSView(onWillClose: onWillClose)
    }

    func updateNSView(_ nsView: ObserverNSView, context: Context) {
        nsView.onWillClose = onWillClose
    }

    static func dismantleNSView(_ nsView: ObserverNSView, coordinator: ()) {
        nsView.stopObserving()
    }

    final class ObserverNSView: NSView {
        var onWillClose: @MainActor () -> Void
        private weak var observedWindow: NSWindow?

        init(onWillClose: @escaping @MainActor () -> Void) {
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
                selector: #selector(handleWindowWillClose(_:)),
                name: NSWindow.willCloseNotification,
                object: targetWindow
            )
        }

        @objc private func handleWindowWillClose(_ notification: Notification) {
            onWillClose()
        }

        func stopObserving() {
            if let targetWindow = observedWindow {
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

    var body: some View {
        ContentView(controller: controller)
            .background(
                WindowCloseObserver {
                    controller.handleWindowWillClose()
                }
                .allowsHitTesting(false)
            )
            .environment(\.locale, languageStore.effectiveLocale)
            .focusedSceneValue(\.slideController, controller)
            .onOpenURL { url in
                controller.openSlide(at: url)
            }
            .onAppear {
                controller.undoManager = undoManager
                PendingWindowActionStore.shared.drain(into: controller)
            }
            .onChange(of: undoManager) { _, newValue in
                controller.undoManager = newValue
            }
            .handlesExternalEvents(preferring: Set(["*"]), allowing: Set(["*"]))
    }
}

private struct OpenLoupeSettingsView: View {
    private var languageStore = AppLanguageStore.shared
    private var capturePrefs = SharedCapturePreferences.shared
    @State private var folderErrorMessage: String?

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

                Toggle("Ask Save Location Every Time", isOn: alwaysAskBinding)

                if !capturePrefs.alwaysAskSaveLocation {
                    LabeledContent("Save Folder") {
                        HStack(spacing: 8) {
                            Text(capturePrefs.saveFolderName ?? languageStore.string("Not Set"))
                                .foregroundStyle(capturePrefs.saveFolderName == nil ? .secondary : .primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button("Choose…") {
                                switch SlideCaptureController.selectAndPersistSaveFolder() {
                                case .selected:
                                    folderErrorMessage = nil
                                case .cancelled:
                                    break
                                case .notWritable(let folderName):
                                    folderErrorMessage = "\(languageStore.string("Folder is Not Writable")): \(folderName)"
                                case .bookmarkFailed(let message):
                                    folderErrorMessage = "\(languageStore.string("Unable to Save Folder Permission")): \(message)"
                                }
                            }
                        }
                    }

                    if let folderErrorMessage {
                        Text(folderErrorMessage)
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

    var body: some Commands {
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

            Button(t("Capture Screenshot")) {
                controller?.capture.captureNow()
            }
            .keyboardShortcut("s", modifiers: [.command])
            .disabled(controller?.metadata == nil || !(controller?.capture.canCaptureCurrentSelection ?? false))

            Button(t("Save Screenshot As…")) {
                controller?.capture.captureSaveAs()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(controller?.metadata == nil || !(controller?.capture.canCaptureCurrentSelection ?? false))

            Button(t((controller?.capture.isOverlayActive ?? false) ? "Close Region Capture" : "Region & Fixed-Size Capture")) {
                controller?.capture.toggleOverlay()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(controller?.metadata == nil || (controller?.isLoading ?? false))

            Button(t("Choose Screenshot Folder…")) {
                _ = controller?.capture.chooseSaveFolder()
            }
            .disabled(controller == nil)

            Divider()

            Button(t("Export Snapshot…")) {
                controller?.showExportSheet = true
            }
            .keyboardShortcut("e", modifiers: [.command])
            .disabled(controller?.metadata == nil || (controller?.isLoading ?? false))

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

            Button(t("Show All Channels")) {
                controller?.showAllChannels()
            }
            .disabled(!isFluorescenceSlide || (controller?.isLoading ?? false))

            Button(t("Reset Channels")) {
                controller?.resetAllChannels()
            }
            .disabled(!isFluorescenceSlide || (controller?.isLoading ?? false))

            Divider()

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
        }
        .handlesExternalEvents(matching: Set(["*"]))
        .defaultSize(width: 1280, height: 820)
        .commands {
            ToolbarCommands()
            SlideMenuCommands()
        }

        Settings {
            OpenLoupeSettingsView()
        }
    }
}
