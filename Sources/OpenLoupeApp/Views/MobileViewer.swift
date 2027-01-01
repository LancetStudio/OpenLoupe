import OpenLoupeCore
import SwiftUI
import UniformTypeIdentifiers

struct MobileViewer: View {
    @Bindable var controller: SlideDocumentController
    let meta: SlideMetadata
    @State private var panelOpen = false
    @State private var choosingFolder = false
    @State private var editingSize = false
    @State private var pendingSize: (unit: FixedCaptureUnit, width: Double, height: Double)?
    @State private var showHUDHiddenHint = false
    @State private var hudHintTask: Task<Void, Never>?
    @State private var topScaleBarHeight: CGFloat = 0
    private var capture: SlideCaptureController { controller.capture }
    private var ready: Bool {
        controller.showHUD && capture.canCaptureCurrentSelection
    }
    @State private var export: MobileSnapshot?

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 720 || (proxy.size.width >= 620 && proxy.size.height < 440)
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                VStack(spacing: 0) {
                    canvas
                    if controller.showHUD {
                        Divider()
                        MobileZoomBar(controller: controller, panelOpen: $panelOpen)
                    }
                }
                if panelOpen && controller.showHUD {
                    Divider()
                    InspectorSidebarView(controller: controller)
                        .frame(width: wide ? min(380, proxy.size.width * 0.45) : nil,
                               height: wide ? nil : min(440, proxy.size.height * 0.47))
                }
            }
            .onAppear { panelOpen = wide && controller.showInspector }
        }
        .navigationTitle(meta.title)
        .toolbar(controller.showHUD ? .visible : .hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(action: controller.closeSlide) {
                    Label("Close Slide", systemImage: "chevron.backward")
                }
                .accessibilityIdentifier("slide.close")
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if capture.saveFolderName != nil {
                    Button("Save Screenshot", systemImage: "camera") { capture.captureNow() }
                        .keyboardShortcut("s")
                        .accessibilityIdentifier("slide.save")
                        .disabled(!ready)
                }
                Button {
                    controller.requestExportSheet()
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("slide.export")
                .keyboardShortcut("e")
                .disabled(!ready)
                options
            }
        }
        .onChange(of: controller.showHUD) { _, visible in
            hudHintTask?.cancel()
            if !visible {
                topScaleBarHeight = 0
                showHUDHiddenHint = true
                hudHintTask = Task {
                    try? await Task.sleep(for: .seconds(2.5))
                    guard !Task.isCancelled else { return }
                    showHUDHiddenHint = false
                }
            } else {
                showHUDHiddenHint = false
            }
        }
        .onChange(of: capture.isOverlayActive) { _, active in
            if active {
                topScaleBarHeight = 0
            }
        }
        .onDisappear { hudHintTask?.cancel() }
        .onChange(of: controller.showExportSheet) {
            if controller.showExportSheet {
                export = MobileSnapshot(controller: controller)
                if export == nil {
                    controller.showExportSheet = false
                    controller.presentError(messageKey: "Selection is no longer valid for this slide.")
                }
            } else {
                export = nil
            }
        }
        .sheet(item: $export, onDismiss: { controller.showExportSheet = false }) { snapshot in
            MobileExport(controller: controller, snapshot: snapshot)
                .environment(\.locale, AppLanguageStore.shared.effectiveLocale)
        }
        .sheet(isPresented: $editingSize, onDismiss: {
            guard let size = pendingSize else { return }
            pendingSize = nil
            capture.selectFixedSize(size.unit, width: size.width, height: size.height)
        }) {
            MobileCaptureSize(capture: capture) { pendingSize = ($0, $1, $2) }
                .environment(\.locale, AppLanguageStore.shared.effectiveLocale)
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            do {
                let folder = try result.get()
                switch SlideCaptureController.persistSaveFolder(folder) {
                case .selected, .cancelled: break
                case .notWritable:
                    controller.presentError(messageKey: "Folder is Not Writable")
                case .bookmarkFailed(let message):
                    controller.errorMessage = message
                }
            } catch {
                if (error as? CocoaError)?.code != .userCancelled { controller.presentError(error: error) }
            }
        }
    }

    private func activate(_ mode: SlideCaptureMode) {
        if capture.isOverlayActive {
            capture.mode = mode
        } else {
            capture.toggleOverlay(preferredMode: mode)
        }
    }

    private var options: some View {
        Menu {
            Section("Capture Scope") {
                Button("Current View", systemImage: "rectangle") { capture.closeOverlay() }
                Button("Region Capture", systemImage: "crop") { activate(.freeRegion) }
                Menu("Fixed Size", systemImage: "viewfinder") {
                    Button("Custom Size…", systemImage: "ruler") {
                        guard capture.requireCaptureAccess(onUnlocked: {
                            editingSize = true
                        }) else { return }
                        editingSize = true
                    }
                    ForEach(SlideCaptureGeometry.pixelPresets.indices, id: \.self) { index in
                        let size = SlideCaptureGeometry.pixelPresets[index]
                        Button("\(size.width) × \(size.height) px") {
                            capture.selectFixedSize(.pixels, width: Double(size.width), height: Double(size.height))
                        }
                    }
                    if capture.canUseMicrons {
                        Section {
                            ForEach(SlideCaptureGeometry.micronPresets.indices, id: \.self) { index in
                                let size = SlideCaptureGeometry.micronPresets[index]
                                Button("\(Int(size.width)) × \(Int(size.height)) µm") {
                                    capture.selectFixedSize(.microns, width: size.width, height: size.height)
                                }
                            }
                        }
                    }
                }
            }
            Section {
                Button("Copy Screenshot", systemImage: "doc.on.doc") { capture.captureToClipboard() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(!ready)
                Menu("Screenshot Options", systemImage: "slider.horizontal.3") {
                    Picker("File Format", selection: Binding(
                        get: { capture.format },
                        set: { capture.format = $0 }
                    )) {
                        Text("PNG").tag(CaptureFileFormat.png)
                        Text("TIFF").tag(CaptureFileFormat.tiff)
                    }
                    if capture.canUseMicrons {
                        Toggle("Include Calibrated Scale Bar", isOn: Binding(
                            get: { capture.includeScaleBar },
                            set: { capture.includeScaleBar = $0 }
                        ))
                    }
                    if capture.isOverlayActive && capture.mode == .fixedSize && capture.effectiveFixedUnit == .microns {
                        Picker("Resolution", selection: Binding(
                            get: { capture.micronsResolution },
                            set: { capture.micronsResolution = $0 }
                        )) {
                            Text("Actual Pixels (1:1)").tag(MicronsResolutionPreset.native1to1)
                            Text("Long Edge 1024 px").tag(MicronsResolutionPreset.longEdge1024)
                            Text("Long Edge 2048 px").tag(MicronsResolutionPreset.longEdge2048)
                            Text("Long Edge 4096 px").tag(MicronsResolutionPreset.longEdge4096)
                        }
                    } else if !(capture.isOverlayActive && capture.mode == .fixedSize && capture.effectiveFixedUnit == .pixels) {
                        Picker("Resolution", selection: Binding(
                            get: { capture.regionResolution },
                            set: { capture.regionResolution = $0 }
                        )) {
                            Text("1×").tag(RegionResolutionPreset.screen1x)
                            Text("2×").tag(RegionResolutionPreset.screen2x)
                            Text("4×").tag(RegionResolutionPreset.screen4x)
                            Text("Actual Pixels (1:1)").tag(RegionResolutionPreset.native1to1)
                        }
                    }
                }
                if let name = capture.saveFolderName {
                    Menu(AppLanguageStore.shared.format("Screenshot Save Destination: %@", name), systemImage: "folder") {
                        Button("Choose Screenshot Folder…") { choosingFolder = true }
                        Button("Forget Save Folder") { capture.forgetSaveFolder() }
                    }
                    .disabled(capture.isCapturing)
                } else {
                    Button("Choose Screenshot Folder…", systemImage: "folder") { choosingFolder = true }
                }
            }
            Toggle("Minimap Navigator", isOn: $controller.showMinimap)
            Button("Hide HUD Overlays", systemImage: "rectangle.dashed") { controller.showHUD = false }
                .disabled(capture.isOverlayActive)
            Menu("Language", systemImage: "globe") {
                Picker("App Language", selection: Binding(
                    get: { AppLanguageStore.shared.language },
                    set: { AppLanguageStore.shared.language = $0 }
                )) {
                    Text("System Default").tag(AppLanguage.system)
                    Text(verbatim: "简体中文").tag(AppLanguage.zhHans)
                    Text(verbatim: "English").tag(AppLanguage.english)
                }
            }
            #if OPENLOUPE_APPSTORE
            Button("Purchase & Trial", systemImage: "person.crop.circle") {
                PurchaseManager.shared.presentOffer(in: .mainWindowOwner(controller.windowID))
            }
            #endif
        } label: {
            Label("More", systemImage: "ellipsis.circle")
        }
        .accessibilityIdentifier("slide.options")
    }

    private var accessibleCanvas: some View {
        SlideMetalCanvasView(controller: controller)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(AppLanguageStore.shared.format("%@ slide canvas", meta.title))
            .accessibilityIdentifier("slide.canvas")
            .accessibilityValue(SlideMagnification.formatMagnification(controller.currentDisplayMagnification))
            .accessibilityAdjustableAction { direction in
                if direction == .increment { controller.zoomIn() } else { controller.zoomOut() }
            }
            .accessibilityActions {
                Button("Show HUD Overlays") { controller.showHUD = true }
                Button("Center Slide") { controller.jumpToNormalizedPoint(CGPoint(x: 0.5, y: 0.5)) }
                Button("Pan Left") { controller.panByViewportFraction(dx: 0.25, dy: 0) }
                Button("Pan Right") { controller.panByViewportFraction(dx: -0.25, dy: 0) }
                Button("Pan Up") { controller.panByViewportFraction(dx: 0, dy: 0.25) }
                Button("Pan Down") { controller.panByViewportFraction(dx: 0, dy: -0.25) }
                if capture.isOverlayActive && capture.mode == .freeRegion {
                    if capture.freeRegionRectL0 == nil {
                        Button("Create Centered Capture Region") {
                            capture.createCenteredFreeRegion()
                        }
                    } else {
                        Button("Expand Capture Frame") {
                            capture.resizeFreeRegion(scaleFactor: 1.25)
                        }
                        Button("Shrink Capture Frame") {
                            capture.resizeFreeRegion(scaleFactor: 0.8)
                        }
                        Button("Move Capture Frame Left") {
                            capture.nudgeActiveSelection(dxFraction: -0.08, dyFraction: 0)
                        }
                        Button("Move Capture Frame Right") {
                            capture.nudgeActiveSelection(dxFraction: 0.08, dyFraction: 0)
                        }
                        Button("Move Capture Frame Up") {
                            capture.nudgeActiveSelection(dxFraction: 0, dyFraction: -0.08)
                        }
                        Button("Move Capture Frame Down") {
                            capture.nudgeActiveSelection(dxFraction: 0, dyFraction: 0.08)
                        }
                    }
                } else if capture.isOverlayActive && capture.mode == .fixedSize {
                    Button("Center Capture Frame") {
                        capture.recenterActiveBox()
                    }
                    Button("Move Capture Frame Left") {
                        capture.nudgeActiveSelection(dxFraction: -0.08, dyFraction: 0)
                    }
                    Button("Move Capture Frame Right") {
                        capture.nudgeActiveSelection(dxFraction: 0.08, dyFraction: 0)
                    }
                    Button("Move Capture Frame Up") {
                        capture.nudgeActiveSelection(dxFraction: 0, dyFraction: -0.08)
                    }
                    Button("Move Capture Frame Down") {
                        capture.nudgeActiveSelection(dxFraction: 0, dyFraction: 0.08)
                    }
                }
            }
    }

    @ViewBuilder
    private var bottomStatusOverlay: some View {
        if let toast = capture.toast {
            HStack(spacing: 10) {
                if let image = toast.previewImage {
                    Image(decorative: image, scale: 1).resizable().scaledToFit().frame(width: 42, height: 42)
                } else {
                    Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(toast.isError ? Color.orange : Color.green)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(toast.title).font(.subheadline.bold())
                    Text(toast.subtitle).font(.caption).lineLimit(3)
                }
                Button("Dismiss", systemImage: "xmark", action: capture.dismissToast)
                    .labelStyle(.iconOnly).frame(width: 44, height: 44)
            }
            .padding(.leading, 12).padding(.vertical, 6)
            .floatingGlassCard(cornerRadius: 16).padding(10)
        } else if capture.isCapturing {
            ProgressView("Rendering…").padding(12).floatingGlassCard(cornerRadius: 16).padding(10)
        } else if !controller.showHUD && showHUDHiddenHint {
            Text("Tap canvas to show controls")
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .floatingGlassCapsule()
                .padding(.bottom, 16)
                .allowsHitTesting(false)
        }
    }

    private var hasTopBanners: Bool {
        if controller.tileDecodeError != nil || controller.isGPUViewportBudgetConstrained {
            return true
        }
        #if OPENLOUPE_APPSTORE
        if controller.showAccessEndedBanner { return true }
        #endif
        return false
    }

    private var topBannersTopPadding: CGFloat {
        if controller.showHUD && !capture.isOverlayActive && topScaleBarHeight > 0 {
            return 12 + topScaleBarHeight + 8
        }
        return 8
    }

    @ViewBuilder
    private var topBannersOverlay: some View {
        if hasTopBanners {
            VStack(spacing: 8) {
                if let decodeErr = controller.tileDecodeError {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Slide Decoding Error")
                                .font(.footnote.weight(.semibold))
                            Text(decodeErr)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 4)
                        Button("Retry") {
                            controller.retryTileDecoding()
                        }
                        .prominentCapsuleActionButton(controlSize: .small)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .floatingGlassCard(cornerRadius: 14)
                }
                if controller.isGPUViewportBudgetConstrained {
                    Text("Fluorescence viewport exceeds GPU tile memory budget. Zoom in to inspect all tiles at full resolution.")
                        .font(.caption).padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                        .allowsHitTesting(false)
                }
                #if OPENLOUPE_APPSTORE
                if controller.showAccessEndedBanner {
                    ViewerAccessEndedBanner(windowID: controller.windowID) {
                        controller.showAccessEndedBanner = false
                    }
                }
                #endif
            }
            .padding(.top, topBannersTopPadding)
            .padding([.horizontal, .bottom], 8)
        }
    }

    private var canvas: some View {
        accessibleCanvas
            .overlay {
                if controller.showHUD {
                    if capture.isOverlayActive {
                        MobileFrameOverlay(capture: capture, editingSize: $editingSize)
                    } else {
                        MobileOverlays(controller: controller, meta: meta) { height in
                            if abs(topScaleBarHeight - height) > 0.5 {
                                topScaleBarHeight = height
                            }
                        }
                    }
                }
            }
            .overlay(alignment: .bottom) {
                bottomStatusOverlay
            }
            .overlay(alignment: .top) {
                topBannersOverlay
            }
            .clipped()
    }
}

private struct MobileOverlays: View {
    let controller: SlideDocumentController
    let meta: SlideMetadata
    var onScaleBarHeightChanged: (CGFloat) -> Void = { _ in }

    var body: some View {
        GeometryReader { proxy in
            let small = proxy.size.height < 320 || proxy.size.width < 520
            if let bar = controller.currentScaleBar, bar.pixels + 100 < proxy.size.width {
                TopSlideScaleHUD(scaleBar: bar)
                    .allowsHitTesting(false)
                    .onGeometryChange(for: CGFloat.self) { geo in
                        geo.size.height
                    } action: { newHeight in
                        onScaleBarHeightChanged(newHeight)
                    }
                    .onDisappear {
                        onScaleBarHeightChanged(0)
                    }
                    .padding(12)
            }
            if controller.showMinimap, proxy.size.height > 180 {
                MinimapNavigatorView(controller: controller, meta: meta,
                                     maxBoxWidth: small ? 106 : 176, maxBoxHeight: small ? 74 : 128)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
    }
}

private struct MobileZoomBar: View {
    let controller: SlideDocumentController
    @Binding var panelOpen: Bool
    @State private var magnification = ""
    @State private var enteringZoom = false

    var body: some View {
        HStack(spacing: 0) {
            Button { controller.fitToWindow() } label: {
                Label("Fit Slide to Window", systemImage: "arrow.up.left.and.arrow.down.right")
                    .frame(width: 44, height: 44)
            }
            .foregroundStyle(.primary)
            .accessibilityIdentifier("zoom.fit")
            .keyboardShortcut("0")
            Spacer(minLength: 0)
            Button(action: controller.zoomOut) {
                Label("Zoom Out", systemImage: "minus").frame(width: 44, height: 44)
            }
            .foregroundStyle(.primary)
            .keyboardShortcut("-")
            Menu {
                Button("Custom Magnification", systemImage: "pencil") {
                    magnification = SlideMagnification.formatEditableDraft(controller.currentDisplayMagnification)
                    enteringZoom = true
                }
                Button("Actual Pixels (1:1)") { controller.zoomTo1To1() }.keyboardShortcut("1")
                ForEach(SlideDocumentController.defaultMagnificationPresets, id: \.self) { value in
                    Button(SlideMagnification.formatMagnification(value)) { controller.zoomToMagnification(value) }
                }
            } label: {
                Text(SlideMagnification.formatMagnification(controller.currentDisplayMagnification))
                    .font(.body.monospacedDigit().weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .frame(minWidth: 64, minHeight: 44)
            }
            .foregroundStyle(.primary)
            .accessibilityIdentifier("zoom.current")
            .alert("Custom Magnification", isPresented: $enteringZoom) {
                TextField("Magnification", text: $magnification).keyboardType(.decimalPad)
                Button("Cancel", role: .cancel) {}
                Button("Apply Magnification") { controller.applyMagnificationInput(magnification) }
                    .disabled(SlideMagnification.parseInputToScale(magnification, baseMagnification: controller.effectiveBaseMagnification) == nil)
            }
            Button(action: controller.zoomIn) {
                Label("Zoom In", systemImage: "plus").frame(width: 44, height: 44)
            }
            .foregroundStyle(.primary)
            .keyboardShortcut("=")
            .accessibilityIdentifier("zoom.in")
            Spacer(minLength: 0)
            Button { panelOpen.toggle() } label: {
                Label("Inspector", systemImage: "slider.horizontal.3")
                    .frame(width: 44, height: 44)
                    .background(OpenLoupeDesign.primaryTint.opacity(panelOpen ? 0.16 : 0), in: Circle())
            }
            .foregroundStyle(panelOpen ? OpenLoupeDesign.primaryTint : .primary)
            .accessibilityAddTraits(panelOpen ? .isSelected : [])
            .accessibilityIdentifier("slide.inspector")
            .keyboardShortcut("i", modifiers: [.command, .option])
        }
        .labelStyle(.iconOnly)
        .font(.body.weight(.medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .frame(maxWidth: 540)
    }
}

private struct MobileFrameOverlay: View {
    let capture: SlideCaptureController
    @Binding var editingSize: Bool

    var body: some View {
        let rect = capture.activeSelectionViewRect
        let resizable = capture.mode == .freeRegion
        GeometryReader { proxy in
            if let rect {
                Canvas { context, size in
                    var mask = Path(CGRect(origin: .zero, size: size))
                    mask.addRect(rect)
                    context.fill(mask, with: .color(.black.opacity(0.32)), style: FillStyle(eoFill: true))
                    context.stroke(Path(rect), with: .color(.black.opacity(0.8)), lineWidth: 4)
                    context.stroke(Path(rect), with: .color(.white), lineWidth: 2)
                    if resizable {
                        for x in [rect.minX, rect.midX, rect.maxX] {
                            for y in [rect.minY, rect.midY, rect.maxY] where x != rect.midX || y != rect.midY {
                                let dot = Path(ellipseIn: CGRect(x: x - 5, y: y - 5, width: 10, height: 10))
                                context.fill(dot, with: .color(.white))
                                context.stroke(dot, with: .color(.black.opacity(0.8)), lineWidth: 1)
                            }
                        }
                    }
                }
                .allowsHitTesting(false)
            }
            HStack(spacing: 0) {
                if let spec = capture.resolvedTargetSpec() {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: "\(spec.outputWidth) × \(spec.outputHeight) px")
                            .accessibilityIdentifier("capture.dimensions")
                        if let physical = spec.physicalMicrons {
                            Text(verbatim: "\(SlideCaptureGeometry.formatMicrons(physical.width)) × \(SlideCaptureGeometry.formatMicrons(physical.height)) µm")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.72)
                    if resizable {
                        Button {
                            capture.toggleSelectionFocus()
                        } label: {
                            Label(capture.canReturnFromSelection ? "Return to Previous View" : "Zoom to Selection",
                                  systemImage: capture.canReturnFromSelection ? "arrow.uturn.backward" : "plus.magnifyingglass")
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityIdentifier("capture.focus")
                    }
                    Menu {
                        if resizable {
                            Button("Lock in Pixels", systemImage: "lock") { capture.lockFreeRegionAsFixedSize(unit: .pixels) }
                            if capture.canUseMicrons {
                                Button("Lock in Microns", systemImage: "ruler") { capture.lockFreeRegionAsFixedSize(unit: .microns) }
                            }
                            Button("Redraw Capture Region", systemImage: "arrow.counterclockwise") { capture.clearFreeRegion() }
                        } else {
                            Button("Custom Size…", systemImage: "ruler") { editingSize = true }
                            Button("Swap Width and Height", systemImage: "arrow.left.arrow.right") { capture.swapFixedDimensions() }
                        }
                        Button("Center Capture Frame", systemImage: "scope") { capture.recenterActiveBox() }
                    } label: {
                        Label("Capture Frame", systemImage: resizable ? "lock.open" : "lock")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityIdentifier("capture.actions")
                } else {
                    Text("Drag on the slide to select a capture region")
                        .font(.footnote)
                        .lineLimit(2)
                        .padding(.vertical, 6)
                    Button {
                        capture.createCenteredFreeRegion()
                    } label: {
                        Text("Create Box")
                            .font(.footnote.weight(.semibold))
                    }
                    .softCapsuleActionButton(controlSize: .small)
                    .padding(.leading, 8)
                    .accessibilityIdentifier("capture.createBox")
                }
                Button {
                    capture.closeOverlay()
                } label: {
                    Label("Close Region Capture", systemImage: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityIdentifier("capture.close")
            }
            .labelStyle(.iconOnly)
            .padding(.leading, 14)
            .floatingGlassCard(cornerRadius: 18)
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: (rect?.minY ?? 100) < 64 && (rect?.midY ?? 0) < proxy.size.height / 2 ? .bottom : .top)
        }
    }
}

private struct MobileCaptureSize: View {
    let capture: SlideCaptureController
    let apply: (FixedCaptureUnit, Double, Double) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var unit: FixedCaptureUnit = .pixels
    @State private var width = ""
    @State private var height = ""

    private func loadDimensions() {
        if unit == .pixels {
            width = String(capture.fixedWidthPx)
            height = String(capture.fixedHeightPx)
        } else {
            width = SlideCaptureGeometry.micronInput(capture.fixedWidthMicrons)
            height = SlideCaptureGeometry.micronInput(capture.fixedHeightMicrons)
        }
    }

    private func value(_ text: String) -> Double? {
        SlideCaptureGeometry.parseDimensionInput(text, unit: unit, clamp: false, maxEdge: CaptureStorage.limit)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if capture.canUseMicrons {
                        Picker("Unit", selection: $unit) {
                            Text("px").tag(FixedCaptureUnit.pixels)
                            Text("µm").tag(FixedCaptureUnit.microns)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: unit) { loadDimensions() }
                    }
                    LabeledContent("Width") {
                        TextField("Width", text: $width).accessibilityIdentifier("capture.width")
                    }
                    LabeledContent("Height") {
                        TextField("Height", text: $height).accessibilityIdentifier("capture.height")
                    }
                    Button("Swap Width and Height", systemImage: "arrow.left.arrow.right") {
                        (width, height) = (height, width)
                    }
                } footer: {
                    if unit == .pixels { Text("Enter 32–4096 pixels per side.") }
                    else { Text("Enter 1–100000 µm per side.") }
                }
                .multilineTextAlignment(.trailing)
                .keyboardType(unit == .pixels ? .numberPad : .decimalPad)
            }
            .navigationTitle("Fixed Size")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        guard let w = value(width), let h = value(height) else { return }
                        apply(unit, w, h)
                        dismiss()
                    }
                    .disabled(value(width) == nil || value(height) == nil)
                }
            }
            .onAppear {
                unit = capture.effectiveFixedUnit
                loadDimensions()
            }
        }
    }
}
