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
        }
    }
}

private struct SlideWindowRootView: View {
    @State private var controller = SlideDocumentController()
    private var languageStore = AppLanguageStore.shared

    var body: some View {
        ContentView(controller: controller)
            .environment(\.locale, languageStore.effectiveLocale)
            .focusedSceneValue(\.slideController, controller)
            .onOpenURL { url in
                controller.openSlide(at: url)
            }
            .onAppear {
                PendingWindowActionStore.shared.drain(into: controller)
            }
            .handlesExternalEvents(preferring: Set(["*"]), allowing: Set(["*"]))
    }
}

private struct OpenLoupeSettingsView: View {
    private var languageStore = AppLanguageStore.shared

    private var languageBinding: Binding<AppLanguage> {
        Binding(
            get: { languageStore.language },
            set: { languageStore.language = $0 }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: OpenLoupeDesign.sectionSpacing) {
            VStack(alignment: .leading, spacing: 10) {
                Label("App Language", systemImage: "globe")
                    .font(OpenLoupeDesign.sectionTitleFont)

                CapsuleSegmentedControl(
                    options: [
                        (.system, "System Default"),
                        (.zhHans, "简体中文"),
                        (.english, "English")
                    ],
                    selection: languageBinding
                )

                Text("Interface language updates immediately. macOS system menus update on next launch.")
                    .font(OpenLoupeDesign.rowDetailFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .workspaceSectionCard()
        }
        .padding(OpenLoupeDesign.sheetContentInset)
        .frame(width: 440)
        .background(.background)
        .environment(\.locale, languageStore.effectiveLocale)
    }
}

private struct SlideMenuCommands: Commands {
    @FocusedValue(\.slideController) private var controller
    @Environment(\.openWindow) private var openWindow
    private var languageStore = AppLanguageStore.shared

    private func t(_ key: String) -> String {
        languageStore.string(key)
    }

    var body: some Commands {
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

            Button(t("Copy Screenshot")) {
                controller?.capture.captureToClipboard()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(controller?.metadata == nil || !(controller?.capture.canCaptureCurrentSelection ?? false))

            Button(t((controller?.capture.isOverlayActive ?? false) ? "Close Region Capture" : "Region & Fixed-Size Capture")) {
                controller?.capture.toggleOverlay()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(controller?.metadata == nil)

            Button(t("Choose Screenshot Folder…")) {
                _ = controller?.capture.chooseSaveFolder()
            }
            .disabled(controller == nil)

            Divider()

            Button(t("Export Snapshot…")) {
                controller?.showExportSheet = true
            }
            .keyboardShortcut("e", modifiers: [.command])
            .disabled(controller?.metadata == nil)

            Divider()

            Button(t("Close Slide")) {
                controller?.closeSlide()
            }
            .keyboardShortcut("w", modifiers: [.command, .option])
            .disabled(controller?.metadata == nil)
        }

        CommandMenu(t("View")) {
            Button(t("Back to Recent Slides")) {
                controller?.closeSlide()
            }
            .keyboardShortcut("[", modifiers: [.command])
            .disabled(controller?.metadata == nil)

            Divider()

            Button(t("Zoom In")) {
                controller?.zoom(by: 1.5)
            }
            .keyboardShortcut("+", modifiers: [.command])
            .disabled(controller?.metadata == nil)

            Button(t("Zoom Out")) {
                controller?.zoom(by: 0.667)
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

            Divider()

            ForEach(SlideDocumentController.defaultMagnificationPresets, id: \.self) { preset in
                Button("\(Int(preset))×") {
                    controller?.zoomToMagnification(preset)
                }
                .disabled(controller?.metadata == nil)
            }

            Divider()

            Button(t((controller?.showInspector ?? false) ? "Hide Inspector" : "Show Inspector")) {
                controller?.showInspector.toggle()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(controller?.metadata == nil)

            Button(t((controller?.showMinimap ?? true) ? "Hide Minimap" : "Show Minimap")) {
                controller?.showMinimap.toggle()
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
            SlideMenuCommands()
        }

        Settings {
            OpenLoupeSettingsView()
        }
    }
}
