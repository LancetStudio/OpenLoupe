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
    @State private var exportScope: ExportScope = .viewport
    @State private var capturedRegionSpec: CaptureTargetSpec?
    @State private var capturedSlideGeneration: UInt64?
    @State private var isExporting = false
    @State private var exportError: String?
    @State private var exportTask: Task<Void, Never>?

    enum ExportScope: String, CaseIterable, Identifiable {
        case viewport
        case selectedRegion
        var id: String { rawValue }
    }

    enum ExportFormat: String, CaseIterable, Identifiable {
        case png = "PNG (Lossless)"
        case tiff = "TIFF (Lossless)"
        var id: String { rawValue }
    }

    private var canUseMicrons: Bool {
        controller.capture.canUseMicrons
    }

    private var scaleBarToggleBinding: Binding<Bool> {
        Binding(
            get: { canUseMicrons && includeScaleBar },
            set: { includeScaleBar = $0 }
        )
    }

    private func snapshotCurrentRegionSpec() -> CaptureTargetSpec? {
        guard controller.capture.isOverlayActive, controller.capture.mode != .viewport else { return nil }
        return controller.capture.resolvedTargetSpec(forceViewport: false, requireValidDrafts: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: OpenLoupeDesign.sectionSpacing) {
            Text(exportScope == .selectedRegion && capturedRegionSpec != nil ? "Export Selected Region" : "Export Current View")
                .font(OpenLoupeDesign.workspaceTitleFont)

            VStack(alignment: .leading, spacing: 14) {
                if capturedRegionSpec != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Capture Scope")
                            .font(OpenLoupeDesign.rowDetailFont)
                            .foregroundStyle(.secondary)
                        Picker("Capture Scope", selection: $exportScope) {
                            Text("Current View").tag(ExportScope.viewport)
                            Text("Selected Region").tag(ExportScope.selectedRegion)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                }

                if exportScope == .selectedRegion, let spec = capturedRegionSpec {
                    HStack {
                        Text("Output Dimensions")
                            .font(OpenLoupeDesign.rowDetailFont)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(spec.outputWidth) × \(spec.outputHeight) px")
                            .font(OpenLoupeDesign.rowDetailFont.monospacedDigit().weight(.medium))
                    }
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Resolution")
                            .font(OpenLoupeDesign.rowDetailFont)
                            .foregroundStyle(.secondary)
                        Picker("Resolution", selection: $scaleMultiplier) {
                            Text(AppLanguageStore.shared.format("1× Viewport (%@)", outputPixelSize(1.0))).tag(1.0)
                            Text(AppLanguageStore.shared.format("2× High-DPI (%@)", outputPixelSize(2.0))).tag(2.0)
                            Text(AppLanguageStore.shared.format("4× Publication (%@)", outputPixelSize(4.0))).tag(4.0)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("File Format")
                        .font(OpenLoupeDesign.rowDetailFont)
                        .foregroundStyle(.secondary)
                    Picker("File Format", selection: $exportFormat) {
                        Text("PNG (Lossless)").tag(ExportFormat.png)
                        Text("TIFF (Lossless)").tag(ExportFormat.tiff)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                HStack {
                    Text("Include Calibrated Scale Bar")
                        .font(OpenLoupeDesign.rowTitleFont)
                    Spacer()
                    Toggle("Include Calibrated Scale Bar", isOn: scaleBarToggleBinding)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(OpenLoupeDesign.enabledSwitchTint)
                        .disabled(!canUseMicrons)
                }
            }
            .workspaceSectionCard()

            if let exportError {
                Text(exportError)
                    .font(OpenLoupeDesign.rowDetailFont)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    exportTask?.cancel()
                    exportTask = nil
                    isExporting = false
                    dismiss()
                } label: {
                    Text("Cancel")
                        .frame(maxWidth: .infinity)
                }
                .softCapsuleActionButton(controlSize: .large)
                .keyboardShortcut(.cancelAction)

                Button {
                    performExport()
                } label: {
                    Text(isExporting ? "Rendering…" : "Export…")
                        .frame(maxWidth: .infinity)
                }
                .prominentCapsuleActionButton(controlSize: .large)
                .keyboardShortcut(.defaultAction)
                .disabled(isExporting)
            }
        }
        .padding(OpenLoupeDesign.sheetContentInset)
        .frame(width: 440)
        .background(.background)
        .onAppear {
            capturedSlideGeneration = controller.slideGeneration
            capturedRegionSpec = snapshotCurrentRegionSpec()
            exportScope = capturedRegionSpec != nil ? .selectedRegion : .viewport
        }
        .onChange(of: controller.slideGeneration) { _, newGeneration in
            if let captured = capturedSlideGeneration, newGeneration != captured {
                exportTask?.cancel()
                exportTask = nil
                isExporting = false
                dismiss()
            }
        }
        .onDisappear {
            exportTask?.cancel()
            exportTask = nil
        }
    }

    private func resolvedPixelDimensions(for factor: Double) -> (width: Int, height: Int) {
        SlideCaptureGeometry.viewportOutputDimensions(
            canvasPointSize: controller.canvasPointSize,
            backingScaleFactor: controller.backingScaleFactor,
            scaleMultiplier: factor
        )
    }

    private func outputPixelSize(_ factor: Double) -> String {
        let dims = resolvedPixelDimensions(for: factor)
        return "\(dims.width) × \(dims.height) px"
    }

    private func performExport() {
        guard let capturedGen = capturedSlideGeneration,
              capturedGen == controller.slideGeneration,
              let reader = controller.reader,
              let meta = controller.metadata else {
            exportError = AppLanguageStore.shared.string("Selection is no longer valid for this slide.")
            return
        }

        let rectL0: CGRect
        let finalSize: CGSize
        let suffix: String
        if exportScope == .selectedRegion {
            guard let spec = capturedRegionSpec else {
                exportError = AppLanguageStore.shared.string("Selection is no longer valid for this slide.")
                return
            }
            rectL0 = spec.level0Rect
            finalSize = CGSize(width: spec.outputWidth, height: spec.outputHeight)
            suffix = spec.descriptor
        } else {
            let effectiveCanvas = controller.canvasPointSize.width > 10 && controller.canvasPointSize.height > 10
                ? controller.canvasPointSize
                : CGSize(width: 1200, height: 800)
            rectL0 = controller.viewport.visibleLevel0Rect(viewSize: effectiveCanvas)
            let dims = resolvedPixelDimensions(for: scaleMultiplier)
            finalSize = CGSize(width: dims.width, height: dims.height)
            suffix = "snapshot"
        }

        let panel = NSSavePanel()
        panel.allowedContentTypes = [exportFormat == .tiff ? .tiff : .png]
        let ext = exportFormat == .tiff ? "tiff" : "png"
        let safeStem = SlideCaptureGeometry.sanitizeFilenameStem(meta.title)
        panel.nameFieldStringValue = "\(safeStem)_\(suffix).\(ext)"
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        guard controller.slideGeneration == capturedGen, controller.reader != nil else {
            exportError = AppLanguageStore.shared.string("Selection is no longer valid for this slide.")
            return
        }

        let settings = controller.channelSettings
        let asTIFF = (exportFormat == .tiff)
        let drawBar = includeScaleBar && canUseMicrons

        isExporting = true
        exportError = nil
        exportTask?.cancel()

        exportTask = Task {
            do {
                try await Self.runOffMainExport(
                    reader: reader,
                    rectL0: rectL0,
                    finalSize: finalSize,
                    settings: settings,
                    drawBar: drawBar,
                    destURL: destURL,
                    asTIFF: asTIFF
                )
                guard !Task.isCancelled else { return }
                isExporting = false
                exportTask = nil
                dismiss()
            } catch is CancellationError {
                isExporting = false
                exportTask = nil
            } catch {
                isExporting = false
                exportTask = nil
                exportError = error.localizedDescription
            }
        }
    }

    private nonisolated static func runOffMainExport(
        reader: any SlideReader,
        rectL0: CGRect,
        finalSize: CGSize,
        settings: [ChannelDisplaySetting],
        drawBar: Bool,
        destURL: URL,
        asTIFF: Bool
    ) async throws {
        try Task.checkCancellation()
        guard let cg = try await SlideCompositor.renderRegion(
            reader: reader,
            rectInLevel0: rectL0,
            outputSize: finalSize,
            channelSettings: settings,
            includeScaleBar: drawBar
        ) else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("Could not render export region."))
        }
        try Task.checkCancellation()
        try SlideCompositor.exportImage(cg, to: destURL, asTIFF: asTIFF)
    }
}
