import AppKit
import OpenLoupeCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var controller: SlideDocumentController
    @State private var isDropTargeted = false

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
        .frame(minWidth: 900, minHeight: 600)
        .navigationTitle(controller.metadata?.title ?? "OpenLoupe")
        .navigationSubtitle(subtitleText)
        .toolbar {
            viewerToolbar
        }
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
        HStack(spacing: 0) {
            ZStack {
                SlideMetalCanvasView(controller: controller)
                    .ignoresSafeArea(.container, edges: .bottom)

                CaptureCanvasOverlayView(controller: controller)
                    .ignoresSafeArea(.container, edges: .bottom)

                if controller.showHUD {
                    ViewerHUDOverlay(controller: controller)
                }

                CaptureFloatingControlsLayer(controller: controller)
            }

            if controller.showInspector {
                InspectorSidebarView(controller: controller)
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.easeOut(duration: 0.16), value: controller.showInspector)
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
                        }
                        .buttonStyle(ProminentCapsuleButtonStyle(height: 38))

                        Button {
                            controller.openPanelForFolder()
                        } label: {
                            Label("Open MRXS Folder…", systemImage: "folder")
                        }
                        .buttonStyle(SoftCapsuleButtonStyle(height: 38))
                    }
                    .frame(maxWidth: 420)

                    HStack(spacing: 6) {
                        ForEach([".mrxs", ".svs", ".ndpi", ".ome.tif", ".tif"], id: \.self) { fmt in
                            Text(fmt)
                                .font(.caption.monospaced().weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Color.primary.opacity(0.055)))
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .workspaceSectionCard(padding: 24)

                // Recent Slides Card
                if !controller.recentSlides.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("Recent Slides")
                                .font(OpenLoupeDesign.sectionTitleFont)
                            Spacer()
                            Button("Clear") {
                                controller.clearRecentSlides()
                            }
                            .buttonStyle(.plain)
                            .font(OpenLoupeDesign.rowDetailFont)
                            .foregroundStyle(OpenLoupeDesign.primaryTint)
                        }

                        VStack(spacing: 6) {
                            ForEach(controller.recentSlides.prefix(5)) { entry in
                                Button {
                                    controller.openRecentSlide(entry)
                                } label: {
                                    HStack(spacing: 10) {
                                        Text(entry.formatLabel)
                                            .font(.caption2.monospaced().weight(.semibold))
                                            .foregroundStyle(OpenLoupeDesign.primaryTint)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Capsule().fill(OpenLoupeDesign.primaryTint.opacity(0.12)))

                                        Text(entry.title)
                                            .font(OpenLoupeDesign.rowTitleFont)
                                            .lineLimit(1)

                                        Spacer()

                                        Image(systemName: "chevron.right")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                    .background(
                                        RoundedRectangle(
                                            cornerRadius: OpenLoupeDesign.rowHighlightCornerRadius,
                                            style: .continuous
                                        )
                                        .fill(Color.primary.opacity(0.04))
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .workspaceSectionCard()
                }

                Text("Open-source MIT microscopy viewer · Research & educational use only — not for clinical diagnosis.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
            }
            .frame(maxWidth: OpenLoupeDesign.formMaxWidth)
            .padding(28)
            .frame(maxWidth: .infinity)
        }
        .background(.background)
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
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var viewerToolbar: some ToolbarContent {
        if controller.metadata != nil {
            ToolbarItem(placement: .navigation) {
                Button {
                    controller.closeSlide()
                } label: {
                    Label("Back", systemImage: "chevron.backward")
                }
                .help("Back to Recent Slides (⌥⌘W)")
            }
        }

        ToolbarItem(placement: .navigation) {
            Button {
                controller.openPanelForFile()
            } label: {
                Label("Open", systemImage: "folder")
            }
            .help("Open Slide or MRXS Folder (⌘O)")
        }

        if controller.metadata != nil {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    controller.showMinimap.toggle()
                } label: {
                    Label("Navigator", systemImage: controller.showMinimap ? "map.fill" : "map")
                }
                .help("Toggle Minimap Navigator (M)")

                ToolbarQuickCaptureButton(capture: controller.capture)

                Button {
                    controller.capture.toggleOverlay()
                } label: {
                    Label("Region Capture", systemImage: "viewfinder")
                        .foregroundStyle(controller.capture.isOverlayActive ? OpenLoupeDesign.primaryTint : Color.primary)
                }
                .help("Region & Fixed-Size Capture (⇧⌘E / C)")

                Button {
                    controller.showExportSheet = true
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .help("Export Current View Snapshot (⌘E)")

                Button {
                    controller.showInspector.toggle()
                } label: {
                    Label("Inspector", systemImage: "sidebar.right")
                }
                .help("Toggle Channels & Info Inspector (⌥⌘I)")
            }
        } else {
            ToolbarItem(placement: .primaryAction) {
                ToolbarLanguageMenuButton()
            }
        }
    }

    // MARK: - Drag & Drop

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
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
                controller.openSlide(at: url)
            }
        }
        return true
    }
}

// MARK: - Welcome Toolbar Language Switcher

private struct ToolbarLanguageMenuButton: View {
    private var languageStore: AppLanguageStore { AppLanguageStore.shared }

    var body: some View {
        Menu {
            ForEach(AppLanguage.allCases) { option in
                Button {
                    languageStore.language = option
                } label: {
                    HStack {
                        Text(label(for: option))
                        if languageStore.language == option {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Label("Language", systemImage: "globe")
        }
        .help("Choose Interface Language")
    }

    private func label(for option: AppLanguage) -> String {
        switch option {
        case .system: return languageStore.string("System Default")
        case .zhHans: return "简体中文"
        case .english: return "English"
        }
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
        .help(capture.isOverlayActive ? "Capture Active Selection (⌘S)" : "Capture Current View (⌘S)")
    }
}

// MARK: - Isolated HUD Overlay (Prevents 120 Hz Pan/Zoom Re-Evaluation of ContentView)

private struct ViewerHUDOverlay: View {
    var controller: SlideDocumentController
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
        if !draft.isEmpty {
            controller.applyMagnificationInput(draft)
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
        VStack {
            // Top-left floating status & calibrated scale card
            HStack(alignment: .top) {
                if let meta = controller.metadata {
                    TopSlideStatusHUD(
                        formatLabel: meta.format.shortLabel,
                        dimensionsText: "\(meta.baseWidth.formatted()) × \(meta.baseHeight.formatted())",
                        scaleBar: controller.currentScaleBar
                    )
                }
                Spacer()
            }

            Spacer()

            // Bottom floating glass capsule bar + bottom-right minimap card
            HStack(alignment: .bottom, spacing: 14) {
                bottomControlCapsule

                Spacer()

                if controller.showMinimap, let meta = controller.metadata {
                    MinimapNavigatorView(
                        overviewImage: controller.overviewImage,
                        slideWidth: meta.baseWidth,
                        slideHeight: meta.baseHeight,
                        visibleRect: controller.viewport.visibleLevel0Rect(viewSize: controller.canvasPointSize),
                        onJump: { normPt in
                            controller.jumpToNormalizedPoint(normPt)
                        }
                    )
                }
            }
        }
        .padding(OpenLoupeDesign.pageContentInset)
        .onChange(of: controller.slideGeneration) { _, _ in
            cancelMagnificationEdit()
        }
    }

    private var bottomControlCapsule: some View {
        HStack(spacing: 4) {
            Button {
                cancelMagnificationEdit()
                controller.zoom(by: 0.65)
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Zoom Out (⌘-)")

            magnificationInputPill

            Button {
                cancelMagnificationEdit()
                controller.zoom(by: 1.54)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Zoom In (⌘+)")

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
                        .frame(height: 28)
                        .background(
                            Capsule()
                                .fill(active ? OpenLoupeDesign.primaryTint.opacity(0.16) : Color.clear)
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(AppLanguageStore.shared.format("Zoom to %lld×", Int64(preset)))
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
                    .frame(height: 28)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Fit to Window (⌘0)")

            Button {
                cancelMagnificationEdit()
                controller.zoomTo1To1()
            } label: {
                Text("1:1")
                    .font(.footnote.monospacedDigit().weight(isOneToOneActive ? .semibold : .medium))
                    .foregroundStyle(isOneToOneActive ? OpenLoupeDesign.primaryTint : Color.primary)
                    .padding(.horizontal, 7)
                    .frame(height: 28)
                    .background(
                        Capsule()
                            .fill(isOneToOneActive ? OpenLoupeDesign.primaryTint.opacity(0.16) : Color.clear)
                    )
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Actual Pixels 1:1 (⌘1)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .floatingGlassCapsule(interactive: true)
    }

    @ViewBuilder
    private var magnificationInputPill: some View {
        if isEditingMagnification {
            HStack(spacing: 3) {
                TextField("10", text: $magnificationDraft)
                    .textFieldStyle(.plain)
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .multilineTextAlignment(.trailing)
                    .frame(width: 46)
                    .focused($isMagnificationFieldFocused)
                    .onSubmit {
                        commitMagnificationEdit()
                    }
                    .onExitCommand {
                        cancelMagnificationEdit()
                    }

                Text("×")
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)

                Button {
                    commitMagnificationEdit()
                } label: {
                    Image(systemName: "return")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(OpenLoupeDesign.primaryTint)
                        .frame(width: 18, height: 18)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Apply Magnification")
            }
            .padding(.leading, 8)
            .padding(.trailing, 5)
            .frame(height: 28)
            .background(
                Capsule()
                    .fill(Color.primary.opacity(0.10))
            )
            .overlay(
                Capsule()
                    .strokeBorder(OpenLoupeDesign.primaryTint.opacity(0.75), lineWidth: 1.25)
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
                    .frame(minWidth: 62, minHeight: 28)
                    .background(
                        Capsule()
                            .fill(Color.primary.opacity(0.07))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                    )
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .help("Click to enter custom magnification")
        }
    }
}

// MARK: - Top-Left Floating Status & Calibrated Scale Card

private struct TopSlideStatusHUD: View {
    let formatLabel: String
    let dimensionsText: String
    let scaleBar: (pixels: Double, label: String)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(formatLabel)
                    .font(.caption.monospaced().weight(.semibold))
                    .foregroundStyle(OpenLoupeDesign.primaryTint)
                Text(dimensionsText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if let scaleBar {
                HStack(spacing: 8) {
                    Capsule()
                        .fill(Color.primary)
                        .frame(width: CGFloat(scaleBar.pixels), height: 3.5)
                    Text(scaleBar.label)
                        .font(.caption.monospacedDigit().weight(.semibold))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .floatingGlassCard(cornerRadius: 16)
    }
}

// MARK: - Interactive Minimap Navigator Card

private struct MinimapNavigatorView: View {
    let overviewImage: CGImage?
    let slideWidth: Int
    let slideHeight: Int
    let visibleRect: CGRect
    let onJump: (CGPoint) -> Void

    private let maxBoxWidth: CGFloat = 176
    private let maxBoxHeight: CGFloat = 128

    private var mapSize: CGSize {
        let aspect = CGFloat(slideWidth) / CGFloat(max(1, slideHeight))
        if aspect >= maxBoxWidth / maxBoxHeight {
            return CGSize(width: maxBoxWidth, height: max(36, maxBoxWidth / aspect))
        } else {
            return CGSize(width: max(36, maxBoxHeight * aspect), height: maxBoxHeight)
        }
    }

    var body: some View {
        let size = mapSize
        ZStack(alignment: .topLeading) {
            if let img = overviewImage {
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

            let rx = CGFloat(visibleRect.minX / Double(max(1, slideWidth))) * size.width
            let ry = CGFloat(visibleRect.minY / Double(max(1, slideHeight))) * size.height
            let rw = max(8, CGFloat(visibleRect.width / Double(max(1, slideWidth))) * size.width)
            let rh = max(8, CGFloat(visibleRect.height / Double(max(1, slideHeight))) * size.height)

            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .stroke(OpenLoupeDesign.primaryTint, lineWidth: 2)
                .background(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(OpenLoupeDesign.primaryTint.opacity(0.14))
                )
                .frame(width: min(rw, size.width), height: min(rh, size.height))
                .offset(
                    x: min(max(rx, 0), max(0, size.width - min(rw, size.width))),
                    y: min(max(ry, 0), max(0, size.height - min(rh, size.height)))
                )
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(7)
        .floatingGlassCard(cornerRadius: 18)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let nx = min(max((value.location.x - 7) / size.width, 0), 1)
                    let ny = min(max((value.location.y - 7) / size.height, 0), 1)
                    onJump(CGPoint(x: nx, y: ny))
                }
        )
    }
}
