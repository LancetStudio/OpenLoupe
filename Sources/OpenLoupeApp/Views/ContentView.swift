import AppKit
import OpenLoupeCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var controller: SlideDocumentController
    @State private var isDropTargeted = false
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
        .alert(
            controller.errorTitle ?? AppLanguageStore.shared.string("OpenLoupe"),
            isPresented: Binding(
                get: { controller.errorMessage != nil },
                set: {
                    if !$0 {
                        controller.errorTitle = nil
                        controller.errorMessage = nil
                    }
                }
            )
        ) {
            Button("OK", role: .cancel) {
                controller.errorTitle = nil
                controller.errorMessage = nil
            }
        } message: {
            Text(controller.errorMessage ?? "")
        }
    }

    private var subtitleText: String {
        guard let meta = controller.metadata else { return "" }
        var parts = [meta.format.shortLabel]
        if meta.colorMode == .fluorescenceMultiChannel {
            parts.append(AppLanguageStore.shared.format("%lld ch", Int64(meta.channels.count)))
        } else {
            parts.append("RGB")
        }
        parts.append("\(meta.baseWidth.formatted()) × \(meta.baseHeight.formatted())")
        if let mppX = meta.micronsPerPixelX {
            if let mppY = meta.micronsPerPixelY, abs(mppY - mppX) / max(mppX, 1e-6) > 0.005 {
                parts.append(String(format: "X %.3f · Y %.3f µm/px", mppX, mppY))
            } else {
                parts.append(String(format: "%.3f µm/px", mppX))
            }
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
        SlideWelcome(controller: controller, openFile: controller.openPanelForFile, openFolder: controller.openPanelForFolder)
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
            Button("Cancel", role: .cancel, action: controller.cancelOpening)
                .keyboardShortcut(.cancelAction)
        }
        .padding(22)
        .floatingGlassCard(cornerRadius: OpenLoupeDesign.floatingCardCornerRadius)
        .accessibilityElement(children: .contain)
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

            VStack(spacing: 8) {
                if let decodeErr = controller.tileDecodeError {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 1) {
                            Text("Slide Decoding Error")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(decodeErr)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }

                        Button("Retry") {
                            controller.retryTileDecoding()
                        }
                        .prominentCapsuleActionButton(controlSize: .small)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .floatingGlassCard(cornerRadius: 14)
                }

                #if OPENLOUPE_APPSTORE
                if controller.showAccessEndedBanner {
                    ViewerAccessEndedBanner(
                        windowID: controller.windowID,
                        onDismiss: { controller.showAccessEndedBanner = false }
                    )
                }
                #endif

                Spacer()
            }
            .padding(.top, OpenLoupeDesign.pageContentInset)
            .padding(.horizontal, OpenLoupeDesign.pageContentInset)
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
