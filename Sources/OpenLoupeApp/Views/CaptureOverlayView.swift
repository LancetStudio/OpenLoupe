import AppKit
import OpenLoupeCore
import SwiftUI

// MARK: - Non-Interactive Canvas Selection & Shutter Flash Overlay (120 Hz Isolated)

struct CaptureCanvasOverlayView: View {
    var controller: SlideDocumentController
    var rightPanelFrame: CGRect = .zero
    @State private var flashOpacity: Double = 0.0
    @State private var measuredBadgeSize: CGSize = CGSize(width: 220, height: 26)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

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
            guard !reduceMotion else {
                flashOpacity = 0.0
                return
            }
            flashOpacity = 0.48
            withAnimation(.easeOut(duration: 0.22)) {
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
            .stroke(Color.white, lineWidth: 1.5)
            .frame(width: visualW, height: visualH)
            .position(x: visualRect.midX, y: visualRect.midY)

        if isFixed {
            fixedCornerBrackets(rect: visualRect)
        } else {
            freeRegionHandles(rect: visualRect)
        }

        if let spec = capture.resolvedTargetSpec(requireValidDrafts: false) {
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
                        .stroke(Color.black, lineWidth: 1.5)
                )
                .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                .frame(width: size, height: size)
                .position(points[idx])
        }
    }

    @ViewBuilder
    private func dimensionBadge(spec: CaptureTargetSpec, boxRect: CGRect, canvasSize: CGSize, isFixed: Bool) -> some View {
        let fallbackW: CGFloat = min(436, max(356, canvasSize.width - OpenLoupeDesign.pageContentInset * 2))
        let effectiveRightPanel: CGRect? = {
            guard capture.isOverlayActive else { return nil }
            if !rightPanelFrame.isEmpty {
                return rightPanelFrame
            }
            let fallbackH: CGFloat = (capture.mode == .fixedSize ? 286 : (capture.mode == .viewport ? 210 : 244))
            return CGRect(
                x: max(0, canvasSize.width - (fallbackW + OpenLoupeDesign.pageContentInset)),
                y: OpenLoupeDesign.pageContentInset,
                width: fallbackW,
                height: fallbackH
            )
        }()
        let pos = SlideCaptureGeometry.dimensionBadgePosition(
            boxRect: boxRect,
            canvasSize: canvasSize,
            badgeSize: measuredBadgeSize,
            rightPanelFrame: effectiveRightPanel
        )

        HStack(spacing: 5) {
            if isFixed {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .accessibilityHidden(true)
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
                .fill(Color.black.opacity(reduceTransparency ? 0.96 : 0.82))
                .overlay(Capsule().stroke(Color.white.opacity(reduceTransparency ? 0.36 : 0.22), lineWidth: 0.75))
        )
        .shadow(color: .black.opacity(0.28), radius: 4, y: 1)
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { newSize in
            if newSize.width > 10 && newSize.height > 10 &&
                (abs(measuredBadgeSize.width - newSize.width) > 0.5 || abs(measuredBadgeSize.height - newSize.height) > 0.5) {
                measuredBadgeSize = newSize
            }
        }
        .position(x: pos.x, y: pos.y)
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
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Drag on the slide to select a capture region")
                .font(.subheadline.weight(.medium))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .floatingGlassCapsule()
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
    private static let dragSpaceName = "OpenLoupe.CaptureFloatingControlsLayer"

    var controller: SlideDocumentController
    var topLeftHUDSize: CGSize = .zero
    var onControlCardFrameChanged: (CGRect) -> Void = { _ in }
    @State private var layerSize: CGSize = .zero
    @State private var controlCardSize: CGSize = .zero
    @State private var toastSize: CGSize = CGSize(width: 376, height: 62)
    @State private var cardUserOrigin: CGPoint?
    @State private var dragStartOrigin: CGPoint?
    @State private var isDraggingCard = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var capture: SlideCaptureController { controller.capture }

    private var effectiveCanvasSize: CGSize {
        if layerSize.width > 10 && layerSize.height > 10 {
            return layerSize
        }
        return controller.canvasPointSize
    }

    private var adaptiveControlCardWidth: CGFloat {
        let available = effectiveCanvasSize.width
        guard available > 10 else { return 436 }
        return min(436, max(356, available - OpenLoupeDesign.pageContentInset * 2))
    }

    private var resolvedControlCardSize: CGSize {
        let cardW = controlCardSize.width > 1 ? controlCardSize.width : adaptiveControlCardWidth
        let cardH = controlCardSize.height > 1
            ? controlCardSize.height
            : (capture.mode == .fixedSize ? 294 : (capture.mode == .viewport ? 218 : 252))
        return CGSize(width: cardW, height: cardH)
    }

    private var resolvedControlCardOrigin: CGPoint {
        SlideCaptureGeometry.floatingControlCardOrigin(
            userOrigin: cardUserOrigin,
            cardSize: resolvedControlCardSize,
            canvasSize: effectiveCanvasSize,
            topLeftHUDSize: topLeftHUDSize,
            inset: OpenLoupeDesign.pageContentInset
        )
    }

    private var computedControlCardFrame: CGRect {
        guard capture.isOverlayActive,
              effectiveCanvasSize.width > 10 else {
            return .zero
        }
        return CGRect(origin: resolvedControlCardOrigin, size: resolvedControlCardSize)
    }

    private var resolvedToastOrigin: CGPoint {
        let inset = OpenLoupeDesign.pageContentInset
        let width = toastSize.width > 1 ? toastSize.width : 376
        let height = toastSize.height > 1 ? toastSize.height : 62
        let x = max(0, effectiveCanvasSize.width - inset - width)
        let y = SlideCaptureGeometry.floatingToastTopOffset(
            canvasSize: effectiveCanvasSize,
            topLeftHUDSize: topLeftHUDSize,
            toastWidth: width,
            toastHeight: height,
            controlCardFrame: capture.isOverlayActive ? computedControlCardFrame : nil,
            inset: inset
        )
        return CGPoint(x: x, y: y)
    }

    private var cardTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98, anchor: .center))
    }

    private var toastTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top))
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if capture.isOverlayActive {
                CaptureControlCard(
                    controller: controller,
                    isDraggingCard: isDraggingCard,
                    hasCustomPosition: cardUserOrigin != nil,
                    dragCoordinateSpaceName: Self.dragSpaceName,
                    onDragChanged: { translation in
                        if dragStartOrigin == nil {
                            dragStartOrigin = resolvedControlCardOrigin
                            isDraggingCard = true
                            NSCursor.closedHand.set()
                        }
                        if let start = dragStartOrigin {
                            let proposed = CGPoint(
                                x: start.x + translation.width,
                                y: start.y + translation.height
                            )
                            cardUserOrigin = SlideCaptureGeometry.floatingControlCardOrigin(
                                userOrigin: proposed,
                                cardSize: resolvedControlCardSize,
                                canvasSize: effectiveCanvasSize,
                                topLeftHUDSize: topLeftHUDSize,
                                inset: OpenLoupeDesign.pageContentInset
                            )
                        }
                    },
                    onDragEnded: { hoveringHandle in
                        dragStartOrigin = nil
                        isDraggingCard = false
                        (hoveringHandle ? NSCursor.openHand : NSCursor.arrow).set()
                    },
                    onResetPosition: {
                        dragStartOrigin = nil
                        isDraggingCard = false
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                            cardUserOrigin = nil
                        }
                    }
                )
                .onGeometryChange(for: CGSize.self) { proxy in
                    proxy.size
                } action: { newSize in
                    if abs(controlCardSize.width - newSize.width) > 0.5 || abs(controlCardSize.height - newSize.height) > 0.5 {
                        controlCardSize = newSize
                    }
                }
                .offset(x: resolvedControlCardOrigin.x, y: resolvedControlCardOrigin.y)
                .transition(cardTransition)
            }

            if let toast = capture.toast {
                CaptureToastCard(
                    toast: toast,
                    onReveal: { url in
                        capture.revealFileInFinder(
                            url,
                            folderScopeBookmarkData: toast.folderScopeBookmarkData
                        )
                    },
                    onCopyFile: { url in
                        capture.copySavedFileToClipboard(
                            url,
                            folderScopeBookmarkData: toast.folderScopeBookmarkData
                        )
                    },
                    onDismiss: { capture.dismissToast() },
                    onHoverChanged: { hovered in capture.setToastHovered(hovered) }
                )
                .onGeometryChange(for: CGSize.self) { proxy in
                    proxy.size
                } action: { newSize in
                    if newSize.width > 10 && newSize.height > 10 &&
                        (abs(toastSize.width - newSize.width) > 0.5 || abs(toastSize.height - newSize.height) > 0.5) {
                        toastSize = newSize
                    }
                }
                .offset(x: resolvedToastOrigin.x, y: resolvedToastOrigin.y)
                .transition(toastTransition)
            }

            if capture.isOverlayActive && capture.isActiveBoxOffscreen {
                VStack {
                    Spacer(minLength: 0)
                    HStack {
                        Spacer(minLength: 0)
                        Button {
                            capture.recenterActiveBox()
                        } label: {
                            Label("Bring Capture Frame Here", systemImage: "scope")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(InteractiveIconButtonStyle(minHeight: 34))
                        .floatingGlassCapsule()
                        Spacer(minLength: 0)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            Color.clear
                .allowsHitTesting(false)
                .onGeometryChange(for: CGSize.self) { proxy in
                    proxy.size
                } action: { newSize in
                    if abs(layerSize.width - newSize.width) > 0.5 || abs(layerSize.height - newSize.height) > 0.5 {
                        layerSize = newSize
                    }
                }
        }
        .coordinateSpace(name: Self.dragSpaceName)
        .onChange(of: computedControlCardFrame, initial: true) { _, newFrame in
            onControlCardFrameChanged(newFrame)
        }
        .onChange(of: capture.isOverlayActive) { _, active in
            if !active {
                controlCardSize = .zero
                if isDraggingCard {
                    dragStartOrigin = nil
                    isDraggingCard = false
                    NSCursor.arrow.set()
                }
            }
        }
        .onChange(of: controller.metadata == nil) { _, isClosed in
            if isClosed {
                cardUserOrigin = nil
                dragStartOrigin = nil
                if isDraggingCard {
                    isDraggingCard = false
                    NSCursor.arrow.set()
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: capture.isOverlayActive)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: capture.toast)
    }
}

// MARK: - Floating Frosted Capture Control Card

private struct CaptureControlCard: View {
    var controller: SlideDocumentController
    var isDraggingCard: Bool
    var hasCustomPosition: Bool
    var dragCoordinateSpaceName: String
    var onDragChanged: (CGSize) -> Void
    var onDragEnded: (Bool) -> Void
    var onResetPosition: () -> Void

    @FocusState private var focusedField: ControlField?
    @State private var isHoveringDragHandle = false
    @Environment(\.colorSchemeContrast) private var contrast

    private enum ControlField: Hashable {
        case width
        case height
        case filename
    }

    private var capture: SlideCaptureController { controller.capture }

    private var modeBinding: Binding<SlideCaptureMode> {
        Binding(
            get: { capture.mode },
            set: {
                focusedField = nil
                capture.mode = $0
            }
        )
    }

    private var formatBinding: Binding<CaptureFileFormat> {
        Binding(
            get: { capture.format },
            set: { capture.format = $0 }
        )
    }

    private var unitBinding: Binding<FixedCaptureUnit> {
        Binding(
            get: { capture.effectiveFixedUnit },
            set: { newValue in
                focusedField = nil
                _ = capture.commitAllFixedDimensionDrafts()
                capture.fixedUnit = newValue
            }
        )
    }

    private var widthDraftBinding: Binding<String> {
        Binding(
            get: { capture.fixedWidthDraft },
            set: { capture.updateFixedDimensionDraft($0, isWidth: true) }
        )
    }

    private var heightDraftBinding: Binding<String> {
        Binding(
            get: { capture.fixedHeightDraft },
            set: { capture.updateFixedDimensionDraft($0, isWidth: false) }
        )
    }

    private var filenameBinding: Binding<String> {
        Binding(
            get: { capture.customFilenameStem },
            set: { capture.customFilenameStem = $0 }
        )
    }

    private var adaptiveCardWidth: CGFloat {
        let available = controller.canvasPointSize.width
        guard available > 10 else { return 436 }
        return min(436, max(356, available - OpenLoupeDesign.pageContentInset * 2))
    }

    private var dragHandleBar: some View {
        ZStack {
            Capsule()
                .fill(
                    Color.primary.opacity(
                        isDraggingCard ? 0.44 : (isHoveringDragHandle ? 0.30 : 0.16)
                    )
                )
                .frame(width: 38, height: 4)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 16)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHoveringDragHandle = hovering
            if !isDraggingCard {
                (hovering ? NSCursor.openHand : NSCursor.arrow).set()
            }
        }
        .onTapGesture(count: 2) {
            if hasCustomPosition {
                onResetPosition()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .named(dragCoordinateSpaceName))
                .onChanged { value in
                    onDragChanged(value.translation)
                }
                .onEnded { _ in
                    onDragEnded(isHoveringDragHandle)
                }
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Move Capture Panel")
        .accessibilityHint("Drag to Move · Double-Click to Reset Position")
        .accessibilityAction(named: Text("Reset Panel Position")) {
            onResetPosition()
        }
        .help(
            hasCustomPosition
                ? "Drag to Move · Double-Click to Reset Position"
                : "Drag to Move"
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                dragHandleBar

                // Row 1: Mode switcher + close button
                HStack(spacing: 8) {
                    Picker("Capture Mode", selection: modeBinding) {
                        Text("Current View").tag(SlideCaptureMode.viewport)
                        Text("Region").tag(SlideCaptureMode.freeRegion)
                        Text("Fixed Size").tag(SlideCaptureMode.fixedSize)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.regular)

                    Button {
                        focusedField = nil
                        capture.closeOverlay()
                        controller.focusCanvas()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(InteractiveIconButtonStyle(minWidth: 28, minHeight: 28, showsRestingFill: true))
                    .accessibilityLabel("Close Capture & Export")
                    .help("Close Capture & Export (Esc)")
                }
            }

            // Row 2 (& compact viewport format row): Mode-specific settings
            modeSettingsRow

            // Row 3: Format & calibrated scale bar (folded into Row 2 for compact viewport mode)
            if capture.mode != .viewport {
                formatAndScaleBarRow
            }

            // Contextual scientific accuracy notices (8192 px cap, uncalibrated fallback, small scale bar)
            if hasContextualNotices {
                VStack(alignment: .leading, spacing: 4) {
                    if capture.isCurrentTargetScaledDownToLimit {
                        Label("Scaled down to the 8192 px maximum edge.", systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if capture.mode == .fixedSize && capture.fixedUnit == .microns && !capture.canUseMicrons {
                        Label("Slide lacks µm/px calibration; using fixed pixels.", systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if scaleBarActive && !scaleBarWillFit {
                        Label("Output size is too small to fit a calibrated scale bar.", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            // Row 4: Prominent File Name & Save Location card
            exportDestinationSection

            // Row 5: Action buttons (Copy, optional Save As…, primary Save / Save…)
            HStack(spacing: 8) {
                Button {
                    guard prepareForCaptureAction() else { return }
                    capture.captureToClipboard()
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .softCapsuleActionButton(controlSize: .regular)
                .disabled(!capture.canCaptureCurrentSelection)
                .help("Copy Screenshot to Clipboard (⇧⌘C)")

                if capture.usesDirectFolderSave {
                    Button {
                        guard prepareForCaptureAction() else { return }
                        capture.captureSaveAs()
                    } label: {
                        Label("Save As…", systemImage: "square.and.arrow.down")
                    }
                    .softCapsuleActionButton(controlSize: .regular)
                    .disabled(!capture.canCaptureCurrentSelection)
                    .help("Save Screenshot As… (⇧⌘S)")
                }

                Button {
                    guard prepareForCaptureAction() else { return }
                    capture.captureNow()
                } label: {
                    Label(
                        capture.isCapturing ? "Rendering…" : primarySaveButtonTitle,
                        systemImage: capture.isCapturing
                            ? "hourglass"
                            : (capture.usesDirectFolderSave ? "camera.fill" : "square.and.arrow.down")
                    )
                    .frame(maxWidth: .infinity)
                }
                .prominentCapsuleActionButton(controlSize: .regular)
                .disabled(!capture.canCaptureCurrentSelection)
                .help(capture.usesDirectFolderSave ? "Save Screenshot (⌘S / Return)" : "Save Screenshot As… (⌘S / ⇧⌘S)")
            }
        }
        .padding(.top, 5)
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .frame(width: adaptiveCardWidth)
        .floatingGlassCard(cornerRadius: 18)
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .named(dragCoordinateSpaceName))
                .onChanged { value in
                    onDragChanged(value.translation)
                }
                .onEnded { _ in
                    onDragEnded(isHoveringDragHandle)
                }
        )
        .onExitCommand {
            if focusedField == nil {
                capture.closeOverlay()
                controller.focusCanvas()
            }
        }
        .onAppear {
            capture.syncFixedDimensionDrafts()
        }
        .onDisappear {
            if isHoveringDragHandle || isDraggingCard {
                isHoveringDragHandle = false
                NSCursor.arrow.set()
            }
        }
        .onChange(of: controller.slideGeneration) { _, _ in
            focusedField = nil
        }
        .onChange(of: focusedField) { oldField, newField in
            if let oldField, oldField != newField {
                switch oldField {
                case .width, .height:
                    if !capture.consumeSuppressedFixedDraftCommit() {
                        let clearedFixedFocus = (newField != .width && newField != .height)
                        _ = capture.commitFixedDimensionDraft(
                            isWidth: oldField == .width,
                            clearSnapshotIfAllValid: clearedFixedFocus
                        )
                    }
                case .filename:
                    if !capture.consumeSuppressedFilenameCommit() {
                        capture.commitFilenameDraft()
                    }
                }
            }
            if newField == .width || newField == .height {
                capture.beginEditingFixedDimension()
            } else if newField == .filename {
                capture.beginEditingFilename()
            }
        }
    }

    private func prepareForCaptureAction() -> Bool {
        guard capture.hasValidFixedDimensionDrafts else { return false }
        let hadFilenameFocus = (focusedField == .filename)
        focusedField = nil
        if hadFilenameFocus {
            capture.commitFilenameDraft()
        } else if !capture.customFilenameStem.isEmpty {
            capture.commitFilenameDraft()
        }
        if capture.mode == .fixedSize {
            guard capture.commitAllFixedDimensionDrafts() else { return false }
        }
        controller.focusCanvas()
        return true
    }

    private var hasContextualNotices: Bool {
        capture.isCurrentTargetScaledDownToLimit
            || (capture.mode == .fixedSize && capture.fixedUnit == .microns && !capture.canUseMicrons)
            || (scaleBarActive && !scaleBarWillFit)
    }

    private var scaleBarActive: Bool {
        capture.includeScaleBar && capture.canUseMicrons
    }

    private var scaleBarWillFit: Bool {
        guard scaleBarActive,
              let mpp0 = controller.metadata?.micronsPerPixelX, mpp0 > 0,
              let spec = capture.resolvedTargetSpec(requireValidDrafts: false),
              spec.outputWidth > 0, spec.outputHeight > 0, spec.level0Rect.width > 0 else {
            return true
        }
        let outputMPP = mpp0 * (Double(spec.level0Rect.width) / Double(spec.outputWidth))
        return SlideCompositor.canFitScaleBar(
            outputWidth: spec.outputWidth,
            outputHeight: spec.outputHeight,
            micronsPerPixel: outputMPP
        )
    }

    private var primarySaveButtonTitle: LocalizedStringKey {
        capture.usesDirectFolderSave ? "Save" : "Save…"
    }

    private var formatAndScaleBarRow: some View {
        HStack(spacing: 8) {
            Picker("File Format", selection: formatBinding) {
                Text("PNG").tag(CaptureFileFormat.png)
                Text("TIFF").tag(CaptureFileFormat.tiff)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 108)

            scaleBarToggleButton

            Spacer(minLength: 4)
        }
    }

    private var scaleBarToggleButton: some View {
        Button {
            capture.includeScaleBar.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: scaleBarActive ? "ruler.fill" : "ruler")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(scaleBarActive ? OpenLoupeDesign.primaryTint : Color.primary.opacity(0.75))
                    .accessibilityHidden(true)
                Text("Scale Bar")
                    .font(.subheadline.weight(scaleBarActive ? .semibold : .medium))
                    .foregroundStyle(Color.primary)
                if scaleBarActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(OpenLoupeDesign.primaryTint)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 9)
        }
        .buttonStyle(InteractiveIconButtonStyle(minHeight: 26, showsRestingFill: true, isActive: scaleBarActive))
        .disabled(!capture.canUseMicrons)
        .accessibilityRepresentation {
            Toggle("Include Calibrated Scale Bar", isOn: Binding(
                get: { scaleBarActive },
                set: { capture.includeScaleBar = $0 }
            ))
            .disabled(!capture.canUseMicrons)
        }
        .help(capture.canUseMicrons ? "Include Calibrated Scale Bar" : "Slide Lacks µm/px Calibration")
    }

    // MARK: - Mode-Specific Row

    @ViewBuilder
    private var modeSettingsRow: some View {
        switch capture.mode {
        case .viewport:
            VStack(alignment: .leading, spacing: 6) {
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
                    .accessibilityLabel("Viewport Capture Resolution")

                    Picker("File Format", selection: formatBinding) {
                        Text("PNG").tag(CaptureFileFormat.png)
                        Text("TIFF").tag(CaptureFileFormat.tiff)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 108)

                    scaleBarToggleButton

                    Spacer(minLength: 0)
                }

                if let spec = capture.resolvedTargetSpec() {
                    Text(outputSummaryText(spec))
                        .font(.subheadline.monospacedDigit())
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
                    .accessibilityLabel("Region Capture Resolution")

                    Text("\(spec.outputWidth) × \(spec.outputHeight) px")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Button {
                        capture.toggleSelectionFocus()
                    } label: {
                        Label(capture.canReturnFromSelection ? "Return to Previous View" : "Zoom to Selection",
                              systemImage: capture.canReturnFromSelection ? "arrow.uturn.backward" : "plus.magnifyingglass")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(InteractiveIconButtonStyle(minWidth: 26, minHeight: 26, showsRestingFill: true))
                    .help(capture.canReturnFromSelection ? "Return to Previous View" : "Zoom to Selection")

                    Menu {
                        Button(lockPixelsMenuTitle) { capture.lockFreeRegionAsFixedSize(unit: .pixels) }
                        if capture.canUseMicrons {
                            Button(lockMicronsMenuTitle) { capture.lockFreeRegionAsFixedSize(unit: .microns) }
                        }
                    } label: {
                        Label("Lock Size", systemImage: "lock")
                            .font(.subheadline.weight(.medium))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Lock Current Dimensions for Consistent Capture")

                    Button {
                        capture.clearFreeRegion()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(InteractiveIconButtonStyle(minWidth: 26, minHeight: 26, showsRestingFill: true))
                    .accessibilityLabel("Redraw Capture Region")
                    .help("Redraw Capture Region")
                }
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "hand.draw")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("Drag to select · Hold Shift for a square")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Create Box") {
                        capture.createCenteredFreeRegion()
                    }
                    .softCapsuleActionButton(controlSize: .small)
                    .fixedSize()
                }
                .frame(minHeight: 26)
            }

        case .fixedSize:
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        fixedDimensionInputsGroup(compactWidth: true)
                        fixedDimensionControlsGroup
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        fixedDimensionInputsGroup(compactWidth: false)
                        HStack(spacing: 6) {
                            fixedDimensionControlsGroup
                            Spacer(minLength: 0)
                        }
                    }
                }

                if let err = capture.fixedDimensionErrorMessage,
                   capture.showWidthDraftError || capture.showHeightDraftError {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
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
                        .accessibilityLabel("Physical Capture Resolution")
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

    private func fixedDimensionInputsGroup(compactWidth: Bool) -> some View {
        HStack(spacing: 6) {
            dimensionInputBox(
                label: "W",
                accessibilityName: AppLanguageStore.shared.format("Capture Width (%@)", unitLabel),
                text: widthDraftBinding,
                field: .width,
                hasError: capture.showWidthDraftError,
                compactWidth: compactWidth
            )

            Button {
                focusedField = nil
                capture.swapFixedDimensions()
            } label: {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(InteractiveIconButtonStyle(minWidth: 26, minHeight: 26, showsRestingFill: true))
            .accessibilityLabel("Swap Width and Height")
            .help("Swap Width and Height")

            dimensionInputBox(
                label: "H",
                accessibilityName: AppLanguageStore.shared.format("Capture Height (%@)", unitLabel),
                text: heightDraftBinding,
                field: .height,
                hasError: capture.showHeightDraftError,
                compactWidth: compactWidth
            )
        }
    }

    private var fixedDimensionControlsGroup: some View {
        HStack(spacing: 6) {
            Picker("Fixed Size Unit", selection: unitBinding) {
                Text("px").tag(FixedCaptureUnit.pixels)
                Text("µm").tag(FixedCaptureUnit.microns)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 72)
            .disabled(!capture.canUseMicrons)
            .help(capture.canUseMicrons ? "Switch Between Fixed Pixel Viewfinder (px) and Real Tissue Size (µm)" : "Slide Lacks µm/px Calibration")

            presetsMenu

            Button {
                capture.recenterActiveBox()
            } label: {
                Image(systemName: "scope")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(InteractiveIconButtonStyle(minWidth: 26, minHeight: 26, showsRestingFill: true))
            .accessibilityLabel("Center Capture Frame in View")
            .help("Center Capture Frame in View")
        }
    }

    private var unitLabel: String {
        capture.effectiveFixedUnit == .microns ? "µm" : "px"
    }

    private func dimensionInputBox(
        label: LocalizedStringKey,
        accessibilityName: String,
        text: Binding<String>,
        field: ControlField,
        hasError: Bool,
        compactWidth: Bool
    ) -> some View {
        let isFocused = (focusedField == field)
        let normalBorderOpacity: Double = (contrast == .increased) ? 0.42 : 0.20
        let normalBorderWidth: CGFloat = (contrast == .increased) ? 1.0 : 0.75

        return HStack(spacing: 4) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(hasError ? Color.red : Color.primary.opacity(contrast == .increased ? 0.92 : 0.72))
                .fixedSize()
                .accessibilityHidden(true)
            TextField("", text: text)
                .textFieldStyle(.plain)
                .labelsHidden()
                .font(.caption.monospacedDigit().weight(.medium))
                .multilineTextAlignment(.trailing)
                .frame(minWidth: compactWidth ? 52 : 64, maxWidth: .infinity)
                .focused($focusedField, equals: field)
                .accessibilityLabel(accessibilityName)
                .onSubmit {
                    if capture.commitFixedDimensionDraft(isWidth: field == .width, clearSnapshotIfAllValid: true) {
                        focusedField = nil
                        controller.focusCanvas()
                    }
                }
                .onExitCommand {
                    capture.cancelFixedDimensionEditing()
                    focusedField = nil
                    controller.focusCanvas()
                }
        }
        .padding(.horizontal, 7)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(hasError ? Color.red.opacity(0.09) : Color.primary.opacity(contrast == .increased ? 0.09 : 0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    hasError
                        ? Color.red.opacity(0.90)
                        : (isFocused ? OpenLoupeDesign.primaryTint.opacity(0.90) : Color.primary.opacity(normalBorderOpacity)),
                    lineWidth: (hasError || isFocused) ? 1.25 : normalBorderWidth
                )
        )
        .overlay {
            if hasError && isFocused {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(OpenLoupeDesign.primaryTint.opacity(0.70), lineWidth: 1.5)
                    .padding(-2)
            }
        }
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
        .accessibilityLabel("Size Presets")
        .help("Size Presets")
    }

    private var lockPixelsMenuTitle: String {
        if let px = capture.previewLockFreeRegionToFixedPixels() {
            return AppLanguageStore.shared.format("Lock in Pixels · %lld × %lld px", Int64(px.width), Int64(px.height))
        }
        return AppLanguageStore.shared.string("Lock in Pixels")
    }

    private var lockMicronsMenuTitle: String {
        if let um = capture.previewLockFreeRegionToFixedMicrons() {
            let w = SlideCaptureGeometry.formatMicrons(um.width)
            let h = SlideCaptureGeometry.formatMicrons(um.height)
            return AppLanguageStore.shared.format("Lock in Microns · %@ × %@ µm", w, h)
        }
        return AppLanguageStore.shared.string("Lock in Microns")
    }

    private var exportDestinationSection: some View {
        let normalBorderOpacity: Double = (contrast == .increased) ? 0.34 : 0.14
        let normalBorderWidth: CGFloat = (contrast == .increased) ? 1.0 : 0.75
        let isFilenameFocused = (focusedField == .filename)

        return Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
            GridRow {
                Text("File Name")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .fixedSize()

                HStack(spacing: 4) {
                    TextField(
                        "File Name",
                        text: filenameBinding,
                        prompt: Text(verbatim: capture.defaultFilenameStem)
                    )
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .font(.callout.weight(.medium))
                    .focused($focusedField, equals: .filename)
                    .accessibilityLabel("File Name")
                    .onSubmit {
                        capture.commitFilenameDraft()
                        focusedField = nil
                        controller.focusCanvas()
                    }
                    .onExitCommand {
                        capture.cancelFilenameEditing()
                        focusedField = nil
                        controller.focusCanvas()
                    }

                    if !capture.customFilenameStem.isEmpty {
                        Button {
                            capture.customFilenameStem = ""
                            capture.commitFilenameDraft()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear File Name")
                        .help("Clear File Name")
                    }

                    Text(verbatim: ".\(capture.format.fileExtension)")
                        .font(.callout.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 2)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(contrast == .increased ? 0.09 : 0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isFilenameFocused
                                ? OpenLoupeDesign.primaryTint.opacity(0.90)
                                : Color.primary.opacity(normalBorderOpacity),
                            lineWidth: isFilenameFocused ? 1.25 : normalBorderWidth
                        )
                )
                .help(filenameTooltipText)
            }

            GridRow {
                Text("Save Location")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .fixedSize()

                HStack(spacing: 6) {
                    Menu {
                        Button {
                            focusedField = nil
                            _ = capture.chooseSaveFolder()
                            controller.focusCanvas()
                        } label: {
                            Label(
                                capture.hasConfiguredSaveFolder ? "Change Folder…" : "Set Folder…",
                                systemImage: "folder.badge.plus"
                            )
                        }

                        if capture.hasConfiguredSaveFolder {
                            Button {
                                capture.revealSaveFolderInFinder()
                            } label: {
                                Label("Show Folder in Finder", systemImage: "arrow.up.forward.square")
                            }
                        }

                        Divider()

                        Button {
                            focusedField = nil
                            if capture.hasConfiguredSaveFolder {
                                capture.alwaysAskSaveLocation = false
                            } else {
                                _ = capture.chooseSaveFolder()
                            }
                            controller.focusCanvas()
                        } label: {
                            HStack {
                                Text("Auto-Save to Folder")
                                if capture.usesDirectFolderSave {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }

                        Button {
                            focusedField = nil
                            capture.alwaysAskSaveLocation = true
                            controller.focusCanvas()
                        } label: {
                            HStack {
                                Text("Ask Save Location Every Time")
                                if !capture.usesDirectFolderSave {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: capture.usesDirectFolderSave ? "folder.fill" : "questionmark.folder")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(OpenLoupeDesign.primaryTint)
                                .accessibilityHidden(true)

                            Text(locationDisplayText)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            if capture.usesDirectFolderSave && capture.savedCountThisSession > 0 {
                                Text("\(capture.savedCountThisSession)")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(Color.primary.opacity(0.10)))
                            }

                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.primary.opacity(contrast == .increased ? 0.08 : 0.05))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(normalBorderOpacity), lineWidth: normalBorderWidth)
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(AppLanguageStore.shared.format("Screenshot Save Destination: %@", locationDisplayText))
                    .help(locationTooltipText)

                    Button {
                        focusedField = nil
                        _ = capture.chooseSaveFolder()
                        controller.focusCanvas()
                    } label: {
                        Text(locationActionTitle)
                            .font(.subheadline.weight(.medium))
                    }
                    .softCapsuleActionButton(controlSize: .small)
                    .fixedSize()
                    .help("Choose Save Folder…")

                    if capture.usesDirectFolderSave {
                        Button {
                            capture.revealSaveFolderInFinder()
                        } label: {
                            Image(systemName: "arrow.up.forward.square")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(InteractiveIconButtonStyle(minWidth: 28, minHeight: 28, showsRestingFill: true))
                        .accessibilityLabel("Show Folder in Finder")
                        .help("Show Folder in Finder")
                    }
                }
            }
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.primary.opacity(contrast == .increased ? 0.06 : 0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.24 : 0.09), lineWidth: 0.75)
        )
    }

    private var filenameTooltipText: String {
        if capture.usesDirectFolderSave {
            return AppLanguageStore.shared.string("Same names auto-number inside the folder and never overwrite existing files.")
        }
        return AppLanguageStore.shared.string("Pre-fills the file name in the Save dialog; you can rename or choose any folder there.")
    }

    private var locationDisplayText: String {
        if capture.usesDirectFolderSave, let display = capture.saveFolderDisplayPath {
            return display
        }
        return AppLanguageStore.shared.string("Ask Each Time")
    }

    private var locationTooltipText: String {
        if capture.usesDirectFolderSave, let full = capture.saveFolderFullPath, !full.isEmpty {
            return AppLanguageStore.shared.format("Screenshot Save Destination: %@", full)
        }
        return AppLanguageStore.shared.string("Ask Save Location Every Time")
    }

    private var locationActionTitle: LocalizedStringKey {
        capture.usesDirectFolderSave ? "Change…" : "Set Folder…"
    }

    private func compactMenuPill(title: String) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.caption.weight(.medium))
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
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
        default: return AppLanguageStore.shared.string("4× Resolution")
        }
    }

    private func viewportScaleShortLabel(_ mult: Double) -> String {
        "\(Int(mult.rounded()))×"
    }

    private func regionPresetLabel(_ preset: RegionResolutionPreset) -> String {
        switch preset {
        case .screen1x: return AppLanguageStore.shared.string("1× Screen Resolution")
        case .screen2x: return AppLanguageStore.shared.string("2× High-DPI")
        case .screen4x: return AppLanguageStore.shared.string("4× Resolution")
        case .native1to1: return AppLanguageStore.shared.string("Actual Pixels (1:1)")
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
        case .native1to1: return AppLanguageStore.shared.string("Actual Pixels (1:1)")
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

// MARK: - Capture Confirmation Toast Card (Hover-Pause & Multi-Line Error Safe)

private struct CaptureToastCard: View {
    let toast: CaptureToast
    let onReveal: (URL) -> Void
    let onCopyFile: (URL) -> Void
    let onDismiss: () -> Void
    let onHoverChanged: (Bool) -> Void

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
                    .foregroundStyle(toast.isError ? Color.orange : Color.green)
                    .frame(width: 30, height: 30)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(toast.title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(toast.subtitle)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(toast.isError ? 3 : 1)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            if let url = toast.savedFileURL {
                Button {
                    onReveal(url)
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(InteractiveIconButtonStyle(minWidth: 26, minHeight: 26, showsRestingFill: true))
                .accessibilityLabel("Show in Finder")
                .help("Show in Finder")

                Button {
                    onCopyFile(url)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(InteractiveIconButtonStyle(minWidth: 26, minHeight: 26, showsRestingFill: true))
                .accessibilityLabel("Copy to Clipboard")
                .help("Copy to Clipboard")
            }

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(InteractiveIconButtonStyle(minWidth: 26, minHeight: 26))
            .accessibilityLabel("Dismiss")
            .help("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(width: 376)
        .floatingGlassCard(cornerRadius: 16)
        .onHover { hovering in
            onHoverChanged(hovering)
        }
    }
}
