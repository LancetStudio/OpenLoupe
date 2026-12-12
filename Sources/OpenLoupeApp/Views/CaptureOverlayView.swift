import AppKit
import OpenLoupeCore
import SwiftUI

// MARK: - Non-Interactive Canvas Selection & Shutter Flash Overlay (120 Hz Isolated)

struct CaptureCanvasOverlayView: View {
    var controller: SlideDocumentController
    @State private var flashOpacity: Double = 0.0

    private var capture: SlideCaptureController { controller.capture }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                if capture.isOverlayActive && capture.mode != .viewport {
                    if let boxRect = capture.activeSelectionViewRect {
                        selectionOverlay(boxRect: boxRect, canvasSize: geo.size)
                    } else if capture.mode == .freeRegion {
                        emptyRegionPrompt(canvasSize: geo.size)
                    }
                }

                if flashOpacity > 0.001 {
                    shutterFlashLayer(canvasSize: geo.size)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .allowsHitTesting(false)
        .onChange(of: capture.shutterFlashTick) { _, _ in
            flashOpacity = 0.55
            withAnimation(.easeOut(duration: 0.24)) {
                flashOpacity = 0.0
            }
        }
    }

    @ViewBuilder
    private func selectionOverlay(boxRect: CGRect, canvasSize: CGSize) -> some View {
        let isFixed = (capture.mode == .fixedSize)
        let visualW = max(2.0, boxRect.width)
        let visualH = max(2.0, boxRect.height)
        let visualRect = CGRect(
            x: boxRect.midX - visualW * 0.5,
            y: boxRect.midY - visualH * 0.5,
            width: visualW,
            height: visualH
        )

        // Dim exterior using even-odd cutout so interior tissue stays 100% color-accurate
        Path { path in
            path.addRect(CGRect(origin: .zero, size: canvasSize))
            path.addRect(visualRect)
        }
        .fill(Color.black.opacity(0.32), style: FillStyle(eoFill: true))

        // Subtle rule-of-thirds guides only while actively dragging/resizing
        if capture.isDraggingSelection && visualW >= 48 && visualH >= 48 {
            Path { path in
                let x1 = visualRect.minX + visualW / 3.0
                let x2 = visualRect.minX + visualW * 2.0 / 3.0
                let y1 = visualRect.minY + visualH / 3.0
                let y2 = visualRect.minY + visualH * 2.0 / 3.0
                path.move(to: CGPoint(x: x1, y: visualRect.minY))
                path.addLine(to: CGPoint(x: x1, y: visualRect.maxY))
                path.move(to: CGPoint(x: x2, y: visualRect.minY))
                path.addLine(to: CGPoint(x: x2, y: visualRect.maxY))
                path.move(to: CGPoint(x: visualRect.minX, y: y1))
                path.addLine(to: CGPoint(x: visualRect.maxX, y: y1))
                path.move(to: CGPoint(x: visualRect.minX, y: y2))
                path.addLine(to: CGPoint(x: visualRect.maxX, y: y2))
            }
            .stroke(Color.white.opacity(0.34), lineWidth: 0.75)
        }

        // Dual-contrast outer shadow + crisp inner stroke (legible on both white H&E and dark IF)
        Rectangle()
            .stroke(Color.black.opacity(0.55), lineWidth: 3.0)
            .frame(width: visualW, height: visualH)
            .position(x: visualRect.midX, y: visualRect.midY)

        Rectangle()
            .stroke(isFixed ? OpenLoupeDesign.primaryTint : Color.white, lineWidth: 1.5)
            .frame(width: visualW, height: visualH)
            .position(x: visualRect.midX, y: visualRect.midY)

        if isFixed {
            fixedCornerBrackets(rect: visualRect)
        } else {
            freeRegionHandles(rect: visualRect)
        }

        if let spec = capture.resolvedTargetSpec() {
            dimensionBadge(spec: spec, boxRect: visualRect, canvasSize: canvasSize, isFixed: isFixed)
        }
    }

    @ViewBuilder
    private func fixedCornerBrackets(rect: CGRect) -> some View {
        let len = min(16.0, min(rect.width, rect.height) * 0.35)
        if len >= 4.0 {
            Path { p in
                // Top-left
                p.move(to: CGPoint(x: rect.minX, y: rect.minY + len))
                p.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
                p.addLine(to: CGPoint(x: rect.minX + len, y: rect.minY))
                // Top-right
                p.move(to: CGPoint(x: rect.maxX - len, y: rect.minY))
                p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
                p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + len))
                // Bottom-right
                p.move(to: CGPoint(x: rect.maxX, y: rect.maxY - len))
                p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                p.addLine(to: CGPoint(x: rect.maxX - len, y: rect.maxY))
                // Bottom-left
                p.move(to: CGPoint(x: rect.minX + len, y: rect.maxY))
                p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
                p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - len))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.75, lineCap: .round, lineJoin: .round))
            .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
        }
    }

    @ViewBuilder
    private func freeRegionHandles(rect: CGRect) -> some View {
        let points: [CGPoint] = [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.midX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.midY),
            CGPoint(x: rect.maxX, y: rect.maxY),
            CGPoint(x: rect.midX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.maxY),
            CGPoint(x: rect.minX, y: rect.midY)
        ]
        ForEach(0..<points.count, id: \.self) { idx in
            let isCorner = (idx % 2 == 0)
            let size: CGFloat = isCorner ? 10 : 8
            Circle()
                .fill(Color.white)
                .overlay(
                    Circle()
                        .stroke(OpenLoupeDesign.primaryTint, lineWidth: 1.5)
                )
                .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                .frame(width: size, height: size)
                .position(points[idx])
        }
    }

    @ViewBuilder
    private func dimensionBadge(spec: CaptureTargetSpec, boxRect: CGRect, canvasSize: CGSize, isFixed: Bool) -> some View {
        let placeInsideTop = boxRect.minY < 38
        let badgeX = min(max(boxRect.midX, 110), max(110, canvasSize.width - 110))
        let badgeY = placeInsideTop
            ? min(canvasSize.height - 24, max(20, boxRect.minY + 18))
            : max(20, boxRect.minY - 18)

        HStack(spacing: 5) {
            if isFixed {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(OpenLoupeDesign.primaryTint)
            }
            Text(badgeText(for: spec))
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(Color.black.opacity(0.74))
                .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.5))
        )
        .shadow(color: .black.opacity(0.25), radius: 4, y: 1)
        .position(x: badgeX, y: badgeY)
    }

    private func badgeText(for spec: CaptureTargetSpec) -> String {
        var parts: [String] = []
        if capture.mode == .fixedSize && capture.effectiveFixedUnit == .microns, let phys = spec.physicalMicrons {
            parts.append("\(SlideCaptureGeometry.formatMicrons(phys.width)) × \(SlideCaptureGeometry.formatMicrons(phys.height)) µm")
            parts.append("\(spec.outputWidth) × \(spec.outputHeight) px")
        } else {
            parts.append("\(spec.outputWidth) × \(spec.outputHeight) px")
            if let phys = spec.physicalMicrons {
                parts.append("\(SlideCaptureGeometry.formatMicrons(phys.width)) × \(SlideCaptureGeometry.formatMicrons(phys.height)) µm")
            }
            if spec.displayFitRatio < 0.995 {
                parts.append(String(format: "%.1f× HD", spec.supersampleFactor))
            }
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func emptyRegionPrompt(canvasSize: CGSize) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "viewfinder")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(OpenLoupeDesign.primaryTint)
            Text("Drag on the slide to select a capture region")
                .font(.subheadline.weight(.medium))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .floatingGlassCapsule(interactive: false)
        .position(x: canvasSize.width * 0.5, y: canvasSize.height * 0.5)
    }

    @ViewBuilder
    private func shutterFlashLayer(canvasSize: CGSize) -> some View {
        if let rect = capture.lastFlashViewRect {
            Rectangle()
                .fill(Color.white.opacity(flashOpacity))
                .frame(width: max(2, rect.width), height: max(2, rect.height))
                .position(x: rect.midX, y: rect.midY)
        } else {
            Rectangle()
                .fill(Color.white.opacity(flashOpacity * 0.65))
                .frame(width: canvasSize.width, height: canvasSize.height)
        }
    }
}

// MARK: - Interactive Floating Capture Controls, Offscreen Helper & Toast

struct CaptureFloatingControlsLayer: View {
    var controller: SlideDocumentController

    private var capture: SlideCaptureController { controller.capture }

    private var avoidTopLeftHUDOverlapPadding: CGFloat {
        guard controller.showHUD,
              controller.canvasPointSize.width > 10,
              controller.canvasPointSize.width < 660 else {
            return 0
        }
        return 70
    }

    var body: some View {
        ZStack {
            VStack(spacing: 10) {
                HStack(alignment: .top) {
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 10) {
                        if capture.isOverlayActive {
                            CaptureControlCard(controller: controller)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                        if let toast = capture.toast {
                            CaptureToastCard(
                                toast: toast,
                                onReveal: { url in capture.revealFileInFinder(url) },
                                onCopyFile: { url in capture.copySavedFileToClipboard(url) },
                                onDismiss: { capture.dismissToast() }
                            )
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                    .padding(.top, avoidTopLeftHUDOverlapPadding)
                }
                Spacer(minLength: 0)
            }
            .padding(OpenLoupeDesign.pageContentInset)

            if capture.isOverlayActive && capture.isActiveBoxOffscreen {
                Button {
                    capture.recenterActiveBox()
                } label: {
                    Label("Bring Capture Frame Here", systemImage: "scope")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.plain)
                .floatingGlassCapsule(interactive: true)
            }
        }
        .animation(.easeOut(duration: 0.16), value: capture.isOverlayActive)
        .animation(.easeOut(duration: 0.18), value: capture.toast)
    }
}

// MARK: - Floating Liquid Glass Capture Control Card

private struct CaptureControlCard: View {
    var controller: SlideDocumentController

    @State private var widthDraft: String = ""
    @State private var heightDraft: String = ""
    @FocusState private var focusedField: DimensionField?

    private enum DimensionField: Hashable {
        case width
        case height
    }

    private var capture: SlideCaptureController { controller.capture }

    private var modeBinding: Binding<SlideCaptureMode> {
        Binding(
            get: { capture.mode },
            set: { capture.mode = $0 }
        )
    }

    private var formatBinding: Binding<CaptureFileFormat> {
        Binding(
            get: { capture.format },
            set: { capture.format = $0 }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Row 1: Mode switcher + close button
            HStack(spacing: 8) {
                CompactCapsuleSegmentedControl(
                    options: [
                        (.viewport, "Current View"),
                        (.freeRegion, "Region"),
                        (.fixedSize, "Fixed Size")
                    ],
                    selection: modeBinding
                )

                Button {
                    focusedField = nil
                    capture.closeOverlay()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Close Capture Bar (Esc)")
            }

            // Row 2: Mode-specific settings
            modeSettingsRow

            Divider()
                .opacity(0.45)

            // Row 3: Format, scale bar, destination folder
            HStack(spacing: 8) {
                CompactCapsuleSegmentedControl(
                    options: [
                        (.png, "PNG"),
                        (.tiff, "TIFF")
                    ],
                    selection: formatBinding
                )
                .frame(width: 106)

                Button {
                    capture.includeScaleBar.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "ruler")
                            .font(.system(size: 11, weight: .medium))
                        Text("Scale Bar")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(scaleBarActive ? OpenLoupeDesign.primaryTint : Color.secondary)
                    .padding(.horizontal, 9)
                    .frame(height: 26)
                    .background(
                        Capsule()
                            .fill(scaleBarActive ? OpenLoupeDesign.primaryTint.opacity(0.15) : Color.primary.opacity(0.06))
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!capture.canUseMicrons)
                .opacity(capture.canUseMicrons ? 1.0 : 0.45)
                .help("Include Calibrated Scale Bar")

                Spacer(minLength: 4)

                saveDestinationMenu
            }

            // Row 4: Action buttons (Copy, Save As, Capture)
            HStack(spacing: 8) {
                Button {
                    commitDimensionInputs()
                    capture.captureToClipboard()
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .buttonStyle(SoftCapsuleButtonStyle(height: 32))
                .disabled(!capture.canCaptureCurrentSelection)
                .help("Copy Screenshot to Clipboard (⇧⌘C)")

                Button {
                    commitDimensionInputs()
                    capture.captureSaveAs()
                } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 34, height: 32)
                        .background(Capsule().fill(Color.gray.opacity(0.12)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!capture.canCaptureCurrentSelection)
                .help("Save Screenshot As… (⇧⌘S)")

                Button {
                    commitDimensionInputs()
                    capture.captureNow()
                } label: {
                    Label(
                        capture.isCapturing ? "Rendering…" : captureButtonTitle,
                        systemImage: capture.isCapturing ? "hourglass" : "camera.fill"
                    )
                }
                .buttonStyle(ProminentCapsuleButtonStyle(height: 32))
                .disabled(!capture.canCaptureCurrentSelection)
                .help("Capture Screenshot (⌘S / Return)")
            }
        }
        .padding(12)
        .frame(width: 404)
        .floatingGlassCard(cornerRadius: 18)
        .onAppear {
            syncDimensionDraftsFromController()
        }
        .onChange(of: capture.fixedUnit) { _, _ in
            syncDimensionDraftsFromController()
        }
        .onChange(of: capture.effectiveFixedUnit) { _, _ in
            syncDimensionDraftsFromController()
        }
        .onChange(of: capture.mode) { _, _ in
            syncDimensionDraftsFromController()
        }
        .onChange(of: controller.slideGeneration) { _, _ in
            focusedField = nil
            syncDimensionDraftsFromController()
        }
        .onChange(of: capture.fixedWidthPx) { _, _ in
            if focusedField != .width { syncDimensionDraftsFromController() }
        }
        .onChange(of: capture.fixedHeightPx) { _, _ in
            if focusedField != .height { syncDimensionDraftsFromController() }
        }
        .onChange(of: capture.fixedWidthMicrons) { _, _ in
            if focusedField != .width { syncDimensionDraftsFromController() }
        }
        .onChange(of: capture.fixedHeightMicrons) { _, _ in
            if focusedField != .height { syncDimensionDraftsFromController() }
        }
        .onChange(of: widthDraft) { _, newValue in
            if focusedField == .width {
                capture.applyLiveTypedDimension(newValue, isWidth: true)
            }
        }
        .onChange(of: heightDraft) { _, newValue in
            if focusedField == .height {
                capture.applyLiveTypedDimension(newValue, isWidth: false)
            }
        }
        .onChange(of: focusedField) { oldField, newField in
            if oldField != nil && newField == nil {
                commitDimensionInputs()
            }
        }
    }

    private var scaleBarActive: Bool {
        capture.includeScaleBar && capture.canUseMicrons
    }

    private var captureButtonTitle: LocalizedStringKey {
        if capture.alwaysAskSaveLocation {
            return "Save…"
        }
        return "Capture"
    }

    // MARK: - Mode-Specific Row

    @ViewBuilder
    private var modeSettingsRow: some View {
        switch capture.mode {
        case .viewport:
            HStack(spacing: 8) {
                Menu {
                    ForEach([1.0, 2.0, 4.0], id: \.self) { mult in
                        Button {
                            capture.viewportScaleMultiplier = mult
                        } label: {
                            HStack {
                                Text(viewportScaleLabel(mult))
                                if abs(capture.viewportScaleMultiplier - mult) < 0.01 {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    compactMenuPill(title: viewportScaleShortLabel(capture.viewportScaleMultiplier))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Spacer(minLength: 4)

                if let spec = capture.resolvedTargetSpec() {
                    Text(outputSummaryText(spec))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

        case .freeRegion:
            if let spec = capture.resolvedTargetSpec() {
                HStack(spacing: 6) {
                    Menu {
                        ForEach(RegionResolutionPreset.allCases) { preset in
                            Button {
                                capture.regionResolution = preset
                            } label: {
                                HStack {
                                    Text(regionPresetLabel(preset))
                                    if capture.regionResolution == preset {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        compactMenuPill(title: regionPresetShortLabel(capture.regionResolution))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()

                    Text("\(spec.outputWidth) × \(spec.outputHeight) px")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Button {
                        capture.lockFreeRegionAsFixedSize()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "lock")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Lock Size")
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(OpenLoupeDesign.primaryTint)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(Capsule().fill(OpenLoupeDesign.primaryTint.opacity(0.14)))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Lock current box dimensions for consistent capture")

                    Button {
                        capture.clearFreeRegion()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(Color.primary.opacity(0.07)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Redraw capture region")
                }
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "hand.draw")
                        .font(.caption)
                        .foregroundStyle(OpenLoupeDesign.primaryTint)
                    Text("Drag on the slide to draw a box · Hold Shift for square")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(height: 24)
            }

        case .fixedSize:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    dimensionInputBox(label: "W", text: $widthDraft, field: .width)

                    Button {
                        commitDimensionInputs()
                        capture.swapFixedDimensions()
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 24)
                            .background(Circle().fill(Color.primary.opacity(0.07)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Swap Width and Height")

                    dimensionInputBox(label: "H", text: $heightDraft, field: .height)

                    unitTogglePill

                    presetsMenu

                    Button {
                        capture.recenterActiveBox()
                    } label: {
                        Image(systemName: "scope")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(Color.primary.opacity(0.07)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Center Capture Frame in View")
                }

                // Secondary info strip for fixed mode (µm output resolution picker or live physical/px readout)
                HStack(spacing: 8) {
                    if capture.effectiveFixedUnit == .microns {
                        Menu {
                            ForEach(MicronsResolutionPreset.allCases) { preset in
                                Button {
                                    capture.micronsResolution = preset
                                } label: {
                                    HStack {
                                        Text(micronsPresetLabel(preset))
                                        if capture.micronsResolution == preset {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            compactMenuPill(title: micronsPresetShortLabel(capture.micronsResolution))
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    } else {
                        Text("Fixed pixel viewfinder")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 4)

                    if let spec = capture.resolvedTargetSpec() {
                        Text(outputSummaryText(spec))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    private func dimensionInputBox(label: LocalizedStringKey, text: Binding<String>, field: DimensionField) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField("", text: text)
                .textFieldStyle(.plain)
                .font(.caption.monospacedDigit().weight(.medium))
                .multilineTextAlignment(.trailing)
                .frame(width: 54)
                .focused($focusedField, equals: field)
                .onSubmit {
                    commitDimensionInputs()
                    focusedField = nil
                }
                .onExitCommand {
                    syncDimensionDraftsFromController()
                    focusedField = nil
                }
        }
        .padding(.horizontal, 7)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.07))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    focusedField == field ? OpenLoupeDesign.primaryTint.opacity(0.8) : Color.primary.opacity(0.10),
                    lineWidth: focusedField == field ? 1.2 : 0.5
                )
        )
    }

    private var unitTogglePill: some View {
        HStack(spacing: 2) {
            unitButton(unit: .pixels, label: "px", enabled: true)
            unitButton(unit: .microns, label: "µm", enabled: capture.canUseMicrons)
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
        .help(capture.canUseMicrons ? "Switch between fixed pixel viewfinder (px) and real tissue size (µm)" : "Slide lacks µm/px calibration")
    }

    private func unitButton(unit: FixedCaptureUnit, label: String, enabled: Bool) -> some View {
        let selected = (capture.effectiveFixedUnit == unit)
        return Button {
            commitDimensionInputs()
            capture.fixedUnit = unit
        } label: {
            Text(label)
                .font(.caption.weight(selected ? .semibold : .medium))
                .foregroundStyle(selected ? .white : (enabled ? Color.primary : Color.secondary.opacity(0.45)))
                .frame(width: 30, height: 22)
                .background(
                    Group {
                        if selected {
                            Capsule().fill(OpenLoupeDesign.primaryTint)
                        }
                    }
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    private var presetsMenu: some View {
        Menu {
            Section("Pixels (Fixed Viewfinder)") {
                ForEach(Array(SlideCaptureGeometry.pixelPresets.enumerated()), id: \.offset) { _, preset in
                    Button("\(preset.width) × \(preset.height) px") {
                        focusedField = nil
                        capture.applyPixelPreset(width: preset.width, height: preset.height)
                    }
                }
            }
            if capture.canUseMicrons {
                Section("Physical Size (Tissue µm)") {
                    ForEach(Array(SlideCaptureGeometry.micronPresets.enumerated()), id: \.offset) { _, preset in
                        let w = SlideCaptureGeometry.formatMicrons(preset.width)
                        let h = SlideCaptureGeometry.formatMicrons(preset.height)
                        Button("\(w) × \(h) µm") {
                            focusedField = nil
                            capture.applyMicronPreset(width: preset.width, height: preset.height)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.primary.opacity(0.07)))
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Size Presets")
    }

    private var saveDestinationMenu: some View {
        Menu {
            Button {
                _ = capture.chooseSaveFolder()
            } label: {
                Label("Choose Save Folder…", systemImage: "folder.badge.plus")
            }

            if capture.saveFolderName != nil {
                Button {
                    capture.revealSaveFolderInFinder()
                } label: {
                    Label("Show Folder in Finder", systemImage: "arrow.up.forward.square")
                }
            }

            Divider()

            Button {
                capture.alwaysAskSaveLocation = false
                if capture.saveFolderName == nil {
                    _ = capture.chooseSaveFolder()
                }
            } label: {
                HStack {
                    Text("Auto-Save to Folder")
                    if !capture.alwaysAskSaveLocation {
                        Image(systemName: "checkmark")
                    }
                }
            }

            Button {
                capture.alwaysAskSaveLocation = true
            } label: {
                HStack {
                    Text("Ask Save Location Every Time")
                    if capture.alwaysAskSaveLocation {
                        Image(systemName: "checkmark")
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: capture.alwaysAskSaveLocation ? "questionmark.folder" : "folder.fill")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(OpenLoupeDesign.primaryTint)
                Text(destinationLabel)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 118, alignment: .leading)
                if !capture.alwaysAskSaveLocation && capture.savedCountThisSession > 0 {
                    Text("\(capture.savedCountThisSession)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(OpenLoupeDesign.primaryTint))
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(Capsule().fill(Color.primary.opacity(0.06)))
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Auto-save destination folder for consecutive screenshots")
    }

    private var destinationLabel: String {
        if capture.alwaysAskSaveLocation {
            return AppLanguageStore.shared.string("Ask Each Time")
        }
        return capture.saveFolderName ?? AppLanguageStore.shared.string("Choose Folder…")
    }

    private func compactMenuPill(title: String) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.caption.weight(.medium))
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
    }

    private func syncDimensionDraftsFromController() {
        switch capture.effectiveFixedUnit {
        case .pixels:
            widthDraft = "\(capture.fixedWidthPx)"
            heightDraft = "\(capture.fixedHeightPx)"
        case .microns:
            widthDraft = SlideCaptureGeometry.formatMicrons(capture.fixedWidthMicrons)
            heightDraft = SlideCaptureGeometry.formatMicrons(capture.fixedHeightMicrons)
        }
    }

    private func commitDimensionInputs() {
        _ = capture.applyFixedDimensions(widthText: widthDraft, heightText: heightDraft)
        syncDimensionDraftsFromController()
    }

    private func outputSummaryText(_ spec: CaptureTargetSpec) -> String {
        var parts = ["\(spec.outputWidth) × \(spec.outputHeight) px"]
        if let phys = spec.physicalMicrons {
            parts.append("\(SlideCaptureGeometry.formatMicrons(phys.width)) × \(SlideCaptureGeometry.formatMicrons(phys.height)) µm")
        }
        return parts.joined(separator: " · ")
    }

    private func viewportScaleLabel(_ mult: Double) -> String {
        switch mult {
        case 1.0: return AppLanguageStore.shared.string("1× Screen Resolution")
        case 2.0: return AppLanguageStore.shared.string("2× High-DPI")
        default: return AppLanguageStore.shared.string("4× Publication")
        }
    }

    private func viewportScaleShortLabel(_ mult: Double) -> String {
        "\(Int(mult.rounded()))×"
    }

    private func regionPresetLabel(_ preset: RegionResolutionPreset) -> String {
        switch preset {
        case .screen1x: return AppLanguageStore.shared.string("1× Screen Resolution")
        case .screen2x: return AppLanguageStore.shared.string("2× High-DPI")
        case .screen4x: return AppLanguageStore.shared.string("4× Publication")
        case .native1to1: return AppLanguageStore.shared.string("Native 1:1 Pixels")
        }
    }

    private func regionPresetShortLabel(_ preset: RegionResolutionPreset) -> String {
        switch preset {
        case .screen1x: return "1×"
        case .screen2x: return "2×"
        case .screen4x: return "4×"
        case .native1to1: return "1:1"
        }
    }

    private func micronsPresetLabel(_ preset: MicronsResolutionPreset) -> String {
        switch preset {
        case .native1to1: return AppLanguageStore.shared.string("Native 1:1 Pixels")
        case .longEdge1024: return AppLanguageStore.shared.string("Long Edge 1024 px")
        case .longEdge2048: return AppLanguageStore.shared.string("Long Edge 2048 px")
        case .longEdge4096: return AppLanguageStore.shared.string("Long Edge 4096 px")
        }
    }

    private func micronsPresetShortLabel(_ preset: MicronsResolutionPreset) -> String {
        switch preset {
        case .native1to1: return AppLanguageStore.shared.string("Native 1:1")
        case .longEdge1024: return "1024 px"
        case .longEdge2048: return "2048 px"
        case .longEdge4096: return "4096 px"
        }
    }
}

// MARK: - Compact Segmented Pill for Floating Bar

private struct CompactCapsuleSegmentedControl<Selection: Hashable & Identifiable>: View {
    let options: [(Selection, LocalizedStringKey)]
    @Binding var selection: Selection

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.0.id) { item, title in
                let selected = (item == selection)
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        selection = item
                    }
                } label: {
                    Text(title)
                        .font(.caption.weight(selected ? .semibold : .medium))
                        .foregroundStyle(selected ? .white : .primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(height: 22)
                        .background(
                            Group {
                                if selected {
                                    Capsule().fill(OpenLoupeDesign.primaryTint)
                                }
                            }
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
    }
}

// MARK: - Capture Confirmation Toast Card

private struct CaptureToastCard: View {
    let toast: CaptureToast
    let onReveal: (URL) -> Void
    let onCopyFile: (URL) -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if let cg = toast.previewImage {
                Image(decorative: cg, scale: 1.0)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.primary.opacity(0.14), lineWidth: 0.5)
                    )
            } else {
                Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(toast.isError ? .red : .green)
                    .frame(width: 30, height: 30)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(toast.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(toast.subtitle)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if let url = toast.savedFileURL {
                Button {
                    onReveal(url)
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Show in Finder")

                Button {
                    onCopyFile(url)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Copy to Clipboard")
            }

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(width: 360)
        .floatingGlassCard(cornerRadius: 16)
    }
}
