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
    @State private var capturedOpenRequestID: UInt64?
    @State private var phase: ExportPhase = .idle
    @State private var activeExportRequestID: UInt64 = 0
    @State private var exportError: String?
    @State private var exportTask: Task<Void, Never>?
    @State private var shouldPresentPurchaseOfferOnDisappear = false

    private enum ExportPhase: Equatable {
        case idle
        case rendering
        case encoding
        case committing
    }

    private var isExporting: Bool { phase != .idle }

    private var primaryButtonTitle: LocalizedStringKey {
        switch phase {
        case .idle: return "Export…"
        case .rendering, .encoding: return "Rendering…"
        case .committing: return "Saving…"
        }
    }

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
                        .disabled(!canUseMicrons || isExporting)
                }
            }
            .disabled(isExporting)
            .workspaceSectionCard()

            if let exportError {
                Text(exportError)
                    .font(OpenLoupeDesign.rowDetailFont)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button {
                    guard phase != .committing else { return }
                    activeExportRequestID &+= 1
                    exportTask?.cancel()
                    exportTask = nil
                    phase = .idle
                    dismiss()
                } label: {
                    Text("Cancel")
                        .frame(maxWidth: .infinity)
                }
                .softCapsuleActionButton(controlSize: .large)
                .keyboardShortcut(.cancelAction)
                .disabled(phase == .committing)

                Button {
                    performExport()
                } label: {
                    Text(primaryButtonTitle)
                        .frame(maxWidth: .infinity)
                }
                .prominentCapsuleActionButton(controlSize: .large)
                .keyboardShortcut(.defaultAction)
                .disabled(isExporting || controller.isLoading)
            }
        }
        .padding(OpenLoupeDesign.sheetContentInset)
        .frame(width: 440)
        .background(.background)
        .interactiveDismissDisabled(phase == .committing)
        .onAppear {
            capturedSlideGeneration = controller.slideGeneration
            capturedOpenRequestID = controller.activeOpenRequestID
            capturedRegionSpec = snapshotCurrentRegionSpec()
            exportScope = capturedRegionSpec != nil ? .selectedRegion : .viewport
        }
        .onChange(of: controller.slideGeneration) { _, newGeneration in
            if let captured = capturedSlideGeneration, newGeneration != captured {
                guard phase != .committing else { return }
                activeExportRequestID &+= 1
                exportTask?.cancel()
                exportTask = nil
                phase = .idle
                dismiss()
            }
        }
        .onDisappear {
            #if OPENLOUPE_APPSTORE
            if shouldPresentPurchaseOfferOnDisappear {
                shouldPresentPurchaseOfferOnDisappear = false
                let targetWindowID = controller.windowID
                DispatchQueue.main.async {
                    PurchaseManager.shared.presentOffer(in: .mainWindowOwner(targetWindowID))
                }
            }
            #endif
            guard phase != .committing else { return }
            activeExportRequestID &+= 1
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
        guard phase == .idle,
              !controller.isLoading,
              let capturedGen = capturedSlideGeneration,
              capturedGen == controller.slideGeneration,
              capturedOpenRequestID == controller.activeOpenRequestID,
              let reader = controller.reader,
              let meta = controller.metadata else {
            exportError = AppLanguageStore.shared.string("Selection is no longer valid for this slide.")
            return
        }

        #if OPENLOUPE_APPSTORE
        guard PurchaseManager.shared.checkAccessNow() else {
            shouldPresentPurchaseOfferOnDisappear = true
            dismiss()
            return
        }
        #endif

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

        // Freeze immutable export settings before modal NSSavePanel runs.
        let frozenSettings = controller.channelSettings
        let frozenAsTIFF = (exportFormat == .tiff)
        let frozenDrawBar = includeScaleBar && canUseMicrons

        let panel = NSSavePanel()
        panel.allowedContentTypes = [frozenAsTIFF ? .tiff : .png]
        let ext = frozenAsTIFF ? "tiff" : "png"
        let safeStem = SlideCaptureGeometry.sanitizeFilenameStem(meta.title)
        panel.nameFieldStringValue = "\(safeStem)_\(suffix).\(ext)"
        guard panel.runModal() == .OK, let destURL = panel.url else { return }

        guard controller.slideGeneration == capturedGen,
              !controller.isLoading,
              controller.reader != nil,
              controller.activeOpenRequestID == capturedOpenRequestID else {
            exportError = AppLanguageStore.shared.string("Selection is no longer valid for this slide.")
            return
        }

        activeExportRequestID &+= 1
        let requestID = activeExportRequestID
        phase = .rendering
        exportError = nil
        exportTask?.cancel()

        exportTask = Task {
            do {
                // Phase 1 (cancellable): composite region off-main.
                let cg = try await Self.runCancellableRender(
                    reader: reader,
                    rectL0: rectL0,
                    finalSize: finalSize,
                    settings: frozenSettings,
                    drawBar: frozenDrawBar
                )
                guard !Task.isCancelled,
                      requestID == activeExportRequestID,
                      capturedGen == controller.slideGeneration,
                      !controller.isLoading else {
                    if requestID == activeExportRequestID {
                        phase = .idle
                        exportTask = nil
                    }
                    return
                }

                // Phase 2 (cancellable): encode lossless PNG/TIFF bytes in memory before touching disk.
                phase = .encoding
                let encodedData = try await Self.runCancellableEncode(cg: cg, asTIFF: frozenAsTIFF)

                // Synchronous MainActor commit barrier: once crossed, UI locks out Cancel/Esc and atomic write runs uncancelled.
                guard !Task.isCancelled,
                      requestID == activeExportRequestID,
                      capturedGen == controller.slideGeneration,
                      !controller.isLoading else {
                    if requestID == activeExportRequestID {
                        phase = .idle
                        exportTask = nil
                    }
                    return
                }
                #if OPENLOUPE_APPSTORE
                guard PurchaseManager.shared.checkAccessNow() else {
                    phase = .idle
                    exportTask = nil
                    shouldPresentPurchaseOfferOnDisappear = true
                    dismiss()
                    return
                }
                #endif
                phase = .committing
                controller.isExportCommitting = true

                // Phase 3 (uncancellable atomic commit): closing or switching slides cannot corrupt destination file.
                let commitTask = Task.detached(priority: .userInitiated) {
                    try SlideCompositor.writeEncodedImageAtomically(encodedData, to: destURL)
                }
                defer {
                    controller.isExportCommitting = false
                }
                try await commitTask.value

                phase = .idle
                exportTask = nil
                dismiss()
            } catch is CancellationError {
                if requestID == activeExportRequestID {
                    phase = .idle
                    exportTask = nil
                }
            } catch {
                if requestID == activeExportRequestID {
                    phase = .idle
                    exportTask = nil
                    exportError = error.localizedDescription
                }
            }
        }
    }

    private nonisolated static func runCancellableRender(
        reader: any SlideReader,
        rectL0: CGRect,
        finalSize: CGSize,
        settings: [ChannelDisplaySetting],
        drawBar: Bool
    ) async throws -> CGImage {
        let detached = Task.detached(priority: .userInitiated) { () async throws -> CGImage in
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
            return cg
        }
        return try await withTaskCancellationHandler {
            try await detached.value
        } onCancel: {
            detached.cancel()
        }
    }

    private nonisolated static func runCancellableEncode(
        cg: CGImage,
        asTIFF: Bool
    ) async throws -> Data {
        let detached = Task.detached(priority: .userInitiated) { () async throws -> Data in
            try Task.checkCancellation()
            let data = try SlideCompositor.encodeImageData(cg, asTIFF: asTIFF)
            try Task.checkCancellation()
            return data
        }
        return try await withTaskCancellationHandler {
            try await detached.value
        } onCancel: {
            detached.cancel()
        }
    }
}
