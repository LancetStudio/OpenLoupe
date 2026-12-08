import AppKit
import OpenLoupeCore
import SwiftUI
import UniformTypeIdentifiers

struct ExportSnapshotSheet: View {
    var controller: SlideDocumentController
    @Environment(\.dismiss) private var dismiss

    @State private var scaleMultiplier: Double = 2.0
    @State private var exportFormat: ExportFormat = .png
    @State private var includeScaleBar: Bool = true
    @State private var isExporting = false
    @State private var exportError: String?

    enum ExportFormat: String, CaseIterable, Identifiable {
        case png = "PNG (Lossless)"
        case tiff = "TIFF (Lossless)"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: OpenLoupeDesign.sectionSpacing) {
            Text("Export Current View")
                .font(OpenLoupeDesign.workspaceTitleFont)

            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Resolution")
                        .font(OpenLoupeDesign.rowDetailFont)
                        .foregroundStyle(.secondary)
                    Picker("Resolution", selection: $scaleMultiplier) {
                        Text(String(format: NSLocalizedString("1× Viewport (%@)", comment: ""), outputPixelSize(1.0))).tag(1.0)
                        Text(String(format: NSLocalizedString("2× High-DPI (%@)", comment: ""), outputPixelSize(2.0))).tag(2.0)
                        Text(String(format: NSLocalizedString("4× Publication (%@)", comment: ""), outputPixelSize(4.0))).tag(4.0)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("File Format")
                        .font(OpenLoupeDesign.rowDetailFont)
                        .foregroundStyle(.secondary)
                    CapsuleSegmentedControl(
                        options: [
                            (.png, "PNG (Lossless)"),
                            (.tiff, "TIFF (Lossless)")
                        ],
                        selection: $exportFormat
                    )
                }

                HStack {
                    Text("Include Calibrated Scale Bar")
                        .font(OpenLoupeDesign.rowTitleFont)
                    Spacer()
                    Toggle("", isOn: $includeScaleBar)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(OpenLoupeDesign.enabledSwitchTint)
                        .disabled(controller.metadata?.micronsPerPixelX == nil)
                }
            }
            .workspaceSectionCard()

            if let exportError {
                Text(exportError)
                    .font(OpenLoupeDesign.rowDetailFont)
                    .foregroundStyle(.red)
            }

            HStack(spacing: 10) {
                Button("Cancel") { dismiss() }
                    .buttonStyle(SoftCapsuleButtonStyle(height: 38))
                    .keyboardShortcut(.cancelAction)

                Button {
                    performExport()
                } label: {
                    Text(isExporting ? "Rendering…" : "Export…")
                }
                .buttonStyle(ProminentCapsuleButtonStyle(height: 38))
                .keyboardShortcut(.defaultAction)
                .disabled(isExporting)
            }
        }
        .padding(OpenLoupeDesign.sheetContentInset)
        .frame(width: 440)
        .background(.background)
    }

    private func resolvedPixelDimensions(for factor: Double) -> (width: Int, height: Int) {
        let baseSize = controller.canvasPointSize.width > 10 && controller.canvasPointSize.height > 10
            ? controller.canvasPointSize
            : CGSize(width: 1200, height: 800)
        let backing = max(1.0, controller.backingScaleFactor)
        let maxEdge = 8192.0
        var outW = max(1.0, Double(baseSize.width) * backing * factor)
        var outH = max(1.0, Double(baseSize.height) * backing * factor)
        let largest = max(outW, outH)
        if largest > maxEdge {
            let ratio = maxEdge / largest
            outW *= ratio
            outH *= ratio
        }
        return (max(1, Int(outW.rounded())), max(1, Int(outH.rounded())))
    }

    private func outputPixelSize(_ factor: Double) -> String {
        let dims = resolvedPixelDimensions(for: factor)
        return "\(dims.width) × \(dims.height) px"
    }

    private func performExport() {
        guard let reader = controller.reader, let meta = controller.metadata else { return }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [exportFormat == .tiff ? .tiff : .png]
        let ext = exportFormat == .tiff ? "tiff" : "png"
        panel.nameFieldStringValue = "\(meta.title)_snapshot.\(ext)"
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        let effectiveCanvas = controller.canvasPointSize.width > 10 && controller.canvasPointSize.height > 10
            ? controller.canvasPointSize
            : CGSize(width: 1200, height: 800)
        let rectL0 = controller.viewport.visibleLevel0Rect(viewSize: effectiveCanvas)
        let dims = resolvedPixelDimensions(for: scaleMultiplier)
        let finalSize = CGSize(width: dims.width, height: dims.height)
        let settings = controller.channelSettings
        let asTIFF = (exportFormat == .tiff)
        let drawBar = includeScaleBar

        isExporting = true
        exportError = nil

        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    guard let cg = try await SlideCompositor.renderRegion(
                        reader: reader,
                        rectInLevel0: rectL0,
                        outputSize: finalSize,
                        channelSettings: settings,
                        includeScaleBar: drawBar
                    ) else {
                        throw SlideError.decodingFailure("Could not render export region")
                    }
                    try SlideCompositor.exportImage(cg, to: destURL, asTIFF: asTIFF)
                }.value
                isExporting = false
                dismiss()
            } catch {
                isExporting = false
                exportError = error.localizedDescription
            }
        }
    }
}
