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
        VStack(alignment: .leading, spacing: 16) {
            Text("Export Current View")
                .font(.title3.weight(.semibold))

            Form {
                Picker("Resolution", selection: $scaleMultiplier) {
                    Text(String(format: NSLocalizedString("1× Viewport (%@)", comment: ""), outputPixelSize(1.0))).tag(1.0)
                    Text(String(format: NSLocalizedString("2× High-DPI (%@)", comment: ""), outputPixelSize(2.0))).tag(2.0)
                    Text(String(format: NSLocalizedString("4× Publication (%@)", comment: ""), outputPixelSize(4.0))).tag(4.0)
                }

                Picker("File Format", selection: $exportFormat) {
                    ForEach(ExportFormat.allCases) { fmt in
                        Text(LocalizedStringKey(fmt.rawValue)).tag(fmt)
                    }
                }

                Toggle("Include Calibrated Scale Bar", isOn: $includeScaleBar)
                    .disabled(controller.metadata?.micronsPerPixelX == nil)
            }
            .formStyle(.grouped)

            if let exportError {
                Text(exportError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isExporting ? "Rendering…" : "Export…") {
                    performExport()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isExporting)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func outputPixelSize(_ factor: Double) -> String {
        let w = min(8192, max(1, Int((Double(controller.canvasPointSize.width) * factor).rounded())))
        let h = min(8192, max(1, Int((Double(controller.canvasPointSize.height) * factor).rounded())))
        return "\(w) × \(h) px"
    }

    private func performExport() {
        guard let reader = controller.reader, let meta = controller.metadata else { return }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [exportFormat == .tiff ? .tiff : .png]
        let ext = exportFormat == .tiff ? "tiff" : "png"
        panel.nameFieldStringValue = "\(meta.title)_snapshot.\(ext)"
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        let rectL0 = controller.viewport.visibleLevel0Rect(viewSize: controller.canvasPointSize)
        let maxEdge = 8192.0
        var outW = max(1.0, Double(controller.canvasPointSize.width) * scaleMultiplier)
        var outH = max(1.0, Double(controller.canvasPointSize.height) * scaleMultiplier)
        let largest = max(outW, outH)
        if largest > maxEdge {
            let ratio = maxEdge / largest
            outW *= ratio
            outH *= ratio
        }
        let finalSize = CGSize(width: outW, height: outH)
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
