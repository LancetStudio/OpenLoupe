import OpenLoupeCore
import SwiftUI
import UniformTypeIdentifiers

/// Captured at the export tap, before presenting a sheet can resize the canvas.
struct MobileSnapshot: Identifiable, Sendable {
    let id = UUID()
    let generation: UInt64
    let requestID: UInt64
    let reader: any SlideReader
    let viewport: CaptureTargetSpec
    let selection: CaptureTargetSpec?
    let fixedUnit: FixedCaptureUnit?
    let channels: [ChannelDisplaySetting]
    let brightfield: BrightfieldDisplaySetting
    let pixelScale: Double

    @MainActor
    init?(controller: SlideDocumentController) {
        let capture = controller.capture
        guard let reader = controller.reader, capture.canCaptureCurrentSelection,
              let view = capture.resolvedTargetSpec(forceViewport: true),
              let target = capture.resolvedTargetSpec() else { return nil }
        self.reader = reader
        viewport = view
        selection = capture.isOverlayActive && capture.mode != .viewport ? target : nil
        fixedUnit = capture.isOverlayActive && capture.mode == .fixedSize ? capture.effectiveFixedUnit : nil
        generation = controller.slideGeneration
        requestID = controller.activeOpenRequestID
        channels = controller.channelSettings
        brightfield = controller.brightfieldSettings
        pixelScale = controller.physicalPixelsPerLevel0
    }

    nonisolated func encode(rect: CGRect, size: CGSize, format: CaptureFileFormat, scaleBar: Bool) async throws -> Data {
        try Task.checkCancellation()
        guard let image = try await SlideCompositor.renderRegion(
            reader: reader, rectInLevel0: rect, outputSize: size,
            channelSettings: channels, brightfieldSettings: brightfield, includeScaleBar: scaleBar
        ) else {
            throw SlideError.decodingFailure(OpenLoupeLocalization.string("Could not render export region."))
        }
        try Task.checkCancellation()
        return try SlideCompositor.encodeImageData(image, asTIFF: format.isTIFF, metadata: reader.metadata, rectInLevel0: rect)
    }
}

/// Keep edits local until the export destination confirms a successful save.
@MainActor
struct MobileExportOptions {
    var format: CaptureFileFormat
    var regionResolution: RegionResolutionPreset
    var micronsResolution: MicronsResolutionPreset
    var includeScaleBar: Bool

    init(_ capture: SlideCaptureController) {
        format = capture.format
        regionResolution = capture.regionResolution
        micronsResolution = capture.micronsResolution
        includeScaleBar = capture.includeScaleBar
    }

    func commit(to capture: SlideCaptureController, unit: FixedCaptureUnit?, calibrated: Bool) {
        capture.format = format
        if unit == .microns { capture.micronsResolution = micronsResolution }
        if unit == nil { capture.regionResolution = regionResolution }
        if calibrated { capture.includeScaleBar = includeScaleBar }
    }
}

struct MobileExport: View {
    @State private var options: MobileExportOptions
    @State private var fileNameStem: String

    init(controller: SlideDocumentController, snapshot: MobileSnapshot) {
        self.controller = controller
        self.snapshot = snapshot
        let initialOptions = MobileExportOptions(controller.capture)
        _options = State(initialValue: initialOptions)
        let defaultStem = SlideCaptureGeometry.sanitizeFilenameStem(
            snapshot.reader.metadata.title,
            reserving: "_snapshot.\(initialOptions.format.fileExtension)"
        ) + "_snapshot"
        _fileNameStem = State(initialValue: defaultStem)
    }

    let controller: SlideDocumentController
    let snapshot: MobileSnapshot
    @Environment(\.dismiss) private var dismiss
    @State private var useViewport = false
    private var target: CaptureTargetSpec { useViewport ? snapshot.viewport : snapshot.selection ?? snapshot.viewport }
    private var fixedUnit: FixedCaptureUnit? { useViewport ? nil : snapshot.fixedUnit }
    @State private var work: Task<Void, Never>?
    @State private var activeAction: ExportAction?
    @State private var pendingSaveData: Data?
    @State private var choosingFolder = false
    @State private var isCommittingToFiles = false
    @State private var shareFileURL: URL?
    @State private var errorContent: SlideDocumentController.LocalizedDisplayContent?
    private var errorMessage: String? { errorContent?.resolved() }

    private enum ExportAction {
        case saveToFiles
        case share
    }

    private var scaleBarWillFit: Bool {
        guard target.physicalMicrons != nil,
              let mpp0 = snapshot.reader.metadata.micronsPerPixelX, mpp0 > 0 else { return false }
        let outW = Int(output.width)
        let outH = Int(output.height)
        guard outW > 0, outH > 0 else { return false }
        let outputMPP = mpp0 * (Double(target.level0Rect.width) / Double(outW))
        return SlideCompositor.canFitScaleBar(outputWidth: outW, outputHeight: outH, micronsPerPixel: outputMPP)
    }

    private var output: CGSize {
        let dims: (width: Int, height: Int)
        let meta = snapshot.reader.metadata
        if fixedUnit == .pixels {
            return CGSize(width: target.outputWidth, height: target.outputHeight)
        } else if fixedUnit == .microns, let physical = target.physicalMicrons, let mpp = meta.micronsPerPixelX {
            dims = SlideCaptureGeometry.micronsOutputDimensions(
                widthMicrons: physical.width, heightMicrons: physical.height,
                micronsPerPixelX: mpp, micronsPerPixelY: meta.micronsPerPixelY,
                preset: options.micronsResolution, maxEdge: CaptureStorage.limit)
        } else {
            dims = SlideCaptureGeometry.freeRegionOutputDimensions(
                rectInLevel0: target.level0Rect, viewportScale: snapshot.pixelScale, backingScaleFactor: 1,
                preset: options.regionResolution, maxEdge: CaptureStorage.limit)
        }
        return CGSize(width: dims.width, height: dims.height)
    }

    private var isOutputScaledDownToLimit: Bool {
        let meta = snapshot.reader.metadata
        let requestedLongEdge: Double
        if fixedUnit == .pixels {
            return false
        } else if fixedUnit == .microns, let physical = target.physicalMicrons, let mppX = meta.micronsPerPixelX, mppX > 0 {
            if let targetLong = options.micronsResolution.targetLongEdge {
                requestedLongEdge = Double(targetLong)
            } else {
                let mppY = meta.micronsPerPixelY ?? mppX
                requestedLongEdge = max(physical.width / mppX, physical.height / max(mppY, 1e-6))
            }
        } else {
            let std = target.level0Rect.standardized
            switch options.regionResolution {
            case .screen1x: requestedLongEdge = max(Double(std.width), Double(std.height)) * snapshot.pixelScale
            case .screen2x: requestedLongEdge = max(Double(std.width), Double(std.height)) * snapshot.pixelScale * 2.0
            case .screen4x: requestedLongEdge = max(Double(std.width), Double(std.height)) * snapshot.pixelScale * 4.0
            case .native1to1: requestedLongEdge = max(Double(std.width), Double(std.height))
            }
        }
        return requestedLongEdge > Double(CaptureStorage.limit) + 0.5
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if snapshot.selection != nil {
                        Picker("Export Scope", selection: $useViewport) {
                            Text("Selected Region").tag(false)
                            Text("Current View").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                    Picker("File Format", selection: $options.format) {
                        Text("PNG").tag(CaptureFileFormat.png)
                        Text("TIFF").tag(CaptureFileFormat.tiff)
                    }
                    LabeledContent("File Name") {
                        HStack(spacing: 2) {
                            TextField("File Name", text: $fileNameStem)
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Text(verbatim: ".\(options.format.fileExtension)")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .accessibilityHidden(true)
                        }
                    }
                    if fixedUnit == .microns {
                        Picker("Resolution", selection: $options.micronsResolution) {
                            Text("Actual Pixels (1:1)").tag(MicronsResolutionPreset.native1to1)
                            Text("Long Edge 1024 px").tag(MicronsResolutionPreset.longEdge1024)
                            Text("Long Edge 2048 px").tag(MicronsResolutionPreset.longEdge2048)
                            Text("Long Edge 4096 px").tag(MicronsResolutionPreset.longEdge4096)
                        }
                    } else if fixedUnit == nil {
                        Picker("Resolution", selection: $options.regionResolution) {
                            Text("1×").tag(RegionResolutionPreset.screen1x)
                            Text("2×").tag(RegionResolutionPreset.screen2x)
                            Text("4×").tag(RegionResolutionPreset.screen4x)
                            Text("Actual Pixels (1:1)").tag(RegionResolutionPreset.native1to1)
                        }
                    }
                    LabeledContent("Output Dimensions") {
                        Text(verbatim: "\(Int(output.width)) × \(Int(output.height)) px").monospacedDigit()
                    }
                    if isOutputScaledDownToLimit {
                        Label("Scaled down to the maximum output size.", systemImage: "info.circle")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let physical = target.physicalMicrons {
                        LabeledContent("Physical Size") {
                            Text(verbatim: "\(SlideCaptureGeometry.formatMicrons(physical.width)) × \(SlideCaptureGeometry.formatMicrons(physical.height)) µm")
                                .monospacedDigit()
                        }
                        Toggle("Include Calibrated Scale Bar", isOn: $options.includeScaleBar)
                            .tint(OpenLoupeDesign.switchTint)
                        if options.includeScaleBar && !scaleBarWillFit {
                            Label("Output size is too small to fit a calibrated scale bar.", systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("The longest edge is limited to 4096 pixels.")
                }

                Section {
                    Button {
                        render(for: .saveToFiles)
                    } label: {
                        if work != nil && activeAction == .saveToFiles { ProgressView("Rendering…") }
                        else { Label("Save to Files", systemImage: "folder") }
                    }
                    .accessibilityIdentifier("export.save")

                    Button {
                        render(for: .share)
                    } label: {
                        if work != nil && activeAction == .share { ProgressView("Rendering…") }
                        else { Label("Share…", systemImage: "square.and.arrow.up") }
                    }
                    .accessibilityIdentifier("export.share")

                    if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
                }
            }
            .disabled(work != nil || choosingFolder || shareFileURL != nil)
            .navigationTitle(snapshot.selection == nil || useViewport ? "Export Current View" : "Export Selected Region")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .cancel) { work?.cancel(); cleanupShareFile(); pendingSaveData = nil; dismiss() }
                        .disabled(isCommittingToFiles)
                }
            }
        }
        .interactiveDismissDisabled(isCommittingToFiles)
        .sheet(isPresented: Binding(
            get: { shareFileURL != nil },
            set: { if !$0 { cleanupShareFile() } }
        )) {
            if let shareURL = shareFileURL {
                MobileActivityShareView(activityItems: [shareURL]) { completed, error in
                    cleanupShareFile()
                    if let _ = error {
                        errorContent = .key("Couldn’t share the image. Try again.")
                        return
                    }
                    if completed {
                        if controller.slideGeneration == snapshot.generation {
                            options.commit(to: controller.capture, unit: fixedUnit, calibrated: target.physicalMicrons != nil)
                        }
                        dismiss()
                    }
                }
                .ignoresSafeArea()
            }
        }
        .fileImporter(
            isPresented: $choosingFolder,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let folderURL = urls.first, let data = pendingSaveData, isCurrent else {
                    pendingSaveData = nil
                    if !isCurrent { dismiss() }
                    return
                }
                pendingSaveData = nil
                let folderToken = SecurityScopedToken(url: folderURL)
                let chosenStem = fileNameStem
                let fileExt = options.format.fileExtension
                let sourceURL = snapshot.reader.metadata.sourceURL
                activeAction = .saveToFiles
                isCommittingToFiles = true
                controller.isExportCommitting = true
                let commitTask = Task.detached(priority: .userInitiated) { () throws -> URL in
                    defer { folderToken.release() }
                    return try SlideCaptureGeometry.writeSafeExportImageData(
                        data,
                        in: folderURL,
                        preferredStem: chosenStem,
                        fileExtension: fileExt,
                        sourceSlideURL: sourceURL
                    )
                }
                work = Task {
                    defer {
                        work = nil
                        activeAction = nil
                        isCommittingToFiles = false
                        controller.isExportCommitting = false
                    }
                    do {
                        _ = try await commitTask.value
                        if controller.slideGeneration == snapshot.generation {
                            options.commit(to: controller.capture, unit: fixedUnit, calibrated: target.physicalMicrons != nil)
                        }
                        dismiss()
                    } catch SlideCaptureGeometry.SafeExportError.conflictsWithSourceSlide {
                        errorContent = .key("Choose a different file name or folder so the currently open slide is not overwritten.")
                    } catch {
                        errorContent = .error(error)
                    }
                }
            case .failure(let error):
                pendingSaveData = nil
                if (error as? CocoaError)?.code != .userCancelled { errorContent = .error(error) }
            }
        } onCancellation: {
            pendingSaveData = nil
        }
        .onDisappear {
            if !isCommittingToFiles {
                work?.cancel()
                pendingSaveData = nil
                cleanupShareFile()
            }
        }
    }

    private func cleanupShareFile() {
        if let url = shareFileURL {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            shareFileURL = nil
        }
    }

    private var isCurrent: Bool {
        !controller.isLoading && controller.slideGeneration == snapshot.generation
            && controller.activeOpenRequestID == snapshot.requestID && PurchaseManager.shared.checkAccessNow()
    }

    private func render(for action: ExportAction) {
        guard work == nil, isCurrent else { dismiss(); return }
        errorContent = nil
        activeAction = action
        let size = output
        let rect = target.level0Rect
        let format = options.format
        let drawBar = target.physicalMicrons != nil && options.includeScaleBar
        work = Task {
            defer {
                work = nil
                activeAction = nil
            }
            do {
                let data = try await snapshot.encode(rect: rect, size: size, format: format, scaleBar: drawBar)
                guard !Task.isCancelled, isCurrent else { return }
                switch action {
                case .saveToFiles:
                    pendingSaveData = data
                    choosingFolder = true
                case .share:
                    let ext = format.fileExtension
                    let strippedStem = SlideCaptureGeometry.stripMatchingExtension(from: fileNameStem, fileExtension: ext)
                    let stem = SlideCaptureGeometry.sanitizeFilenameStem(strippedStem, reserving: ".\(ext)")
                    let filename = "\(stem).\(ext)"
                    let dir = FileManager.default.temporaryDirectory
                        .appendingPathComponent("OpenLoupeShare-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let tempURL = dir.appendingPathComponent(filename, isDirectory: false)
                    try data.write(to: tempURL, options: [.atomic])
                    guard !Task.isCancelled, isCurrent else {
                        try? FileManager.default.removeItem(at: dir)
                        return
                    }
                    shareFileURL = tempURL
                }
            } catch {
                if !Task.isCancelled { errorContent = .error(error) }
            }
        }
    }
}

private struct MobileActivityShareView: UIViewControllerRepresentable {
    let activityItems: [Any]
    let onComplete: (Bool, Error?) -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, completed, _, error in
            onComplete(completed, error)
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
