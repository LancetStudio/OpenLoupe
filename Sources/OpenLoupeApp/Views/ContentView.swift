import AppKit
import OpenLoupeCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var controller: SlideDocumentController
    @State private var isDropTargeted = false
    @State private var showClearRecentsConfirmation = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var inspectorPresentedBinding: Binding<Bool> {
        Binding(
            get: { controller.metadata != nil && controller.showInspector },
            set: { newValue in
                if controller.metadata != nil {
                    controller.showInspector = newValue
                }
            }
        )
    }

    var body: some View {
        ZStack {
            if controller.metadata != nil {
                viewerWorkspace
            } else {
                welcomeDropView
            }

            if controller.isLoading {
                loadingOverlay
            }

            if isDropTargeted {
                RoundedRectangle(cornerRadius: OpenLoupeDesign.workspaceCardCornerRadius, style: .continuous)
                    .strokeBorder(OpenLoupeDesign.primaryTint, style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
                    .background(
                        RoundedRectangle(cornerRadius: OpenLoupeDesign.workspaceCardCornerRadius, style: .continuous)
                            .fill(OpenLoupeDesign.primaryTint.opacity(0.06))
                    )
                    .padding(16)
                    .allowsHitTesting(false)
            }
        }
        .frame(minWidth: 480, minHeight: 540)
        .navigationTitle(controller.metadata?.title ?? "")
        .navigationSubtitle(subtitleText)
        .inspector(isPresented: inspectorPresentedBinding) {
            InspectorSidebarView(controller: controller)
                .inspectorColumnWidth(min: 280, ideal: 316, max: 420)
                .toolbar {
                    if controller.metadata != nil {
                        #if compiler(>=6.2)
                        if #available(macOS 26.0, *) {
                            ToolbarSpacer(.flexible)
                        }
                        #endif

                        ToolbarItem(id: "inspector", placement: .automatic) {
                            Button {
                                controller.showInspector.toggle()
                            } label: {
                                Label("Inspector", systemImage: "sidebar.right")
                            }
                            .accessibilityRepresentation {
                                Toggle("Inspector", isOn: $controller.showInspector)
                            }
                            .help("Toggle Inspector (⌥⌘I)")
                        }
                    }
                }
                .environment(\.locale, AppLanguageStore.shared.effectiveLocale)
        }
        .frame(minWidth: 900, minHeight: 600)
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .sheet(isPresented: $controller.showExportSheet) {
            ExportSnapshotSheet(controller: controller)
                .environment(\.locale, AppLanguageStore.shared.effectiveLocale)
        }
        .alert("Unable to Open Slide", isPresented: Binding(
            get: { controller.errorMessage != nil },
            set: { if !$0 { controller.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { controller.errorMessage = nil }
        } message: {
            Text(controller.errorMessage ?? "")
        }
        .confirmationDialog(
            "Clear Recent Slides?",
            isPresented: $showClearRecentsConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear Recent Slides", role: .destructive) {
                controller.clearRecentSlides()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes all entries from your recent slides history. Your slide files on disk are not affected.")
        }
    }

    private var subtitleText: String {
        guard let meta = controller.metadata else { return "" }
        var parts = [meta.format.shortLabel]
        if meta.colorMode == .fluorescenceMultiChannel {
            parts.append("\(meta.channels.count) ch")
        } else {
            parts.append("RGB")
        }
        parts.append("\(meta.baseWidth.formatted()) × \(meta.baseHeight.formatted())")
        if let mpp = meta.micronsPerPixelX {
            parts.append(String(format: "%.3f µm/px", mpp))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Viewer Workspace

    private var viewerWorkspace: some View {
        ViewerWorkspaceCanvasStack(controller: controller)
        .toolbar(id: "OpenLoupeViewerToolbar.v2") {
            ToolbarItem(id: "back", placement: .navigation) {
                Button {
                    controller.closeSlide()
                } label: {
                    Label("Close Slide", systemImage: "chevron.backward")
                }
                .help("Close Slide (⇧⌘W)")
            }

            ToolbarItem(id: "open", placement: .navigation) {
                Button {
                    controller.openPanelForFile()
                } label: {
                    Label("Open", systemImage: "folder")
                }
                .help("Open Slide or MRXS Folder (⌘O)")
            }

            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.flexible)
            }
            #endif

            ToolbarItem(id: "navigator", placement: .automatic) {
                Button {
                    controller.setMinimapVisible(!controller.isMinimapVisible)
                } label: {
                    Label("Navigator", systemImage: controller.isMinimapVisible ? "map.fill" : "map")
                }
                .accessibilityRepresentation {
                    Toggle("Navigator", isOn: Binding(
                        get: { controller.isMinimapVisible },
                        set: { controller.setMinimapVisible($0) }
                    ))
                }
                .help("Toggle Minimap Navigator (⇧⌘M / M)")
            }

            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.fixed)
            }
            #endif

            ToolbarItem(id: "regionCapture", placement: .automatic) {
                Button {
                    controller.capture.toggleOverlay()
                } label: {
                    Label(
                        "Region Capture",
                        systemImage: controller.capture.isOverlayActive ? "viewfinder.circle.fill" : "viewfinder"
                    )
                }
                .disabled(controller.isLoading)
                .accessibilityRepresentation {
                    Toggle("Region Capture", isOn: Binding(
                        get: { controller.capture.isOverlayActive },
                        set: { _ in controller.capture.toggleOverlay() }
                    ))
                    .disabled(controller.isLoading)
                }
                .help("Region & Fixed-Size Capture (⇧⌘E / C)")
            }

            ToolbarItem(id: "screenshot", placement: .automatic) {
                ToolbarQuickCaptureButton(capture: controller.capture)
            }

            ToolbarItem(id: "export", placement: .automatic) {
                Button {
                    controller.requestExportSheet()
                } label: {
                    Label("Export…", systemImage: "arrow.down.doc")
                }
                .disabled(controller.isLoading)
                .help("Export Snapshot… (⌘E)")
            }
        }
    }

    // MARK: - Welcome Workspace

    private var welcomeDropView: some View {
        ScrollView {
            VStack(spacing: OpenLoupeDesign.sectionSpacing) {
                // Hero Action Card
                VStack(spacing: 18) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 84, height: 84)
                        .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
                        .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
                        .accessibilityHidden(true)

                    VStack(spacing: 6) {
                        Text("OpenLoupe")
                            .font(OpenLoupeDesign.workspaceTitleFont)
                        Text("Drop a whole-slide image or MRXS folder here to inspect")
                            .font(OpenLoupeDesign.rowDetailFont)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    HStack(spacing: 10) {
                        Button {
                            controller.openPanelForFile()
                        } label: {
                            Label("Open Slide…", systemImage: "doc.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                        .prominentCapsuleActionButton(controlSize: .large)

                        Button {
                            controller.openPanelForFolder()
                        } label: {
                            Label("Open MRXS Folder…", systemImage: "folder")
                                .frame(maxWidth: .infinity)
                        }
                        .softCapsuleActionButton(controlSize: .large)
                    }
                    .frame(maxWidth: 420)

                    HStack(spacing: 6) {
                        ForEach([".mrxs", ".svs", ".ndpi", ".ome.tif", ".tif"], id: \.self) { fmt in
                            Text(fmt)
                                .font(.caption.monospaced().weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Color.primary.opacity(0.06)))
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Supported formats: MRXS, SVS, NDPI, OME-TIFF, and TIFF")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .workspaceSectionCard(padding: 24)

                #if OPENLOUPE_APPSTORE
                WelcomePurchaseStatusCard(windowID: controller.windowID)
                #endif

                // Recent Slides Card
                if !controller.recentSlides.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Recent Slides")
                                .font(OpenLoupeDesign.sectionTitleFont)
                                .accessibilityAddTraits(.isHeader)
                            Spacer()
                            Button {
                                showClearRecentsConfirmation = true
                            } label: {
                                Text("Clear")
                                    .font(OpenLoupeDesign.rowDetailFont.weight(.medium))
                                    .foregroundStyle(OpenLoupeDesign.primaryTint)
                                    .padding(.horizontal, 10)
                            }
                            .buttonStyle(InteractiveIconButtonStyle(minWidth: 44, minHeight: 26))
                            .accessibilityLabel("Clear Recent Slides")
                        }

                        VStack(spacing: 6) {
                            ForEach(controller.recentSlides.prefix(5)) { entry in
                                Button {
                                    controller.openRecentSlide(entry)
                                } label: {
                                    HStack(spacing: 10) {
                                        Text(entry.formatLabel)
                                            .font(.caption2.monospaced().weight(.semibold))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Capsule().fill(Color.primary.opacity(0.07)))

                                        Text(entry.title)
                                            .font(OpenLoupeDesign.rowTitleFont)
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)

                                        Spacer()

                                        Image(systemName: "chevron.right")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                            .accessibilityHidden(true)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                }
                                .buttonStyle(InteractiveRowButtonStyle())
                                .accessibilityLabel("\(entry.title), \(entry.formatLabel)")
                            }
                        }
                    }
                    .workspaceSectionCard()
                }

                #if OPENLOUPE_APPSTORE
                Text("Research & educational use only — not for clinical diagnosis.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
                #else
                Text("Open-source MIT microscopy viewer · Research & educational use only — not for clinical diagnosis.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
                #endif
            }
            .frame(maxWidth: OpenLoupeDesign.formMaxWidth)
            .padding(28)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    controller.openPanelForFile()
                } label: {
                    Label("Open", systemImage: "folder")
                }
                .help("Open Slide or MRXS Folder (⌘O)")
            }
        }
    }

    private var loadingOverlay: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text("Opening slide…")
                .font(.subheadline.weight(.medium))
        }
        .padding(22)
        .floatingGlassCard(cornerRadius: OpenLoupeDesign.floatingCardCornerRadius)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Opening slide…")
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: controller.isLoading)
    }

    // MARK: - Drag & Drop

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        // Track drop ordering without mutating `activeOpenRequestID` before access checks,
        // so a blocked drop never strands an already-running slide load in `isLoading`.
        let dropID = controller.allocateDropAttemptID()
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL?
            if let data = item as? Data {
                url = URL(dataRepresentation: data, relativeTo: nil)
            } else if let direct = item as? URL {
                url = direct
            } else {
                url = nil
            }
            guard let url else { return }
            Task { @MainActor in
                controller.openDroppedSlide(at: url, dropAttemptID: dropID)
            }
        }
        return true
    }
}

// MARK: - Isolated Toolbar Quick Capture Button (Avoids Tracking Selection Drag in ContentView)

private struct ToolbarQuickCaptureButton: View {
    var capture: SlideCaptureController

    var body: some View {
        Button {
            capture.captureNow()
        } label: {
            Label("Screenshot", systemImage: "camera")
        }
        .disabled(!capture.canCaptureCurrentSelection)
        .help((capture.isOverlayActive && capture.mode != .viewport) ? "Capture Active Selection (⌘S)" : "Capture Current View (⌘S)")
    }
}

// MARK: - Isolated Workspace Stack (Coordinates Measured Top-Left HUD & Top-Right Capture Geometry)

private struct ViewerWorkspaceCanvasStack: View {
    var controller: SlideDocumentController
    @State private var topLeftHUDSize: CGSize = .zero
    @State private var captureRightPanelFrame: CGRect = .zero

    var body: some View {
        ZStack {
            SlideMetalCanvasView(controller: controller)
                .ignoresSafeArea(.container, edges: .bottom)

            CaptureCanvasOverlayView(
                controller: controller,
                rightPanelFrame: captureRightPanelFrame
            )
            .ignoresSafeArea(.container, edges: .bottom)

            if controller.showHUD {
                ViewerHUDOverlay(
                    controller: controller,
                    onTopLeftHUDSizeChanged: { size in
                        if abs(topLeftHUDSize.width - size.width) > 0.5 || abs(topLeftHUDSize.height - size.height) > 0.5 {
                            topLeftHUDSize = size
                        }
                    }
                )
            }

            CaptureFloatingControlsLayer(
                controller: controller,
                topLeftHUDSize: controller.showHUD ? topLeftHUDSize : .zero,
                onControlCardFrameChanged: { frame in
                    if abs(captureRightPanelFrame.minX - frame.minX) > 0.5
                        || abs(captureRightPanelFrame.minY - frame.minY) > 0.5
                        || abs(captureRightPanelFrame.width - frame.width) > 0.5
                        || abs(captureRightPanelFrame.height - frame.height) > 0.5 {
                        captureRightPanelFrame = frame
                    }
                }
            )

            #if OPENLOUPE_APPSTORE
            if controller.showAccessEndedBanner {
                VStack {
                    ViewerAccessEndedBanner(
                        windowID: controller.windowID,
                        onDismiss: { controller.showAccessEndedBanner = false }
                    )
                    .padding(.top, OpenLoupeDesign.pageContentInset)
                    .padding(.horizontal, OpenLoupeDesign.pageContentInset)
                    Spacer()
                }
            }
            #endif
        }
        .onChange(of: controller.showHUD) { _, shown in
            if !shown {
                topLeftHUDSize = .zero
            }
        }
    }
}

// MARK: - Isolated HUD Overlay (Pan-Free Root; Only Minimap Leaf Tracks Viewport Center)

private struct ViewerHUDOverlay: View {
    var controller: SlideDocumentController
    var onTopLeftHUDSizeChanged: (CGSize) -> Void

    private var isCompactBottomHUD: Bool {
        controller.canvasPointSize.width > 10 && controller.canvasPointSize.width < 680
    }

    private var shouldStackBottomHUD: Bool {
        controller.showMinimap
            && controller.canvasPointSize.width > 10
            && controller.canvasPointSize.width < 470
    }

    var body: some View {
        VStack {
            // Top-left scale-only HUD (never tracks viewport pan)
            HStack(alignment: .top) {
                TopLeftHUDLeaf(
                    controller: controller,
                    onSizeChanged: onTopLeftHUDSizeChanged
                )
                Spacer()
            }

            Spacer()

            // Bottom floating frosted zoom capsule (scale-only) + bottom-right minimap card (pan+zoom leaf)
            if shouldStackBottomHUD {
                VStack(alignment: .trailing, spacing: 10) {
                    if controller.showMinimap, let meta = controller.metadata {
                        MinimapNavigatorView(controller: controller, meta: meta)
                    }
                    HStack {
                        BottomZoomCapsuleView(controller: controller, compact: true)
                        Spacer(minLength: 0)
                    }
                }
            } else {
                HStack(alignment: .bottom, spacing: 14) {
                    BottomZoomCapsuleView(controller: controller, compact: isCompactBottomHUD)

                    Spacer(minLength: 8)

                    if controller.showMinimap, let meta = controller.metadata {
                        MinimapNavigatorView(controller: controller, meta: meta)
                    }
                }
            }
        }
        .padding(OpenLoupeDesign.pageContentInset)
    }
}

// MARK: - Scale-Only Top-Left HUD Leaf (Scale Bar + Optional Fluorescence GPU Budget Notice)

private struct TopLeftHUDLeaf: View {
    var controller: SlideDocumentController
    var onSizeChanged: (CGSize) -> Void

    var body: some View {
        let scaleBar = controller.currentScaleBar
        let showBudgetNotice = controller.isGPUViewportBudgetConstrained

        if scaleBar != nil || showBudgetNotice {
            VStack(alignment: .leading, spacing: 6) {
                if let scaleBar {
                    TopSlideScaleHUD(scaleBar: scaleBar)
                }
                if showBudgetNotice {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass.circle")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text("Zoom in for full detail")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .floatingGlassCapsule()
                    .help("Fluorescence viewport exceeds GPU tile memory budget. Zoom in to inspect all tiles at full resolution.")
                    .accessibilityElement(children: .combine)
                }
            }
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { newSize in
                onSizeChanged(newSize)
            }
            .onDisappear {
                onSizeChanged(.zero)
            }
        } else {
            Color.clear
                .frame(width: 0, height: 0)
                .onAppear {
                    onSizeChanged(.zero)
                }
        }
    }
}

// MARK: - Scale-Only Bottom Zoom Capsule Leaf (Zero Re-Evaluation on 120 Hz Panning)

private struct BottomZoomCapsuleView: View {
    var controller: SlideDocumentController
    var compact: Bool
    @State private var isEditingMagnification = false
    @State private var magnificationDraft = ""
    @FocusState private var isMagnificationFieldFocused: Bool

    private var zoomLabelText: String {
        SlideMagnification.formatMagnification(controller.currentDisplayMagnification)
    }

    private func beginMagnificationEdit() {
        magnificationDraft = SlideMagnification.formatEditableDraft(controller.currentDisplayMagnification)
        isEditingMagnification = true
        DispatchQueue.main.async {
            isMagnificationFieldFocused = true
        }
    }

    private func cancelMagnificationEdit() {
        isEditingMagnification = false
        isMagnificationFieldFocused = false
    }

    private func commitMagnificationEdit() {
        guard isEditingMagnification else { return }
        let draft = magnificationDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditingMagnification = false
        isMagnificationFieldFocused = false
        guard !draft.isEmpty else { return }
        if !controller.applyMagnificationInput(draft) {
            NSSound.beep()
            controller.capture.showToast(
                title: AppLanguageStore.shared.string("Invalid Magnification"),
                subtitle: AppLanguageStore.shared.string("Enter a positive number such as 10 or 20×."),
                savedFileURL: nil,
                previewImage: nil,
                isError: true
            )
        }
    }

    private func isPresetActive(_ preset: Double) -> Bool {
        let current = controller.currentDisplayMagnification
        guard preset > 0, current.isFinite else { return false }
        return abs(current - preset) / preset < 0.015
    }

    private var isOneToOneActive: Bool {
        abs(controller.physicalPixelsPerLevel0 - 1.0) < 0.025
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                cancelMagnificationEdit()
                controller.zoomOut()
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(InteractiveIconButtonStyle(minWidth: 28, minHeight: 28))
            .accessibilityLabel("Zoom Out")
            .help("Zoom Out (⌘-)")

            magnificationInputPill

            Button {
                cancelMagnificationEdit()
                controller.zoomIn()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(InteractiveIconButtonStyle(minWidth: 28, minHeight: 28))
            .accessibilityLabel("Zoom In")
            .help("Zoom In (⌘=)")

            if !compact {
                Divider()
                    .frame(height: 16)
                    .padding(.horizontal, 2)

                ForEach(SlideDocumentController.defaultMagnificationPresets, id: \.self) { preset in
                    let active = isPresetActive(preset)
                    Button {
                        cancelMagnificationEdit()
                        controller.zoomToMagnification(preset)
                    } label: {
                        Text("\(Int(preset))×")
                            .font(.footnote.monospacedDigit().weight(active ? .semibold : .medium))
                            .foregroundStyle(active ? OpenLoupeDesign.primaryTint : Color.primary)
                            .padding(.horizontal, 7)
                    }
                    .buttonStyle(InteractiveIconButtonStyle(minWidth: 30, minHeight: 28, isActive: active))
                    .accessibilityLabel(AppLanguageStore.shared.format("Zoom to %lld×", Int64(preset)))
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .help(AppLanguageStore.shared.format("Zoom to %lld×", Int64(preset)))
                }
            }

            Divider()
                .frame(height: 16)
                .padding(.horizontal, 2)

            Button {
                cancelMagnificationEdit()
                controller.fitToWindow()
            } label: {
                Text("Fit")
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 7)
            }
            .buttonStyle(InteractiveIconButtonStyle(minWidth: 32, minHeight: 28))
            .accessibilityLabel("Fit Slide to Window")
            .help("Fit Slide to Window (⌘0)")

            Button {
                cancelMagnificationEdit()
                controller.zoomTo1To1()
            } label: {
                Text("1:1")
                    .font(.footnote.monospacedDigit().weight(isOneToOneActive ? .semibold : .medium))
                    .foregroundStyle(isOneToOneActive ? OpenLoupeDesign.primaryTint : Color.primary)
                    .padding(.horizontal, 7)
            }
            .buttonStyle(InteractiveIconButtonStyle(minWidth: 32, minHeight: 28, isActive: isOneToOneActive))
            .accessibilityLabel("Actual Pixels (1:1)")
            .accessibilityAddTraits(isOneToOneActive ? .isSelected : [])
            .help("Actual Pixels 1:1 (⌘1)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .floatingGlassCapsule()
        .onChange(of: controller.slideGeneration) { _, _ in
            cancelMagnificationEdit()
        }
    }

    @ViewBuilder
    private var magnificationInputPill: some View {
        if isEditingMagnification {
            HStack(spacing: 3) {
                TextField("Magnification", text: $magnificationDraft, prompt: Text("10"))
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .multilineTextAlignment(.trailing)
                    .frame(width: 48)
                    .focused($isMagnificationFieldFocused)
                    .accessibilityLabel("Custom Magnification")
                    .onSubmit {
                        commitMagnificationEdit()
                    }
                    .onExitCommand {
                        cancelMagnificationEdit()
                    }

                Text("×")
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                Button {
                    commitMagnificationEdit()
                } label: {
                    Image(systemName: "return")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(OpenLoupeDesign.primaryTint)
                }
                .buttonStyle(InteractiveIconButtonStyle(minWidth: 24, minHeight: 24))
                .accessibilityLabel("Apply Magnification")
                .help("Apply Magnification")
            }
            .padding(.leading, 8)
            .padding(.trailing, 3)
            .frame(height: 28)
            .background(
                Capsule()
                    .fill(Color.primary.opacity(0.10))
            )
            .overlay(
                Capsule()
                    .strokeBorder(OpenLoupeDesign.primaryTint.opacity(0.80), lineWidth: 1.25)
            )
            .onAppear {
                DispatchQueue.main.async {
                    isMagnificationFieldFocused = true
                }
            }
            .onChange(of: isMagnificationFieldFocused) { _, focused in
                if !focused && isEditingMagnification {
                    commitMagnificationEdit()
                }
            }
        } else {
            Button {
                beginMagnificationEdit()
            } label: {
                Text(zoomLabelText)
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .padding(.horizontal, 8)
            }
            .buttonStyle(InteractiveIconButtonStyle(minWidth: 62, minHeight: 28, showsRestingFill: true))
            .accessibilityLabel("Magnification")
            .accessibilityValue(zoomLabelText)
            .accessibilityHint("Click to Enter Custom Magnification")
            .help("Click to Enter Custom Magnification")
        }
    }
}

// MARK: - Top-Left Floating Calibrated Scale Bar (No Duplicate Titlebar Info)

private struct TopSlideScaleHUD: View {
    let scaleBar: (pixels: Double, label: String)

    var body: some View {
        HStack(spacing: 8) {
            Capsule()
                .fill(Color.primary)
                .frame(width: CGFloat(scaleBar.pixels), height: 3.5)
                .accessibilityHidden(true)
            Text(scaleBar.label)
                .font(.caption.monospacedDigit().weight(.semibold))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .floatingGlassCapsule()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Scale Bar")
        .accessibilityValue(scaleBar.label)
    }
}

// MARK: - Interactive Minimap Navigator Card (Pan-Isolated Leaf + Dual-Contrast Box)

private struct MinimapNavigatorView: View {
    var controller: SlideDocumentController
    let meta: SlideMetadata

    private let maxBoxWidth: CGFloat = 176
    private let maxBoxHeight: CGFloat = 128

    private var slideWidth: Int { meta.baseWidth }
    private var slideHeight: Int { meta.baseHeight }

    private var visibleRect: CGRect {
        controller.viewport.visibleLevel0Rect(viewSize: controller.canvasPointSize)
    }

    private var mapSize: CGSize {
        let aspect = CGFloat(slideWidth) / CGFloat(max(1, slideHeight))
        if aspect >= maxBoxWidth / maxBoxHeight {
            return CGSize(width: maxBoxWidth, height: max(36, maxBoxWidth / aspect))
        } else {
            return CGSize(width: max(36, maxBoxHeight * aspect), height: maxBoxHeight)
        }
    }

    private var normalizedCenterDescription: String {
        let vis = visibleRect
        let cx = min(max(Int((vis.midX / Double(max(1, slideWidth)) * 100.0).rounded()), 0), 100)
        let cy = min(max(Int((vis.midY / Double(max(1, slideHeight)) * 100.0).rounded()), 0), 100)
        return "\(cx)%, \(cy)%"
    }

    var body: some View {
        let size = mapSize
        let viewportBox = SlideCaptureGeometry.minimapViewportBox(
            visibleRect: visibleRect,
            slideWidth: slideWidth,
            slideHeight: slideHeight,
            mapSize: size
        )

        ZStack(alignment: .topLeading) {
            if let img = controller.overviewImage {
                Image(decorative: img, scale: 1.0)
                    .resizable()
                    .interpolation(.medium)
                    .frame(width: size.width, height: size.height)
            } else {
                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: size.width, height: size.height)
                    .overlay(ProgressView().controlSize(.small))
            }

            if let box = viewportBox {
                // Dual-contrast viewport box legible across dark DAPI/fluorescence and bright H&E backgrounds.
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(OpenLoupeDesign.primaryTint.opacity(0.16))
                    .overlay(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.75), lineWidth: 3.0)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.95), lineWidth: 1.5)
                    )
                    .frame(width: box.width, height: box.height)
                    .offset(x: box.minX, y: box.minY)
            }
        }
        .frame(width: size.width, height: size.height)
        // Concentric inner corner radius: outer glass card radius (18) - padding (7) = 11
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .padding(7)
        .floatingGlassCard(cornerRadius: 18)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let nx = min(max((value.location.x - 7) / size.width, 0), 1)
                    let ny = min(max((value.location.y - 7) / size.height, 0), 1)
                    controller.jumpToNormalizedPoint(CGPoint(x: nx, y: ny))
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Minimap Navigator")
        .accessibilityValue(normalizedCenterDescription)
        .accessibilityAction(named: Text("Center Slide")) {
            controller.jumpToNormalizedPoint(CGPoint(x: 0.5, y: 0.5))
        }
        .accessibilityAction(named: Text("Pan Left")) {
            controller.pan(deltaViewPoints: CGSize(width: 120, height: 0))
        }
        .accessibilityAction(named: Text("Pan Right")) {
            controller.pan(deltaViewPoints: CGSize(width: -120, height: 0))
        }
        .accessibilityAction(named: Text("Pan Up")) {
            controller.pan(deltaViewPoints: CGSize(width: 0, height: 120))
        }
        .accessibilityAction(named: Text("Pan Down")) {
            controller.pan(deltaViewPoints: CGSize(width: 0, height: -120))
        }
    }
}

#if OPENLOUPE_APPSTORE
private struct WelcomePurchaseStatusCard: View {
    let windowID: UUID
    private var purchase: PurchaseManager { .shared }
    private var languageStore: AppLanguageStore { .shared }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: statusSymbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(statusColor)
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                if case .trial = purchase.accessState {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(purchase.statusLabel(at: context.date))
                            .font(OpenLoupeDesign.rowTitleFont.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                } else {
                    Text(purchase.statusLabel)
                        .font(OpenLoupeDesign.rowTitleFont.weight(.semibold))
                        .foregroundStyle(.primary)
                }

                Text(statusDetail)
                    .font(OpenLoupeDesign.rowDetailFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if purchase.accessState == .verifying {
                ProgressView()
                    .controlSize(.small)
            } else if purchase.accessState.isLifetime {
                Button("Details…") {
                    purchase.presentOffer(in: .mainWindowOwner(windowID))
                }
                .softCapsuleActionButton(controlSize: .regular)
            } else if purchase.accessState == .locked {
                Button("Start Free Trial…") {
                    purchase.presentOffer(in: .mainWindowOwner(windowID))
                }
                .prominentCapsuleActionButton(controlSize: .regular)
            } else {
                Button("Unlock…") {
                    purchase.presentOffer(in: .mainWindowOwner(windowID))
                }
                .prominentCapsuleActionButton(controlSize: .regular)
            }
        }
        .workspaceSectionCard(padding: 14)
    }

    private var statusSymbol: String {
        switch purchase.accessState {
        case .lifetime:
            return "checkmark.seal.fill"
        case .trial:
            return "clock.badge.checkmark"
        case .trialExpired, .revoked:
            return "lock.circle.fill"
        case .locked, .verifying:
            return "sparkles"
        }
    }

    private var statusColor: Color {
        switch purchase.accessState {
        case .lifetime, .trial:
            return .green
        case .trialExpired, .revoked:
            return .orange
        case .locked, .verifying:
            return OpenLoupeDesign.primaryTint
        }
    }

    private var statusDetail: String {
        switch purchase.accessState {
        case .verifying:
            return languageStore.string("Checking App Store purchase status…")
        case .locked:
            return languageStore.string("3-day full-feature trial with no automatic charge, then one-time lifetime unlock.")
        case .trial(_, let endDate):
            return languageStore.format(
                "Ends %@ · No automatic charge",
                purchase.formattedExpirationDate(endDate)
            )
        case .trialExpired:
            return languageStore.string("Unlock permanently with a one-time purchase to continue opening slides and exporting.")
        case .revoked:
            return languageStore.string("Purchase refunded or revoked. Unlock or restore to continue.")
        case .lifetime:
            return languageStore.string("One-time purchase active · All features unlocked")
        }
    }
}

private struct ViewerAccessEndedBanner: View {
    let windowID: UUID
    let onDismiss: () -> Void
    private var purchase: PurchaseManager { .shared }
    private var languageStore: AppLanguageStore { .shared }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "lock.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(purchase.statusLabel)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("Opening new slides, screenshots, and exports are paused.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button("Unlock…") {
                purchase.presentOffer(in: .mainWindowOwner(windowID))
            }
            .prominentCapsuleActionButton(controlSize: .small)

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(InteractiveIconButtonStyle(minWidth: 24, minHeight: 24))
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .floatingGlassCard(cornerRadius: 14)
    }
}
#endif
