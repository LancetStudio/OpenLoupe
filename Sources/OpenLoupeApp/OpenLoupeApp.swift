import AppKit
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

    var body: some View {
        ContentView(controller: controller)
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

private struct SlideMenuCommands: Commands {
    @FocusedValue(\.slideController) private var controller
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Window") {
                openWindow(id: "viewer")
            }
            .keyboardShortcut("n", modifiers: [.command])

            Divider()

            Button("Open Slide…") {
                if let controller {
                    controller.openPanelForFile()
                } else {
                    PendingWindowActionStore.shared.schedule(.openFilePanel)
                    openWindow(id: "viewer")
                }
            }
            .keyboardShortcut("o", modifiers: [.command])

            Button("Open MRXS Folder…") {
                if let controller {
                    controller.openPanelForFolder()
                } else {
                    PendingWindowActionStore.shared.schedule(.openFolderPanel)
                    openWindow(id: "viewer")
                }
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])

            Divider()

            Button("Capture Screenshot") {
                controller?.capture.captureNow()
            }
            .keyboardShortcut("s", modifiers: [.command])
            .disabled(controller?.metadata == nil || !(controller?.capture.canCaptureCurrentSelection ?? false))

            Button("Save Screenshot As…") {
                controller?.capture.captureSaveAs()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(controller?.metadata == nil || !(controller?.capture.canCaptureCurrentSelection ?? false))

            Button("Copy Screenshot") {
                controller?.capture.captureToClipboard()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
            .disabled(controller?.metadata == nil || !(controller?.capture.canCaptureCurrentSelection ?? false))

            Button((controller?.capture.isOverlayActive ?? false) ? "Close Region Capture" : "Region & Fixed-Size Capture") {
                controller?.capture.toggleOverlay()
            }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(controller?.metadata == nil)

            Button("Choose Screenshot Folder…") {
                _ = controller?.capture.chooseSaveFolder()
            }
            .disabled(controller == nil)

            Divider()

            Button("Export Snapshot…") {
                controller?.showExportSheet = true
            }
            .keyboardShortcut("e", modifiers: [.command])
            .disabled(controller?.metadata == nil)

            Divider()

            Button("Close Slide") {
                controller?.closeSlide()
            }
            .keyboardShortcut("w", modifiers: [.command, .option])
            .disabled(controller?.metadata == nil)
        }

        CommandMenu("View") {
            Button("Back to Recent Slides") {
                controller?.closeSlide()
            }
            .keyboardShortcut("[", modifiers: [.command])
            .disabled(controller?.metadata == nil)

            Divider()

            Button("Zoom In") {
                controller?.zoom(by: 1.5)
            }
            .keyboardShortcut("+", modifiers: [.command])
            .disabled(controller?.metadata == nil)

            Button("Zoom Out") {
                controller?.zoom(by: 0.667)
            }
            .keyboardShortcut("-", modifiers: [.command])
            .disabled(controller?.metadata == nil)

            Button("Fit Slide to Window") {
                controller?.fitToWindow()
            }
            .keyboardShortcut("0", modifiers: [.command])
            .disabled(controller?.metadata == nil)

            Button("Actual Pixels (1:1)") {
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

            Button((controller?.showInspector ?? false) ? "Hide Inspector" : "Show Inspector") {
                controller?.showInspector.toggle()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(controller?.metadata == nil)

            Button((controller?.showMinimap ?? true) ? "Hide Minimap" : "Show Minimap") {
                controller?.showMinimap.toggle()
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(controller?.metadata == nil)

            Button((controller?.showHUD ?? true) ? "Hide HUD Overlays" : "Show HUD Overlays") {
                controller?.showHUD.toggle()
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .disabled(controller?.metadata == nil)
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
    }
}
