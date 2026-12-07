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
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                    .background(Color.accentColor.opacity(0.08))
                    .padding(12)
                    .allowsHitTesting(false)
            }
        }
        .frame(minWidth: 880, minHeight: 580)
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
            parts.append("\(meta.channels.count) ch IF")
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

                if controller.showHUD {
                    hudOverlays
                }
            }

            if controller.showInspector {
                Divider()
                InspectorSidebarView(controller: controller)
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.easeOut(duration: 0.16), value: controller.showInspector)
    }

    private var hudOverlays: some View {
        VStack {
            Spacer()
            HStack(alignment: .bottom, spacing: 14) {
                // Bottom-left: Calibrated Scale Bar
                if let bar = controller.currentScaleBar {
                    ScaleBarHUDView(
                        widthPoints: bar.pixels,
                        label: bar.label,
                        isDarkSlide: controller.metadata?.colorMode == .fluorescenceMultiChannel
                    )
                }

                Spacer()

                // Bottom-center: Zoom & Magnification Controls
                zoomPill

                Spacer()

                // Bottom-right: Interactive Minimap Navigator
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
            .padding(16)
        }
        .allowsHitTesting(true)
    }

    private var zoomPill: some View {
        HStack(spacing: 6) {
            Button {
                controller.zoom(by: 0.65)
            } label: {
                Image(systemName: "minus")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help("Zoom Out (⌘-)")

            Divider().frame(height: 14)

            Button {
                controller.fitToWindow()
            } label: {
                Text(zoomLabelText)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .frame(minWidth: 52)
            }
            .buttonStyle(.plain)
            .help("Fit Slide to Window (⌘0)")

            Divider().frame(height: 14)

            Button {
                controller.zoom(by: 1.54)
            } label: {
                Image(systemName: "plus")
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .help("Zoom In (⌘+)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.primary.opacity(0.14), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
    }

    private var zoomLabelText: String {
        if let mag = controller.currentEffectiveMagnification {
            if mag >= 10 {
                return String(format: "%.1f×", mag)
            } else {
                return String(format: "%.2f×", mag)
            }
        }
        return "\(Int((controller.viewport.scale * 100).rounded()))%"
    }

    // MARK: - Welcome Drop View

    private var welcomeDropView: some View {
        VStack(spacing: 22) {
            Spacer()

            VStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color.accentColor.opacity(0.22), Color.cyan.opacity(0.12)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 82, height: 82)
                        .overlay(
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .stroke(Color.accentColor.opacity(0.35), lineWidth: 1)
                        )
                    Image(systemName: "magnifyingglass.circle.fill")
                        .font(.system(size: 42, weight: .light))
                        .foregroundStyle(Color.accentColor)
                }

                Text("OpenLoupe")
                    .font(.system(size: 28, weight: .semibold, design: .rounded))

                Text("Drop a whole-slide image or MRXS folder here to inspect")
                    .font(.body)
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    ForEach([".mrxs", ".svs", ".ndpi", ".ome.tif", ".tif"], id: \.self) { fmt in
                        Text(fmt)
                            .font(.caption.monospaced().weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                }
                .padding(.top, 2)
            }

            HStack(spacing: 12) {
                Button {
                    controller.openPanelForFile()
                } label: {
                    Label("Open Slide…", systemImage: "doc.badge.plus")
                        .frame(minWidth: 132)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button {
                    controller.openPanelForFolder()
                } label: {
                    Label("Open MRXS Folder…", systemImage: "folder")
                        .frame(minWidth: 152)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            if !controller.recentSlides.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Recent Slides")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Clear") {
                            controller.clearRecentSlides()
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    VStack(spacing: 4) {
                        ForEach(controller.recentSlides.prefix(5)) { entry in
                            Button {
                                controller.openRecentSlide(entry)
                            } label: {
                                HStack(spacing: 10) {
                                    Text(entry.formatLabel)
                                        .font(.caption2.monospaced().weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                                        .foregroundStyle(Color.accentColor)
                                    Text(entry.title)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxWidth: 460)
                .padding(.top, 6)
            }

            Spacer()

            Text("Open-source MIT microscopy viewer · Research & educational use only — not for clinical diagnosis.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.bottom, 16)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var loadingOverlay: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text("Opening slide…")
                .font(.callout.weight(.medium))
        }
        .padding(22)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.2), radius: 14)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var viewerToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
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
                    controller.fitToWindow()
                } label: {
                    Label("Fit", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                .help("Fit to Window (⌘0)")

                Button {
                    controller.zoomTo1To1()
                } label: {
                    Label("1:1", systemImage: "1.magnifyingglass")
                }
                .help("Actual Pixels 1:1 (⌘1)")

                Button {
                    controller.showMinimap.toggle()
                } label: {
                    Label("Navigator", systemImage: controller.showMinimap ? "map.fill" : "map")
                }
                .help("Toggle Minimap Navigator (M)")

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

// MARK: - Scale Bar HUD

private struct ScaleBarHUDView: View {
    let widthPoints: Double
    let label: String
    let isDarkSlide: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.primary)
            Rectangle()
                .fill(.primary)
                .frame(width: min(max(widthPoints, 28), 260), height: 3)
                .clipShape(Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.14), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
    }
}

// MARK: - Interactive Minimap Navigator

private struct MinimapNavigatorView: View {
    let overviewImage: CGImage?
    let slideWidth: Int
    let slideHeight: Int
    let visibleRect: CGRect
    let onJump: (CGPoint) -> Void

    private let maxBoxWidth: CGFloat = 172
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
                Image(nsImage: NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height)))
                    .resizable()
                    .interpolation(.medium)
                    .frame(width: size.width, height: size.height)
            } else {
                Rectangle()
                    .fill(Color.black.opacity(0.35))
                    .frame(width: size.width, height: size.height)
                    .overlay(ProgressView().controlSize(.small))
            }

            // Viewport indicator rectangle
            let rx = CGFloat(visibleRect.minX / Double(max(1, slideWidth))) * size.width
            let ry = CGFloat(visibleRect.minY / Double(max(1, slideHeight))) * size.height
            let rw = max(8, CGFloat(visibleRect.width / Double(max(1, slideWidth))) * size.width)
            let rh = max(8, CGFloat(visibleRect.height / Double(max(1, slideHeight))) * size.height)

            Rectangle()
                .stroke(Color.accentColor, lineWidth: 1.75)
                .background(Color.accentColor.opacity(0.12))
                .frame(width: min(rw, size.width), height: min(rh, size.height))
                .offset(
                    x: min(max(rx, 0), max(0, size.width - min(rw, size.width))),
                    y: min(max(ry, 0), max(0, size.height - min(rh, size.height)))
                )
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .padding(5)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.primary.opacity(0.16), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.22), radius: 10, y: 3)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let nx = min(max((value.location.x - 5) / size.width, 0), 1)
                    let ny = min(max((value.location.y - 5) / size.height, 0), 1)
                    onJump(CGPoint(x: nx, y: ny))
                }
        )
    }
}
