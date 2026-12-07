import AppKit
import SwiftUI

@main
struct OpenLoupeApp: App {
    @State private var controller = SlideDocumentController()

    var body: some Scene {
        WindowGroup("OpenLoupe") {
            ContentView(controller: controller)
                .onOpenURL { url in
                    controller.openSlide(at: url)
                }
                .handlesExternalEvents(preferring: Set(["*"]), allowing: Set(["*"]))
        }
        .handlesExternalEvents(matching: Set(["*"]))
        .defaultSize(width: 1280, height: 820)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Slide…") {
                    controller.openPanelForFile()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("Open MRXS Folder…") {
                    controller.openPanelForFolder()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])

                Divider()

                Button("Export Snapshot…") {
                    controller.showExportSheet = true
                }
                .keyboardShortcut("e", modifiers: [.command])
                .disabled(controller.metadata == nil)

                Divider()

                Button("Close Slide") {
                    controller.closeSlide()
                }
                .keyboardShortcut("w", modifiers: [.command, .option])
                .disabled(controller.metadata == nil)
            }

            CommandMenu("View") {
                Button("Zoom In") {
                    controller.zoom(by: 1.5)
                }
                .keyboardShortcut("+", modifiers: [.command])
                .disabled(controller.metadata == nil)

                Button("Zoom Out") {
                    controller.zoom(by: 0.667)
                }
                .keyboardShortcut("-", modifiers: [.command])
                .disabled(controller.metadata == nil)

                Button("Fit Slide to Window") {
                    controller.fitToWindow()
                }
                .keyboardShortcut("0", modifiers: [.command])
                .disabled(controller.metadata == nil)

                Button("Actual Pixels (1:1)") {
                    controller.zoomTo1To1()
                }
                .keyboardShortcut("1", modifiers: [.command])
                .disabled(controller.metadata == nil)

                Divider()

                Button(controller.showInspector ? "Hide Inspector" : "Show Inspector") {
                    controller.showInspector.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(controller.metadata == nil)

                Button(controller.showMinimap ? "Hide Minimap" : "Show Minimap") {
                    controller.showMinimap.toggle()
                }
                .keyboardShortcut("m", modifiers: [])
                .disabled(controller.metadata == nil)

                Button(controller.showHUD ? "Hide HUD Overlays" : "Show HUD Overlays") {
                    controller.showHUD.toggle()
                }
                .keyboardShortcut("h", modifiers: [])
                .disabled(controller.metadata == nil)
            }
        }
    }
}
