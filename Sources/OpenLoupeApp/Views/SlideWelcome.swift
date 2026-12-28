import OpenLoupeCore
import SwiftUI

struct SlideWelcome: View {
    let controller: SlideDocumentController
    let openFile: () -> Void
    let openFolder: () -> Void
    @State private var showClearRecentsConfirmation = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        GeometryReader { proxy in
            let narrow = proxy.size.width < 560 || typeSize.isAccessibilitySize
            ScrollView {
                VStack(spacing: 22) {
                    VStack(spacing: 10) {
                        LoupeMark().frame(width: 96, height: 96)
                        Text(verbatim: "OpenLoupe")
                            .font(.largeTitle.bold())
                            .accessibilityAddTraits(.isHeader)
                        Text("Whole-slide microscopy")
                            .font(.headline.weight(.regular))
                            .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                        #if os(macOS)
                        Text("Drop a whole-slide image or MRXS folder here to inspect")
                            .font(.subheadline)
                            .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                        #endif
                    }
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 4)

                    VStack(spacing: 15) {
                        let layout = narrow ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
                        layout {
                            Button(action: openFile) {
                                #if os(iOS)
                                Label("Open Slide", systemImage: "doc.badge.plus")
                                    .frame(maxWidth: .infinity, minHeight: 26)
                                #else
                                Label("Open Slide…", systemImage: "doc.badge.plus")
                                    .frame(maxWidth: .infinity, minHeight: 26)
                                #endif
                            }
                            .prominentCapsuleActionButton()
                            .accessibilityIdentifier("open.file")
                            Button(action: openFolder) {
                                #if os(iOS)
                                Label("Open MRXS Folder", systemImage: "folder")
                                    .frame(maxWidth: .infinity, minHeight: 26)
                                #else
                                Label("Open MRXS Folder…", systemImage: "folder")
                                    .frame(maxWidth: .infinity, minHeight: 26)
                                #endif
                            }
                            .softCapsuleActionButton()
                            .accessibilityIdentifier("open.folder")
                        }
                        Text(verbatim: "MRXS · SVS · NDPI · OME-TIFF · BigTIFF")
                            .font(.caption.monospaced().weight(.medium))
                            .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: 520)

                    #if OPENLOUPE_APPSTORE
                    WelcomePurchaseStatusCard(windowID: controller.windowID)
                    #endif
                    if !controller.recentSlides.isEmpty {
                        recentList
                    }
                    VStack(spacing: 5) {
                        if let publisher = Bundle.main.object(forInfoDictionaryKey: "OpenLoupePublisher") as? String,
                           !publisher.isEmpty {
                            Text("Published by \(publisher)")
                                .fontWeight(.medium)
                        }
                        Text("For research and educational use only. Not for clinical diagnosis.")
                    }
                    .font(.caption)
                    .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                    .multilineTextAlignment(.center)
                }
                .frame(maxWidth: 560)
                .padding(.horizontal, narrow ? 22 : 40)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
        }
        .background(OpenLoupeDesign.background, ignoresSafeAreaEdges: .all)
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

    private var recentList: some View {
        VStack(spacing: 4) {
            HStack {
                Text("Recent Slides").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Clear") { showClearRecentsConfirmation = true }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .frame(minHeight: OpenLoupeDesign.minimumButtonEdge)
                    .accessibilityLabel("Clear Recent Slides")
            }
            .padding(.bottom, 4)
            ForEach(controller.recentSlides) { entry in
                Button { controller.openRecentSlide(entry) } label: {
                    HStack(spacing: 12) {
                        Text(entry.formatLabel)
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundStyle(.tint)
                        Text(entry.title)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption.bold()).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(InteractiveRowButtonStyle())
                .accessibilityLabel("\(entry.title), \(entry.formatLabel)")
            }
        }
        .workspaceSectionCard()
    }
}

/// The app icon's lens and rounded handle, drawn without its white tile.
struct LoupeMark: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { context, size in
            let edge = min(size.width, size.height)
            context.translateBy(x: (size.width - edge) / 2, y: (size.height - edge) / 2)
            context.scaleBy(x: edge / 100, y: edge / 100)
            let ink: Color = colorScheme == .dark ? .white : .black
            let lens = Path(ellipseIn: CGRect(x: 8.8, y: 8.8, width: 66.4, height: 66.4))
            context.stroke(lens, with: .color(ink), lineWidth: 12)
            var handle = Path()
            handle.move(to: CGPoint(x: 68, y: 68))
            handle.addLine(to: CGPoint(x: 90.6, y: 90.6))
            context.stroke(handle, with: .color(ink), style: StrokeStyle(lineWidth: 14, lineCap: .round))
        }
        .accessibilityHidden(true)
    }
}

struct TopSlideScaleHUD: View {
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

struct MinimapNavigatorView: View {
    var controller: SlideDocumentController
    let meta: SlideMetadata

    var maxBoxWidth: CGFloat = 176
    var maxBoxHeight: CGFloat = 128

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
            } else if controller.overviewLoadFailed {
                Button {
                    controller.retryTileDecoding()
                } label: {
                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: size.width, height: size.height)
                        .overlay(
                            VStack(spacing: 4) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.callout.weight(.semibold))
                                Text("Retry")
                                    .font(.caption2.weight(.medium))
                            }
                            .foregroundStyle(.secondary)
                        )
                }
                .buttonStyle(.plain)
                .help("Retry")
            } else {
                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: size.width, height: size.height)
                    .overlay(ProgressView().controlSize(.small))
            }

            if let box = viewportBox {
                // Clear-fill dual-contrast viewport box keeps light H&E thumbnails crisp while staying
                // legible over both dark DAPI/fluorescence and brightfield backgrounds.
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.78), lineWidth: 3.0)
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
                },
            including: controller.overviewLoadFailed ? .subviews : .all
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Minimap Navigator")
        .accessibilityValue(normalizedCenterDescription)
        .accessibilityAction(named: Text("Retry")) {
            if controller.overviewLoadFailed {
                controller.retryTileDecoding()
            }
        }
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
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        #if os(iOS)
        let compact = horizontalSizeClass == .compact || typeSize.isAccessibilitySize
        #else
        let compact = typeSize.isAccessibilitySize
        #endif
        let layout = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
        let isVerifyingWaiting = (purchase.accessState == .verifying && !purchase.verificationRetriesExhausted)
        layout {
            HStack(spacing: 12) {
                Image(systemName: statusSymbol)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(statusTint)
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    if case .trial = purchase.accessState {
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            Text(purchase.statusLabel(at: context.date))
                                .font(OpenLoupeDesign.rowTitleFont.weight(.semibold))
                                .foregroundStyle(.primary)
                        }
                    } else if purchase.accessState == .verifying && purchase.verificationRetriesExhausted {
                        Text("Purchase Verification Delayed")
                            .font(OpenLoupeDesign.rowTitleFont.weight(.semibold))
                            .foregroundStyle(.primary)
                    } else {
                        Text(purchase.statusLabel)
                            .font(OpenLoupeDesign.rowTitleFont.weight(.semibold))
                            .foregroundStyle(.primary)
                    }

                    Text(statusDetail)
                        .font(OpenLoupeDesign.rowDetailFont)
                        .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }

                if compact && isVerifyingWaiting {
                    Spacer(minLength: 8)
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if !compact { Spacer(minLength: 8) }

            if isVerifyingWaiting {
                if !compact {
                    ProgressView()
                        .controlSize(.small)
                }
            } else if purchase.accessState == .verifying && purchase.verificationRetriesExhausted {
                let recoveryLayout = compact ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
                recoveryLayout {
                    Button("Retry Verification") {
                        Task { await purchase.retryVerification() }
                    }
                    .prominentCapsuleActionButton(controlSize: compact ? .large : .regular, expandWidth: compact)
                    .disabled(purchase.isLoading)

                    Button("Restore Purchases") {
                        Task { await purchase.restorePurchases() }
                    }
                    .softCapsuleActionButton(controlSize: compact ? .large : .regular, expandWidth: compact)
                    .disabled(purchase.isLoading)
                }
            } else if purchase.accessState.isLifetime {
                #if os(iOS)
                Button("Details") {
                    purchase.presentOffer(in: .mainWindowOwner(windowID))
                }
                .softCapsuleActionButton(controlSize: compact ? .large : .regular, expandWidth: compact)
                #else
                Button("Details…") {
                    purchase.presentOffer(in: .mainWindowOwner(windowID))
                }
                .softCapsuleActionButton(controlSize: compact ? .large : .regular, expandWidth: compact)
                #endif
            } else if purchase.accessState == .locked {
                #if os(iOS)
                Button("Start Free Trial") {
                    purchase.presentOffer(in: .mainWindowOwner(windowID))
                }
                .prominentCapsuleActionButton(controlSize: compact ? .large : .regular, expandWidth: compact)
                #else
                Button("Start Free Trial…") {
                    purchase.presentOffer(in: .mainWindowOwner(windowID))
                }
                .prominentCapsuleActionButton(controlSize: compact ? .large : .regular, expandWidth: compact)
                #endif
            } else {
                #if os(iOS)
                Button("Unlock") {
                    purchase.presentOffer(in: .mainWindowOwner(windowID))
                }
                .prominentCapsuleActionButton(controlSize: compact ? .large : .regular, expandWidth: compact)
                #else
                Button("Unlock…") {
                    purchase.presentOffer(in: .mainWindowOwner(windowID))
                }
                .prominentCapsuleActionButton(controlSize: compact ? .large : .regular, expandWidth: compact)
                #endif
            }
        }
        .workspaceSectionCard(padding: 14)
    }

    private var statusTint: Color {
        switch purchase.accessState {
        case .lifetime:
            return .green
        case .trial, .locked:
            return OpenLoupeDesign.primaryTint
        case .trialExpired, .revoked:
            return .orange
        case .verifying:
            return purchase.verificationRetriesExhausted ? .orange : OpenLoupeDesign.primaryTint
        }
    }

    private var statusSymbol: String {
        switch purchase.accessState {
        case .lifetime:
            return "checkmark.seal.fill"
        case .trial:
            return "clock.badge.checkmark"
        case .trialExpired, .revoked:
            return "lock.circle.fill"
        case .verifying:
            return purchase.verificationRetriesExhausted ? "exclamationmark.icloud" : "sparkles"
        case .locked:
            return "sparkles"
        }
    }

    private var statusDetail: String {
        switch purchase.accessState {
        case .verifying:
            if purchase.verificationRetriesExhausted {
                return purchase.displayedMessage
                    ?? languageStore.string("Unable to verify App Store purchase status. Check your connection and retry or restore purchases.")
            }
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

struct ViewerAccessEndedBanner: View {
    let windowID: UUID
    let onDismiss: () -> Void
    private var purchase: PurchaseManager { .shared }
    private var languageStore: AppLanguageStore { .shared }
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        #if os(iOS)
        let compact = horizontalSizeClass == .compact || typeSize.isAccessibilitySize
        #else
        let compact = typeSize.isAccessibilitySize
        #endif
        Group {
            if compact {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "lock.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(purchase.statusLabel)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("Opening new slides, screenshots, and exports are paused.")
                                .font(.caption)
                                .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 4)

                        Button {
                            onDismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(InteractiveIconButtonStyle(minWidth: 28, minHeight: 28))
                        .accessibilityLabel("Dismiss")
                    }

                    Button {
                        purchase.presentOffer(in: .mainWindowOwner(windowID))
                    } label: {
                        #if os(iOS)
                        Text("Unlock")
                            .frame(maxWidth: .infinity)
                        #else
                        Text("Unlock…")
                            .frame(maxWidth: .infinity)
                        #endif
                    }
                    .prominentCapsuleActionButton(controlSize: .small, expandWidth: true)
                }
            } else {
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
                            .foregroundStyle(OpenLoupeDesign.secondaryText(for: colorScheme))
                    }

                    #if os(iOS)
                    Button("Unlock") {
                        purchase.presentOffer(in: .mainWindowOwner(windowID))
                    }
                    .prominentCapsuleActionButton(controlSize: .small)
                    #else
                    Button("Unlock…") {
                        purchase.presentOffer(in: .mainWindowOwner(windowID))
                    }
                    .prominentCapsuleActionButton(controlSize: .small)
                    #endif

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
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .floatingGlassCard(cornerRadius: 14)
    }
}
#endif
